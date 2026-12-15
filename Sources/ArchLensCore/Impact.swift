import Foundation

public struct Commit: Codable, Sendable {
    public var id: String
    public var author: String
    public var subject: String
    /// From `Co-Authored-By`: most AI tools sign there.
    public var coAuthors: [String]
}

/// A declaration whose code differs. Comments and formatting do not count.
public struct Change: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable { case added, modified, deleted }

    public var status: Status
    /// The node in the graph; nil when deleted.
    public var id: String?
    /// With the types around it: `Store.save(_:)`. The file's name for code outside any type or function.
    public var name: String
    public var declaration: String
    public var path: String
    public var line: Int

    public init(status: Status, id: String?, name: String, declaration: String, path: String, line: Int) {
        self.status = status
        self.id = id
        self.name = name
        self.declaration = declaration
        self.path = path
        self.line = line
    }
}

/// What differs between a commit and the working tree.
public struct ChangeSet: Codable, Sendable {
    public var base: String
    public var commits: [Commit]
    public var files: [String]
    public var changes: [Change]

    public init(base: String, commits: [Commit], files: [String], changes: [Change]) {
        self.base = base
        self.commits = commits
        self.files = files
        self.changes = changes
    }
}

/// What the changes can reach. The structured input for a written summary.
public struct Impact: Codable, Sendable {
    public struct Affected: Codable, Sendable {
        public var id: String
        /// 1 uses a change directly.
        public var distance: Int
        /// Higher for code close to many changes, and for callers of a changed function than for
        /// users of a type in which something changed.
        public var score: Double
        /// Every step was resolved by the compiler.
        public var confirmed: Bool
        /// Why: node ids from the closest change to this node.
        public var path: [String]
        public var isTest: Bool
    }

    public struct Screen: Codable, Sendable {
        public var id: String
        /// 0: the screen's own code changed.
        public var distance: Int
    }

    public var changeSet: ChangeSet
    public var depth: Int
    /// Most likely first. Changed and new code is not repeated here.
    public var affected: [Affected]
    public var screens: [Screen]
    /// By language code. Filled from a template; a model can write a better one from the fields above.
    public var summary: [String: String] = [:]
}

extension Impact {
    /// Follows the graph's edges backwards from every modified declaration, at most `depth` steps.
    /// New code changes nothing until modified code uses it, so it is not followed.
    public init(of changeSet: ChangeSet, in graph: Graph, depth: Int) {
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let members = Dictionary(grouping: graph.nodes.filter { $0.parent != nil }, by: { $0.parent! })
        var dependents: [String: [(id: String, weight: Double, confirmed: Bool)]] = [:]
        var extended: [String: String] = [:]
        for edge in graph.edges {
            let weight: Double
            switch edge.kind {
            case .contains: continue
            case .calls, .inherits, .conforms, .ownsState: weight = 1
            case .navigates: continue   // The same place also constructs the screen: a call.
            case .references:
                if edge.detail == "extension" { extended[edge.from] = edge.to }
                // Callers of a protocol's method run its implementations.
                if edge.detail == "override" { dependents[edge.from, default: []].append((edge.to, 1, edge.source == .index)) }
                weight = edge.detail == "override" ? 1 : 0.5
            }
            dependents[edge.to, default: []].append((edge.from, weight * edge.confidence, edge.source == .index))
        }

        func module(_ id: String) -> Node? {
            var node = nodes[id]
            while let parent = node?.parent { node = nodes[parent] }
            return node
        }
        func isTest(_ id: String) -> Bool { module(id)?.name.hasSuffix("Tests") == true }

        /// The modules that use each module.
        var clients: [String: Set<String>] = [:]
        for edge in graph.edges where edge.kind != .contains {
            if let from = module(edge.from), let to = module(edge.to) { clients[to.id, default: []].insert(from.id) }
        }

        /// A type is also used through its initializers, an extension through its type.
        func users(of id: String) -> [(id: String, weight: Double, confirmed: Bool)] {
            let type = extended[id] ?? id
            guard let node = nodes[type], node.kind == .type || node.kind == .screen else { return dependents[id] ?? [] }
            let initializers = (members[type] ?? []).filter { $0.declaration == "init" }
            let all = ([type] + initializers.map(\.id)).flatMap { dependents[$0] ?? [] }
            guard type != id, let home = module(id)?.id else { return all }
            // An app's extension does not exist for the package that has the type.
            return all.filter { user in module(user.id).map { $0.id == home || clients[home]?.contains($0.id) == true } ?? false }
        }

        var changed = Set(changeSet.changes.compactMap(\.id))
        let modified = changeSet.changes.filter { $0.status == .modified }.compactMap(\.id)
        // An added type stands for its members.
        var added = changeSet.changes.filter { $0.status == .added }.compactMap(\.id)
        while let id = added.popLast() {
            let inside = (members[id] ?? []).map(\.id)
            changed.formUnion(inside)
            added += inside
        }
        var found: [String: Affected] = [:]
        for source in modified {
            // Breadth first: the first path to a node is the shortest, and the best one of its length is kept.
            var reached: [String: (score: Double, confirmed: Bool, path: [String])] = [
                source: (nodes[source]?.kind == .function ? 1 : 0.3, true, [source]),
            ]
            var edge = [source]
            for distance in stride(from: 1, through: depth, by: 1) {
                var next: [String: (score: Double, confirmed: Bool, path: [String])] = [:]
                for id in edge {
                    let here = reached[id]!
                    for user in users(of: id) where reached[user.id] == nil {
                        let score = here.score * user.weight / (distance == 1 ? 1 : 2)
                        if score > next[user.id]?.score ?? 0 {
                            next[user.id] = (score, here.confirmed && user.confirmed, here.path + [user.id])
                        }
                    }
                }
                reached.merge(next) { first, _ in first }
                edge = next.keys.sorted()
                for (id, hit) in next where !changed.contains(id) {
                    if var known = found[id] {
                        known.score += hit.score
                        if distance < known.distance {
                            (known.distance, known.confirmed, known.path) = (distance, hit.confirmed, hit.path)
                        }
                        found[id] = known
                    } else {
                        found[id] = Affected(id: id, distance: distance, score: hit.score, confirmed: hit.confirmed,
                                             path: hit.path, isTest: isTest(id))
                    }
                }
            }
        }

        var screens: [String: Int] = [:]
        for (id, distance) in changed.map({ ($0, 0) }) + found.values.map({ ($0.id, $0.distance) }) {
            var node = nodes[id]
            while let current = node {
                let type = extended[current.id].flatMap { nodes[$0] } ?? current
                if type.kind == .screen {
                    screens[type.id] = min(screens[type.id] ?? distance, distance)
                    break
                }
                node = current.parent.flatMap { nodes[$0] }
            }
        }

        self.changeSet = changeSet
        self.depth = depth
        affected = found.values.sorted { (-$0.score, $0.distance, $0.id) < (-$1.score, $1.distance, $1.id) }
        self.screens = screens.map { Screen(id: $0.key, distance: $0.value) }
            .sorted { ($0.distance, $0.id) < ($1.distance, $1.id) }
        summary = ["en": sentences(nodes, turkish: false), "tr": sentences(nodes, turkish: true)]
    }

    // shortcut: a fixed template, until a model writes the summary.
    private func sentences(_ nodes: [String: Node], turkish: Bool) -> String {
        let changes = changeSet.changes
        guard !changes.isEmpty else {
            return turkish ? "Kod davranışını etkileyen bir değişiklik yok." : "Nothing changed in the code itself."
        }
        func count(_ status: Change.Status) -> Int { changes.count { $0.status == status } }
        let direct = affected.count { $0.distance == 1 && !$0.isTest }, further = affected.count { $0.distance > 1 && !$0.isTest }
        let tests = Set(affected.filter(\.isTest).compactMap { nodes[$0.id]?.path }).count
        let names = screens.prefix(3).compactMap { nodes[$0.id]?.name }.joined(separator: ", ")
        let files = Set(changes.map(\.path)).count
        let more = screens.count > 3
        var sentences: [String]
        if turkish {
            sentences = ["\(files) dosyada \(count(.added)) yeni, \(count(.modified)) değişen, \(count(.deleted)) silinen parça var."]
            if direct + further > 0 {
                sentences.append("Değişmeyen \(direct) yer bunları doğrudan, \(further) yer dolaylı kullanıyor.")
            }
            sentences.append(screens.isEmpty ? "Etkilenen ekran bulunmadı."
                : "Etkilenebilecek \(screens.count) ekran var: \(names)\(more ? " ve diğerleri" : "").")
            sentences.append(tests == 0 ? "Bu kodu kullanan, değişmemiş test bulunmadı." : "Bu kodu kullanan \(tests) test dosyası var.")
        } else {
            func plural(_ count: Int, _ word: String) -> String { "\(count) \(word)\(count == 1 ? "" : "s")" }
            sentences = ["In \(plural(files, "file")): \(count(.added)) added, \(count(.modified)) changed, \(count(.deleted)) deleted."]
            if direct + further > 0 {
                sentences.append("Unchanged code uses them in \(plural(direct, "place")) directly and \(further) indirectly.")
            }
            sentences.append(screens.isEmpty ? "No affected screen was found."
                : "\(plural(screens.count, "screen")) can be affected: \(names)\(more ? " and others" : "").")
            sentences.append(tests == 0 ? "No unchanged test uses this code." : "\(plural(tests, "test file")) use\(tests == 1 ? "s" : "") this code.")
        }
        return sentences.joined(separator: " ")
    }
}
