import ArchLensCore
import Foundation

/// The SwiftSyntax graph with its name-based edges replaced by what the compiler resolved.
///
/// Files changed since they were last compiled keep their name-based edges, and so do lines the
/// compiler did not see, such as inactive `#if` branches.
public struct IndexStoreAnalyzer: Analyzer {
    public let name = "index-store+swift-syntax"
    private let stores: [URL]

    /// `stores`: directories that hold `v5/units`, such as `Index.noindex/DataStore`.
    public init(stores: [URL]) throws {
        for store in stores where !IndexReader.isStore(store) {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: store.path + "/v5/units"])
        }
        self.stores = stores
    }

    /// Stores of `root`'s own builds; empty when it was never built.
    public static func discoverStores(root: URL) -> [URL] { IndexReader.discover(root: root) }

    public func analyze(root: URL, excluding: Set<String>) async throws -> Graph {
        let linker = try SwiftSyntaxAnalyzer().link(root: root, excluding: excluding)
        let paths = linker.files.map(\.facts.path)
        let reader = try await IndexReader(stores: stores, root: root, paths: Set(paths))

        var occurrences: [Int: [IndexReader.Occurrence]] = [:]
        var stale: [Int: [IndexReader.Occurrence]] = [:]
        var info = IndexInfo(stores: stores.map(\.path), newestIndex: reader.newestUnit, newestSource: nil,
                             indexedFiles: 0, staleFiles: [], missingFiles: [])
        for (file, path) in paths.enumerated() {
            let attributes = try FileManager.default.attributesOfItem(atPath: root.appending(path: path).path)
            let modified = attributes[.modificationDate] as? Date ?? .distantFuture
            info.newestSource = max(info.newestSource ?? modified, modified)
            switch reader.status(of: path, modified: modified) {
            case .current:
                occurrences[file] = try reader.occurrences(in: path, since: modified)
                info.indexedFiles += 1
            case .stale:
                stale[file] = try reader.staleOccurrences(in: path)
                info.staleFiles.append(path)
            case .missing: info.missingFiles.append(path)
            }
        }

        var graph = linker.graph(root: root, analyzer: name)
        graph.metadata.index = info
        graph.edges = IndexMerger(linker: linker, occurrences: occurrences, stale: stale).edges()
        return graph
    }
}

/// Combines the linker's edges with the index.
private struct IndexMerger {
    let linker: Linker
    /// By file index; files without a current index are absent.
    let occurrences: [Int: [IndexReader.Occurrence]]
    /// What the last build saw of files changed since: good for recognizing declarations by name.
    let stale: [Int: [IndexReader.Occurrence]]

    private static let replaced: Set<Edge.Kind> = [.calls, .references, .conforms, .inherits]

    func edges() -> [Edge] {
        var seen: Set<String> = []
        let targets = definitions()
        let resolved = indexEdges(targets).filter { seen.insert("\($0.from)|\($0.to)|\($0.kind.rawValue)").inserted }

        // On a line the compiler read, a guess is either in the index too or wrong, unless the
        // index does not know the target.
        let known = Set(targets.values)
        var compiledLines: [String: Set<Int>] = [:]
        for (file, occurrences) in occurrences {
            compiledLines[linker.files[file].facts.path] = Set(occurrences.map(\.position.line))
        }
        let kept = linker.edges.filter { edge in
            guard Self.replaced.contains(edge.kind), let path = edge.path, let line = edge.line else { return true }
            return (compiledLines[path]?.contains(line) != true || !known.contains(edge.to))
                && !seen.contains("\(edge.from)|\(edge.to)|\(edge.kind.rawValue)")
        }
        return kept + resolved
    }

    private func indexEdges(_ targets: [String: String]) -> [Edge] {
        let nodes = Dictionary(uniqueKeysWithValues: linker.nodes.map { ($0.id, $0) })
        var edges: [Edge] = []
        for (file, occurrences) in occurrences.sorted(by: { $0.key < $1.key }) {
            let facts = linker.files[file].facts
            // `Type(...)` is recorded twice at one position: the type and its initializer. An
            // initializer without a node (inherited, synthesized) leaves the call to the type.
            let constructors = Dictionary(
                occurrences.filter { $0.isConstructor && $0.roles.contains(.call) }.map { ($0.position, targets[$0.usr]) },
                uniquingKeysWith: { $0 ?? $1 })

            for occurrence in occurrences {
                let declaration = innermost(facts.declarations, at: occurrence.position)
                let source = declaration.map { linker.ids[file][$0] } ?? "file:\(facts.path)"
                func add(_ from: String, _ to: String, _ kind: Edge.Kind, _ detail: String? = nil) {
                    guard from != to || kind == .calls else { return }
                    edges.append(Edge(from: from, to: to, kind: kind, source: .index, confidence: 1,
                                      line: occurrence.position.line, path: facts.path, detail: detail))
                }

                if occurrence.roles.contains(.definition) {
                    for base in occurrence.overrides where nodes[source]?.kind == .function {
                        if let target = targets[base], nodes[target]?.kind == .function {
                            add(source, target, .references, "override")
                        }
                    }
                    continue
                }
                guard let target = targets[occurrence.usr], let node = nodes[target] else { continue }
                if occurrence.roles.contains(.baseOf), let declaration {
                    let refines = facts.declarations[declaration].keyword == "protocol" || node.declaration == "class"
                    add(linker.typeNode(declaration, file), target, refines ? .inherits : .conforms)
                } else if occurrence.roles.contains(.call) {
                    add(source, target, .calls)
                } else if occurrence.roles.contains(.extendedBy) {
                    add(source, target, .references, "extension")
                } else if let constructor = constructors[occurrence.position] {
                    if constructor == nil { add(source, target, .calls) }
                } else if occurrence.roles.contains(.reference), !encloses(target, declaration, file) {
                    add(source, target, .references)
                }
            }
        }
        return edges
    }

    /// Node id by USR. An implicit initializer is placed at its type's name, so it stands for the type.
    private func definitions() -> [String: String] {
        var targets: [String: String] = [:]
        for (file, occurrences) in occurrences {
            let names = Dictionary(zip(linker.files[file].facts.declarations.map(\.namePosition), linker.ids[file]),
                                   uniquingKeysWith: { first, _ in first })
            for occurrence in occurrences where occurrence.roles.contains(.definition) {
                if let id = names[occurrence.position] { targets[occurrence.usr] = id }
            }
        }
        for (file, occurrences) in stale {
            // Lines have moved: pair declarations of one name in order, if none was added or removed.
            let declarations = Dictionary(
                grouping: zip(linker.files[file].facts.declarations, linker.ids[file]).filter { $0.0.kind != .extension },
                by: { $0.0.name })
            let definitions = occurrences.filter { $0.roles.contains(.definition) }.sorted { $0.position < $1.position }
            let written = definitions.filter { !$0.roles.contains(.implicit) && !$0.usr.hasPrefix("s:e:") }
            var typeIDs: [Position: String] = [:]
            for (name, group) in Dictionary(grouping: written, by: \.name) {
                guard let matches = declarations[name], matches.count == group.count else { continue }
                for (definition, match) in zip(group, matches) where targets[definition.usr] == nil {
                    targets[definition.usr] = match.1
                    typeIDs[definition.position] = match.1
                }
            }
            for definition in definitions where definition.isConstructor && targets[definition.usr] == nil {
                targets[definition.usr] = typeIDs[definition.position]
            }
        }
        return targets
    }

    /// Declarations are in source order, so the last one around `position` is the innermost.
    private func innermost(_ declarations: [Declaration], at position: Position) -> Int? {
        declarations.lastIndex { $0.start <= position && position < $0.end }
    }

    /// A member naming its own type (`Self.limit`) says nothing.
    private func encloses(_ target: String, _ declaration: Int?, _ file: Int) -> Bool {
        var current = declaration
        while let index = current {
            if linker.files[file].facts.declarations[index].kind != .function, linker.typeNode(index, file) == target {
                return true
            }
            current = linker.files[file].facts.declarations[index].parent
        }
        return false
    }
}
