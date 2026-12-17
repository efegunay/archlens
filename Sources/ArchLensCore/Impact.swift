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
    /// Where modified code differs, in today's file; for removed code, the line after it.
    public var lines: [Int] = []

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
        /// Changes in the screen's own code.
        public var changes: Int
        /// Modified declarations elsewhere that it uses, directly or through other code.
        public var uses: Int
        /// What the changed code it has or uses can do outside the app's memory.
        public var effects: [Effect.Kind]
        /// A button or control of the screen that runs changed code: the one to try.
        public var tap: TapID?
    }

    /// The tap at `index` of the node's `taps`.
    public struct TapID: Codable, Sendable, Equatable {
        public var id: String
        public var index: Int
    }

    public var changeSet: ChangeSet
    public var depth: Int
    /// Most likely first. Changed and new code is not repeated here.
    public var affected: [Affected]
    /// The ones to check first are first: changed screens, then by how many changes they have or use, then by what those can do.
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
            case .contains, .updates: continue
            case .network: continue   // Another program: it was built on its own.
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
        for edge in graph.edges where edge.kind != .contains && edge.kind != .network {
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
        var found: [String: Affected] = [:], sources: [String: Set<String>] = [:]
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
                for id in next.keys { sources[id, default: []].insert(source) }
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

        func screen(around id: String) -> String? {
            var node = nodes[id]
            while let current = node {
                let type = extended[current.id].flatMap { nodes[$0] } ?? current
                if type.kind == .screen { return type.id }
                node = current.parent.flatMap { nodes[$0] }
            }
            return nil
        }
        var screens: [String: Int] = [:]
        for (id, distance) in changed.map({ ($0, 0) }) + found.values.map({ ($0.id, $0.distance) }) {
            if let screen = screen(around: id) { screens[screen] = min(screens[screen] ?? distance, distance) }
        }

        var calls: [String: [Edge]] = [:]
        for edge in graph.edges where (edge.kind == .calls || edge.kind == .references) && nodes[edge.to]?.kind == .function {
            // A call of a protocol's method runs its implementations.
            if edge.detail == "override" {
                calls[edge.to, default: []].append(Edge(from: edge.to, to: edge.from, kind: .calls, confidence: edge.confidence))
            } else {
                calls[edge.from, default: []].append(edge)
            }
        }
        /// The functions that run after these, level by level, at most `depth` calls away.
        func levels(after start: [String]) -> [[String]] {
            var seen = Set(start), levels = [start]
            while levels.count <= depth, let last = levels.last, !last.isEmpty {
                levels.append(last.flatMap { calls[$0] ?? [] }.map(\.to).filter { seen.insert($0).inserted })
            }
            return levels
        }
        let own = Dictionary(grouping: changeSet.changes.compactMap(\.id).filter { screen(around: $0) != nil }, by: { screen(around: $0)! })
        let using = Dictionary(grouping: sources.keys.filter { screen(around: $0) != nil }, by: { screen(around: $0)! })
            .mapValues { $0.reduce(into: Set<String>()) { $0.formUnion(sources[$1]!) } }
        let tapped = Dictionary(grouping: graph.nodes.filter { $0.taps != nil && screen(around: $0.id) != nil }, by: { screen(around: $0.id)! })
        var effects: [String: Set<Effect.Kind>] = [:]
        for id in Set(own.values.joined()).union(using.values.joined()) {
            effects[id] = Set(levels(after: [id]).joined().flatMap { nodes[$0]?.effects ?? [] }.map(\.kind)).subtracting([.state])
        }
        /// The tap with the fewest calls between it and a changed function.
        func tap(in screen: String) -> TapID? {
            var best: (distance: Int, tap: TapID)?
            for node in tapped[screen] ?? [] {
                for (index, tap) in node.taps!.enumerated() {
                    let first = (calls[node.id] ?? []).filter { $0.lines.contains { tap.lines.start <= $0 && $0 <= tap.lines.end } }.map(\.to)
                    if let distance = levels(after: first).firstIndex(where: { $0.contains { changed.contains($0) } }), distance < best?.distance ?? .max {
                        best = (distance, TapID(id: node.id, index: index))
                    }
                }
            }
            return best?.tap
        }

        self.changeSet = changeSet
        self.depth = depth
        affected = found.values.sorted { (-$0.score, $0.distance, $0.id) < (-$1.score, $1.distance, $1.id) }
        self.screens = screens.map { id, distance in
            let own = Set(own[id] ?? []), uses = (using[id] ?? []).filter { screen(around: $0) != id }
            let reach = (own.isEmpty ? uses : own).reduce(into: Set<Effect.Kind>()) { $0.formUnion(effects[$1] ?? []) }
            return Screen(id: id, distance: distance, changes: own.count, uses: uses.count,
                          effects: Effect.Kind.allCases.filter(reach.contains), tap: tap(in: id))
        }
        .sorted {
            ($0.distance == 0 ? 0 : 1, -$0.changes - $0.uses, -$0.effects.count, $0.distance, $0.id)
                < ($1.distance == 0 ? 0 : 1, -$1.changes - $1.uses, -$1.effects.count, $1.distance, $1.id)
        }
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
