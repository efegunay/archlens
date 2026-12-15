import ArchLensCore
import Foundation

/// Turns the facts of all files into nodes, and resolves names into edges.
///
/// Confidence of a name-based edge: 0.8 when one visible declaration has the name, 0.6 when
/// several do and the nearest was taken.
struct Linker {
    private(set) var nodes: [Node] = []
    private(set) var edges: [Edge] = []

    let files: [(facts: FileFacts, module: String)]
    /// Node id of each declaration, by file and declaration index.
    private(set) var ids: [[String]] = []
    private var kinds: [String: Node.Kind] = [:]
    private var usedIDs: Set<String> = []
    private var types: [String: [Candidate]] = [:]
    /// By owner (a type's node id, `module:Name` for a type outside the project, "" for free
    /// functions), then base name.
    private var functions: [String: [String: [Candidate]]] = [:]
    private var seenEdges: Set<String> = []

    private struct Candidate {
        var id: String
        var keyword: String
        var module: String
        var file: Int
        var isPrivate: Bool
        var labels: [String] = []
    }
    private typealias Match = (candidate: Candidate, confidence: Double)

    /// Types whose conformers are drawn by SwiftUI.
    private static let viewProtocols: Set<String> = [
        "View", "UIViewRepresentable", "UIViewControllerRepresentable",
        "NSViewRepresentable", "NSViewControllerRepresentable",
    ]

    init(files: [(facts: FileFacts, module: String)]) { self.files = files }

    mutating func link() {
        addModules()
        addDeclarations()
        indexFunctions()
        markScreens()
        for node in nodes {
            if let parent = node.parent { edges.append(Edge(from: parent, to: node.id, kind: .contains, confidence: 1)) }
        }
        for file in files.indices {
            linkInheritance(file)
            for use in files[file].facts.uses { link(use, in: file) }
        }
    }

    func graph(root: URL, analyzer: String) -> Graph {
        Graph(metadata: Metadata(root: root.path, language: "swift", analyzer: analyzer,
                                 filesWithSyntaxErrors: files.filter(\.facts.hasErrors).map(\.facts.path)),
              nodes: nodes, edges: edges)
    }

    // MARK: Nodes

    private mutating func addModules() {
        for (module, members) in Dictionary(grouping: files, by: \.module).sorted(by: { $0.key < $1.key }) {
            // The directory all its files share.
            var common = (members[0].facts.path as NSString).deletingLastPathComponent.split(separator: "/")
            for member in members {
                let parts = (member.facts.path as NSString).deletingLastPathComponent.split(separator: "/")
                common = zip(common, parts).prefix { $0 == $1 }.map(\.0)
            }
            nodes.append(Node(id: "module:\(module)", kind: .module, name: module, path: common.joined(separator: "/")))
        }
    }

    private mutating func addDeclarations() {
        for (file, entry) in files.enumerated() {
            let facts = entry.facts
            let fileID = "file:\(facts.path)"
            nodes.append(Node(id: fileID, kind: .file, name: (facts.path as NSString).lastPathComponent,
                              path: facts.path, lineRange: LineRange(start: 1, end: facts.lineCount),
                              parent: "module:\(entry.module)"))
            ids.append([])
            for declaration in facts.declarations {
                let qualified = (declaration.scope + [declaration.name]).joined(separator: ".")
                let prefix = switch declaration.kind {
                case .type: "type"
                case .extension: "extension"
                case .function: "function"
                }
                let place = declaration.kind == .extension ? facts.path : entry.module
                let id = unique("\(prefix):\(place)/\(qualified)")
                ids[file].append(id)
                nodes.append(Node(
                    id: id, kind: declaration.kind == .function ? .function : .type, name: declaration.name,
                    path: facts.path, lineRange: declaration.lines,
                    parent: declaration.parent.map { ids[file][$0] } ?? fileID, declaration: declaration.keyword,
                    inheritedTypes: declaration.inheritedTexts.isEmpty ? nil : declaration.inheritedTexts,
                    state: declaration.state.isEmpty ? nil : declaration.state,
                    taps: declaration.taps.isEmpty ? nil : declaration.taps, doc: declaration.doc))
                if declaration.kind == .type {
                    types[qualified, default: []].append(Candidate(
                        id: id, keyword: declaration.keyword, module: entry.module, file: file,
                        isPrivate: declaration.isPrivate))
                }
            }
        }
    }

    /// Overloads, `#if` branches and private types can share a name: later ones get `#2`, `#3`.
    private mutating func unique(_ id: String) -> String {
        var candidate = id, number = 2
        while !usedIDs.insert(candidate).inserted {
            candidate = "\(id)#\(number)"
            number += 1
        }
        return candidate
    }

    private mutating func indexFunctions() {
        for (file, entry) in files.enumerated() {
            for (index, declaration) in entry.facts.declarations.enumerated() where declaration.kind == .function {
                let owner = declaration.scope.isEmpty ? "" : owner(declaration.scope, file)
                functions[owner, default: [:]][declaration.baseName, default: []].append(Candidate(
                    id: ids[file][index], keyword: declaration.keyword, module: entry.module, file: file,
                    isPrivate: declaration.isPrivate, labels: declaration.labels))
            }
        }
    }

    private mutating func markScreens() {
        var screens: Set<String> = []
        for (file, entry) in files.enumerated() {
            for (index, declaration) in entry.facts.declarations.enumerated()
            where declaration.keyword != "protocol"
                && declaration.inherited.contains(where: { Self.viewProtocols.contains($0.last ?? "") }) {
                screens.insert(typeNode(index, file))
            }
        }
        for index in nodes.indices {
            if screens.contains(nodes[index].id), nodes[index].declaration != "extension" { nodes[index].kind = .screen }
            kinds[nodes[index].id] = nodes[index].kind
        }
    }

    // MARK: Edges

    private mutating func linkInheritance(_ file: Int) {
        for (index, declaration) in files[file].facts.declarations.enumerated() where declaration.kind != .function {
            let source = typeNode(index, file)
            if declaration.kind == .extension, source != ids[file][index] {
                add(ids[file][index], source, .references, 0.8, declaration.lines.start, file, "extension")
            }
            for chain in declaration.inherited {
                guard let target = resolveType(chain, declaration.scope, file) else { continue }
                let refines = declaration.keyword == "protocol" || target.candidate.keyword == "class"
                add(source, target.candidate.id, refines ? .inherits : .conforms, target.confidence,
                    declaration.lines.start, file)
            }
        }
    }

    private mutating func link(_ use: Use, in file: Int) {
        let source = use.from.map { ids[file][$0] } ?? "file:\(files[file].facts.path)"
        switch use.kind {
        case .reference:
            linkReference(use, from: source, in: file)
        case .call(let labels):
            let chain = use.chain.last == "init" ? Array(use.chain.dropLast()) : use.chain
            if let type = resolveType(chain, use.scope, file) {
                add(source, type.candidate.id, .calls, type.confidence, use.line, file)
            } else if let function = resolveFunction(chain, labels, use.scope, file) {
                add(source, function.candidate.id, .calls, function.confidence, use.line, file)
            } else {
                linkReference(use, from: source, in: file)
            }
        case .navigates(let via):
            guard let type = resolveType(use.chain, use.scope, file), kinds[type.candidate.id] == .screen,
                  let origin = enclosingType(use.from, file) else { return }
            add(origin, type.candidate.id, .navigates, type.confidence, use.line, file, via)
        case .ownsState(let detail):
            guard let type = resolveType(use.chain, use.scope, file),
                  let owner = enclosingType(use.from, file) else { return }
            add(owner, type.candidate.id, .ownsState, type.confidence, use.line, file, detail)
        }
    }

    /// `Theme.Colors.red` refers to the longest part that is a type.
    private mutating func linkReference(_ use: Use, from source: String, in file: Int) {
        for length in stride(from: use.chain.count, to: 0, by: -1) {
            guard let type = resolveType(Array(use.chain.prefix(length)), use.scope, file) else { continue }
            if length == 1, use.chain[0] == "Self" { return }   // `Self.limit`: its own type.
            add(source, type.candidate.id, .references, type.confidence, use.line, file)
            return
        }
    }

    /// One edge per pair and kind: the first occurrence wins.
    private mutating func add(_ from: String, _ to: String, _ kind: Edge.Kind, _ confidence: Double, _ line: Int,
                              _ file: Int, _ detail: String? = nil) {
        // A type naming itself says nothing; a function calling itself is recursion.
        guard from != to || kind == .calls else { return }
        guard seenEdges.insert("\(from)|\(to)|\(kind.rawValue)").inserted else { return }
        edges.append(Edge(from: from, to: to, kind: kind, confidence: confidence, line: line,
                          path: files[file].facts.path, detail: detail))
    }

    // MARK: Name resolution

    /// Looks `chain` up in the enclosing types, innermost first, then at file level.
    private func resolveType(_ chain: [String], _ scope: [String], _ file: Int) -> Match? {
        guard !chain.isEmpty else { return nil }
        if chain[0] == "Self" {
            return scope.isEmpty ? nil : resolveType(scope + chain.dropFirst(), [], file)
        }
        for depth in stride(from: scope.count, through: 0, by: -1) {
            let name = (scope.prefix(depth) + chain).joined(separator: ".")
            if let match = nearest(types[name] ?? [], file) { return match }
        }
        // `Module.Type`.
        if chain.count > 1, isVisible(chain[0], file) {
            return nearest((types[chain.dropFirst().joined(separator: ".")] ?? [])
                .filter { Self.importName($0.module) == chain[0] }, file)
        }
        return nil
    }

    private func resolveFunction(_ chain: [String], _ labels: [String], _ scope: [String], _ file: Int) -> Match? {
        guard let name = chain.last else { return nil }
        if chain.count > 1 {
            guard let type = resolveType(Array(chain.dropLast()), scope, file) else { return nil }
            return overload(functions[type.candidate.id]?[name] ?? [], labels, file)
        }
        for depth in stride(from: scope.count, to: 0, by: -1) {
            let members = functions[owner(Array(scope.prefix(depth)), file)]?[name] ?? []
            if let match = overload(members, labels, file) { return match }
        }
        return overload(functions[""]?[name] ?? [], labels, file)
    }

    /// Exact labels first, then calls that leave out defaulted or trailing closure parameters:
    /// the candidate with the fewest left out wins.
    private func overload(_ candidates: [Candidate], _ labels: [String], _ file: Int) -> Match? {
        nearest(candidates.filter { $0.labels == labels }, file)
            ?? nearest(candidates.filter { candidate in
                var rest = candidate.labels[...]
                return labels.allSatisfy { label in
                    guard let index = rest.firstIndex(of: label) else { return false }
                    rest = rest[(index + 1)...]
                    return true
                }
            }.sorted { $0.labels.count < $1.labels.count }, file)
    }

    /// The visible candidate closest to `file`: same file, then same module, then imports.
    private func nearest(_ candidates: [Candidate], _ file: Int) -> Match? {
        let module = files[file].module
        let visible = candidates.filter {
            $0.file == file || (!$0.isPrivate && ($0.module == module || isVisible(Self.importName($0.module), file)))
        }
        for group in [visible.filter { $0.file == file }, visible.filter { $0.module == module }, visible] {
            if let first = group.first { return (first, group.count == 1 ? 0.8 : 0.6) }
        }
        return nil
    }

    private func isVisible(_ module: String, _ file: Int) -> Bool { files[file].facts.imports.contains(module) }

    /// Xcode and SwiftPM turn "My App" into `My_App`.
    private static func importName(_ module: String) -> String {
        String(module.map { $0.isLetter || $0.isNumber ? $0 : "_" })
    }

    private func owner(_ scope: [String], _ file: Int) -> String {
        resolveType(scope, [], file)?.candidate.id ?? "\(files[file].module):\(scope.joined(separator: "."))"
    }

    /// The node a type declaration stands for: for an extension, the extended type when it is in the project.
    func typeNode(_ index: Int, _ file: Int) -> String {
        let declaration = files[file].facts.declarations[index]
        guard declaration.kind == .extension else { return ids[file][index] }
        return resolveType(declaration.innerScope, [], file)?.candidate.id ?? ids[file][index]
    }

    private func enclosingType(_ index: Int?, _ file: Int) -> String? {
        var current = index
        while let index = current {
            let declaration = files[file].facts.declarations[index]
            if declaration.kind != .function { return typeNode(index, file) }
            current = declaration.parent
        }
        return nil
    }
}
