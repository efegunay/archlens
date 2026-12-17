import ArchLensCore
import Foundation

/// The SwiftSyntax graph with its name-based edges replaced by what the compiler resolved.
///
/// Files changed since they were last compiled keep their name-based edges, and so do lines the
/// compiler did not see, such as inactive `#if` branches.
public struct IndexStoreAnalyzer: Analyzer {
    public let name = "index-store+swift-syntax"
    private let stores: [URL], copy: IndexedCopy?

    /// `stores`: directories that hold `v5/units`, such as `Index.noindex/DataStore`.
    public init(stores: [URL], copy: IndexedCopy? = nil) throws {
        for store in stores + (copy?.stores ?? []) where !IndexReader.isStore(store) {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: store.path + "/v5/units"])
        }
        (self.stores, self.copy) = (stores, copy)
    }

    /// Stores of `root`'s own builds; empty when it was never built.
    public static func discoverStores(root: URL) -> [URL] { IndexReader.discover(root: root) }
    public static func isStore(_ url: URL) -> Bool { IndexReader.isStore(url) }

    public func analyze(root: URL, excluding: Set<String>) async throws -> Graph {
        let linker = try SwiftSyntaxAnalyzer().link(root: root, excluding: excluding)
        let paths = linker.files.map(\.facts.path)
        let reader = try await IndexReader(stores: stores, copy: copy, root: root, paths: Set(paths))

        var occurrences: [Int: [IndexReader.Occurrence]] = [:]
        var stale: [Int: [IndexReader.Occurrence]] = [:]
        var info = IndexInfo(stores: (stores + (copy?.stores ?? [])).map(\.path), newestIndex: reader.newestUnit, newestSource: nil,
                             indexedFiles: 0, staleFiles: [], missingFiles: [])
        // A package's manifest is never part of a build's index.
        for (file, path) in paths.enumerated() where (path as NSString).lastPathComponent != "Package.swift" {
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

        var graph = linker.unfinished(root: root, analyzer: name)
        graph.metadata.index = info
        let merger = IndexMerger(linker: linker, occurrences: occurrences, stale: stale)
        let targets = merger.definitions()
        graph.edges = merger.edges(targets)
        let effects = merger.effects(targets)
        for index in graph.nodes.indices where effects.files.contains(graph.nodes[index].path) {
            graph.nodes[index].effects = effects.found[graph.nodes[index].id]
            graph.nodes[index].reads = effects.reads[graph.nodes[index].id]
        }
        return linker.finish(graph, cases: merger.cases())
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

    func edges(_ targets: [String: String]) -> [Edge] {
        var seen: [String: Int] = [:], resolved: [Edge] = []
        for edge in indexEdges(targets) {
            let key = "\(edge.from)|\(edge.to)|\(edge.kind.rawValue)"
            if let first = seen[key] {
                resolved[first].repeated(at: edge.line, in: edge.path)
            } else {
                seen[key] = resolved.count
                resolved.append(edge)
            }
        }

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
                && seen["\(edge.from)|\(edge.to)|\(edge.kind.rawValue)"] == nil
        }
        return kept + resolved
    }

    /// What the compiler saw each declaration do, for the files it has read.
    func effects(_ targets: [String: String]) -> (files: Set<String>, found: [String: [Effect]], reads: [String: [Read]]) {
        // Observed properties by USR: they can be written from any file.
        var properties: [String: String] = [:]
        for (file, occurrences) in occurrences.merging(stale, uniquingKeysWith: { first, _ in first }) {
            var names: [Position: String] = [:]
            for (index, declaration) in linker.files[file].facts.declarations.enumerated() where !declaration.observed.isEmpty {
                let owner = linker.typeNode(index, file).split(separator: "/").last ?? ""
                for property in declaration.observed { names[property.position] = "\(owner).\(property.name)" }
            }
            for occurrence in occurrences where occurrence.roles.contains(.definition) {
                if let name = names[occurrence.position], name.hasSuffix("." + occurrence.name) { properties[occurrence.usr] = name }
            }
        }

        var found: [String: [Effect]] = [:], system: [String: Effect?] = [:]
        for (file, occurrences) in occurrences {
            let declarations = linker.files[file].facts.declarations
            for occurrence in occurrences where targets[occurrence.usr] == nil {
                let line = occurrence.position.line, effect: Effect?
                if occurrence.roles.contains(.write), let name = properties[occurrence.usr] {
                    effect = Effect(kind: .state, what: name, line: line, source: .index)
                } else if occurrence.roles.contains(.call) {
                    let known = system[occurrence.usr] ?? SystemCalls.effect(usr: occurrence.usr, name: occurrence.name, line: line)
                    system[occurrence.usr] = .some(known)
                    effect = known.map { var here = $0; here.line = line; return here }
                } else {
                    effect = nil
                }
                guard let effect, let index = innermost(declarations, at: occurrence.position), declarations[index].keyword != "init" || effect.kind != .state
                else { continue }
                let id = linker.ids[file][index]
                // Each platform's build records it again.
                if found[id]?.contains(effect) != true { found[id, default: []].append(effect) }
            }
            let facts = linker.files[file].facts
            if facts.loose != nil, !facts.looseEffects.isEmpty { found["file:\(facts.path)"] = facts.looseEffects }
            // `x.append(1)` changes x without a write in the index.
            for index in declarations.indices {
                let id = linker.ids[file][index]
                if !declarations[index].libraryEffects.isEmpty { found[id, default: []] += declarations[index].libraryEffects }
                for change in linker.stateChanges(index, file)
                where found[id]?.contains(where: { $0.what == change.what && $0.line == change.line }) != true {
                    found[id, default: []].append(change)
                }
            }
        }
        var reads: [String: [Read]] = [:]
        for (file, occurrences) in occurrences {
            for occurrence in occurrences where !occurrence.roles.contains(.definition) && !occurrence.roles.contains(.write) || occurrence.roles.contains(.read) {
                guard let what = properties[occurrence.usr], let index = innermost(linker.files[file].facts.declarations, at: occurrence.position),
                      linker.draws(index, file, at: occurrence.position.line) else { continue }
                let id = linker.ids[file][index], read = Read(what: what, line: occurrence.position.line, source: .index)
                if reads[id]?.contains(read) != true { reads[id, default: []].append(read) }
            }
        }
        return (Set(occurrences.keys.map { linker.files[$0].facts.path }), found.mapValues { $0.sorted { ($0.line, $0.what) < ($1.line, $1.what) } }, reads)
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

    /// The enum and the name of every case that the compiler saw, by where it is written.
    func cases() -> Linker.KnownCases {
        var names: [String: String] = [:]
        for (file, occurrences) in occurrences {
            let places = Dictionary(zip(linker.files[file].facts.declarations, linker.ids[file]).flatMap { declaration, id in declaration.cases.map { ($0.position, "\(id).\($0.name)") } },
                                    uniquingKeysWith: { first, _ in first })
            guard !places.isEmpty else { continue }
            for occurrence in occurrences where occurrence.roles.contains(.definition) { if let name = places[occurrence.position] { names[occurrence.usr] = name } }
        }
        return occurrences.mapValues { Dictionary($0.compactMap { use in names[use.usr].map { (use.position, $0) } }, uniquingKeysWith: { first, _ in first }) }
    }

    /// Node id by USR. An implicit initializer is placed at its type's name, so it stands for the type.
    func definitions() -> [String: String] {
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
