import Foundation

/// What ArchLens's own map says about each claim of a `Reading`.
public struct Comparison: Codable, Sendable, Equatable {
    public enum Verdict: String, Codable, Sendable {
        /// ArchLens found it too.
        case match
        /// The code it names is there, but ArchLens has no such link.
        case only
        /// The file or the name is not in the project.
        case missing
    }

    public struct Place: Codable, Sendable, Equatable {
        public var path: String
        public var line: Int?
    }

    public struct Check: Codable, Sendable, Equatable {
        public var verdict: Verdict
        /// Where to look: Claude's place with its line put right, or ArchLens's when both agree.
        public var place: Place?
        /// Why it is not a match, for a person.
        public var why: String?
        /// ArchLens has it from names only.
        public var isGuess: Bool?
    }

    /// Something that ArchLens found between two parts and Claude did not say.
    public struct LeftOut: Codable, Sendable, Equatable {
        public var from: String
        public var to: String
        /// Different pieces of code that use each other.
        public var count: Int
        /// What is used the most.
        public var uses: String
        public var place: Place?
    }

    /// In the order of the reading.
    public var parts: [Check] = []
    public var links: [Check] = []
    public var flows: [[Check]] = []
    public var leftOut: [LeftOut] = []
    /// The part of each file that is in one.
    public var partOf: [String: String] = [:]
    public var matched: Int { links.count { $0.verdict == .match } }

    /// How far a step may be from the one before it: people leave out the small calls in between.
    static let reach = 3
    @usableFromInline static let leftOutLimit = 8

    /// `source` reads a file of the project by its path.
    /// Pass nil for `leftOutLimit` to include every qualifying pair.
    public init(_ reading: Reading, graph: Graph, leftOutLimit: Int? = Self.leftOutLimit, source: @escaping (String) -> String?) {
        let code = Code(graph, source: source)

        // The longest name wins: a file, then the folder closest to it.
        var claims: [String: (part: String, length: Int)] = [:]
        for part in reading.parts {
            var missing: [String] = [], found = false
            for name in part.files {
                let files = code.files(name)
                if files.isEmpty { missing.append(name) } else { found = true }
                for file in files where claims[file].map({ $0.length < name.count }) ?? true { claims[file] = (part.id, name.count) }
            }
            parts.append(Check(verdict: missing.isEmpty ? .match : .missing, place: nil,
                               why: missing.isEmpty ? nil : (found ? "Some of its files are not in the project: " : "Its files are not in the project: ") + missing.prefix(3).joined(separator: ", ")))
        }
        let partOf = claims.mapValues(\.part)
        self.partOf = partOf

        links = reading.links.map { link in
            let start = code.find(link.evidence)
            if let missing = start.missing { return Check(verdict: .missing, place: start.place, why: missing) }
            // The same name can be in two apps: the one in the part that is meant.
            let target = code.symbol(link.uses, in: nil), own = target.ids.filter { partOf[code.nodes[$0]!.path] == link.to }
            guard target.exists else { return Check(verdict: .missing, place: start.place, why: "There is no “\(link.uses)” in the project.") }
            let place = code.line(of: link.uses, near: start)
            let edges = code.edges(from: start, to: code.inside(own))
            guard let edge = edges.first(where: { partOf[code.nodes[$0.from]!.path] == link.from }) else {
                let why = !edges.isEmpty ? "ArchLens found this call, but its code is in another part."
                    : !target.ids.isEmpty && own.isEmpty ? "“\(link.uses)” is in the code, but not in this part."
                    : place == nil ? "ArchLens has no link here, and the file Claude names does not mention “\(link.uses)”." : "ArchLens has no link here. Claude points at this line."
                return Check(verdict: .only, place: place ?? start.place, why: why)
            }
            return Check(verdict: .match, place: Place(path: edge.path ?? code.nodes[edge.from]!.path, line: edge.line), isGuess: edge.source == .syntax ? true : nil)
        }

        flows = reading.flows.map { flow in
            var before: Set<String> = []
            return flow.steps.enumerated().map { index, step in
                let here = code.find(step.evidence), own = code.inside(here.ids)
                defer { before.formUnion(own) }
                if let missing = here.missing { return Check(verdict: .missing, place: here.place, why: missing) }
                // Still in the same code: then it has to be something ArchLens saw on that line.
                let isMatch = index == 0 ? code.starts(here) : own.isSubset(of: before) ? code.does(here) : code.canReach(own.subtracting(before), from: before)
                return Check(verdict: isMatch ? .match : .only, place: here.place,
                             why: isMatch ? nil : index == 0 ? "ArchLens did not see that something starts here." : "ArchLens found no way from the steps before to here.")
            }
        }

        let told = Set(reading.links.map { [$0.from, $0.to] })
        var found: [[String]: [String: (users: Set<String>, edge: Edge)]] = [:]
        for edge in graph.edges where edge.kind != .contains && (edge.source == .index || edge.confidence >= 0.8) {
            guard let a = code.nodes[edge.from], let b = code.nodes[edge.to], let from = partOf[a.path], let to = partOf[b.path], from != to, !told.contains([from, to]) else { continue }
            found[[from, to], default: [:]][edge.to, default: ([], edge)].users.insert(edge.from)
        }
        leftOut = found.compactMap { pair, targets in
            let count = targets.values.reduce(0) { $0 + $1.users.count }
            // One or two uses are details.
            guard count > 2, let most = targets.max(by: { ($0.value.users.count, $1.key) < ($1.value.users.count, $0.key) }) else { return nil }
            return LeftOut(from: pair[0], to: pair[1], count: count, uses: String(code.nodes.label(most.key).prefix { $0 != "(" }),
                           place: Place(path: most.value.edge.path ?? code.nodes[most.value.edge.from]!.path, line: most.value.edge.line))
        }.sorted { (-$0.count, $0.from, $0.to) < (-$1.count, $1.from, $1.to) }
        if let leftOutLimit { leftOut = Array(leftOut.prefix(leftOutLimit)) }
    }
}

/// Finds what Claude names.
private final class Code {
    struct Spot {
        var ids: [String] = []
        var place: Comparison.Place?
        /// Set when it is not in the project.
        var missing: String?
    }

    let nodes: [String: Node]
    private let source: (String) -> String?
    private let paths: Set<String>
    private var children: [String: [String]] = [:]
    private var outgoing: [String: [Edge]] = [:]
    /// By every ending of their full name, with and without parameters: `Store.save(_:)`, `Store.save`, `save`.
    private var named: [String: [String]] = [:]
    private var members: Set<String> = []
    private var texts: [String: [Substring]] = [:]

    init(_ graph: Graph, source: @escaping (String) -> String?) {
        self.source = source
        nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        paths = Set(graph.nodes.filter { $0.kind == .file }.map(\.path))
        for node in graph.nodes {
            if let parent = node.parent { children[parent, default: []].append(node.id) }
            guard [.type, .screen, .function].contains(node.kind) else { continue }
            var names: [String] = [], up: Node? = node
            while let current = up, current.kind != .file, current.kind != .module { names.insert(current.name, at: 0); up = current.parent.flatMap { nodes[$0] } }
            for start in names.indices {
                let full = names[start...].joined(separator: "."), bare = Self.bare(full)
                named[full, default: []].append(node.id)
                if bare != full { named[bare, default: []].append(node.id) }
                for member in node.members ?? [] { members.insert("\(full).\(member.name)") }
            }
        }
        for edge in graph.edges + (graph.callbacks ?? []) where edge.kind != .contains {
            if edge.detail == "extension" { children[edge.to, default: []].append(edge.from) }
            outgoing[edge.from, default: []].append(edge)
            // A call of the original can run the override.
            if edge.detail == "override" { outgoing[edge.to, default: []].append(Edge(from: edge.to, to: edge.from, kind: .calls, source: edge.source, confidence: edge.confidence)) }
        }
    }

    /// `Store.save(_:)` as `Store.save`.
    private static func bare(_ name: String) -> String { String(name.prefix { $0 != "(" }) }
    private static func clean(_ name: String) -> String {
        var name = name.trimmingCharacters(in: CharacterSet(charactersIn: "` \n"))
        for word in ["extension ", "func ", "class ", "struct ", "enum ", "def "] where name.hasPrefix(word) { name.removeFirst(word.count) }
        return name
    }

    /// The files that a name stands for: one, or all in a folder.
    func files(_ name: String) -> [String] {
        if name.hasSuffix("/") { return paths.filter { $0.hasPrefix(name) } }
        if paths.contains(name) { return [name] }
        return paths.filter { $0.hasPrefix(name + "/") }
    }

    private func file(_ path: String) -> String? {
        if paths.contains(path) { return path }
        // Only the end of the path, when that says enough.
        let ends = paths.filter { $0.hasSuffix("/" + path) }
        return ends.count == 1 ? ends.first : nil
    }

    func symbol(_ written: String, in path: String?) -> (ids: [String], exists: Bool) {
        let name = Self.clean(written)
        if let file = file(name), let node = nodes.values.first(where: { $0.kind == .file && $0.path == file }) { return ([node.id], true) }
        var ids = named[name] ?? named[Self.bare(name)] ?? []
        if let path, case let here = ids.filter({ nodes[$0]!.path == path }), !here.isEmpty { ids = here }
        // `start()` alone, in several places: it exists, but nobody knows which one is meant.
        if !name.contains("."), Set(ids.map { nodes[$0]!.path }).count > 1, Set(ids.map { nodes[$0]!.kind }) == [.function] { return ([], true) }
        if !ids.isEmpty { return (ids, true) }
        if members.contains(Self.bare(name)) { return ([], true) }
        // Not a declaration of the map, such as a local or a global: the text decides.
        let word = Self.word(name)
        guard !word.isEmpty else { return ([], false) }
        return ([], path.map { mentions(word, in: $0) } ?? false || paths.contains { mentions(word, in: $0) })
    }

    /// The last name: `save` of `Store.save(_:)`; for `Store.init()` the type.
    private static func word(_ name: String) -> String {
        let names = bare(clean(name)).split(separator: ".").map(String.init)
        return (["init", "__init__"].contains(names.last) ? names.dropLast().last : names.last) ?? ""
    }

    private func lines(_ path: String) -> [Substring] {
        if texts[path] == nil { texts[path] = source(path)?.split(separator: "\n", omittingEmptySubsequences: false) ?? [] }
        return texts[path]!
    }
    private func mentions(_ word: String, in path: String) -> Bool { lines(path).contains { Self.has(word, $0) } }
    /// As a whole word.
    private static func has(_ word: String, _ line: Substring) -> Bool {
        var rest = line
        func isPart(_ character: Character?) -> Bool { character.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false }
        while let range = rest.range(of: word) {
            if !isPart(range.lowerBound > line.startIndex ? line[line.index(before: range.lowerBound)] : nil), !isPart(range.upperBound < line.endIndex ? line[range.upperBound] : nil) { return true }
            rest = rest[range.upperBound...]
        }
        return false
    }

    func find(_ evidence: Reading.Evidence) -> Spot {
        guard let path = file(evidence.path) else { return Spot(missing: "There is no file “\(evidence.path)” in the project.") }
        let count = lines(path).count, line = evidence.line.flatMap { $0 <= count ? $0 : nil }
        let found: (ids: [String], exists: Bool) = evidence.symbol.map { symbol($0, in: path) } ?? ([], true)
        guard found.exists else { return Spot(place: .init(path: path, line: line), missing: "There is no “\(evidence.symbol!)” in the project.") }
        if found.ids.isEmpty {
            // `body`, or no name at all: the smallest declaration around the line says what is meant.
            let around = line.map { line in nodes.values.filter { $0.path == path && $0.kind != .file && $0.kind != .module && ($0.lineRange.map { $0.start <= line && line <= $0.end } ?? false) } } ?? []
            let closest = around.min { ($0.lineRange!.end - $0.lineRange!.start, $0.id) < ($1.lineRange!.end - $1.lineRange!.start, $1.id) }
            return Spot(ids: (closest?.id ?? (evidence.symbol == nil ? nodes.values.first { $0.kind == .file && $0.path == path }?.id : nil)).map { [$0] } ?? [], place: .init(path: path, line: line))
        }
        // In another file than the one Claude names: the code says where.
        let home = found.ids.first { nodes[$0]!.path == path } ?? found.ids.first, node = home.flatMap { nodes[$0] }
        let isInside = node?.path == path && line.map { line in found.ids.contains { nodes[$0]!.lineRange.map { $0.start <= line && line <= $0.end } ?? false } } ?? false
        if node == nil || isInside { return Spot(ids: found.ids, place: .init(path: path, line: line)) }
        return Spot(ids: found.ids, place: .init(path: node!.path, line: node!.lineRange?.start))
    }

    /// The line that names `symbol`: Claude's when it is right, else the closest one in the same code.
    func line(of symbol: String, near spot: Spot) -> Comparison.Place? {
        guard let path = spot.place?.path else { return nil }
        let word = Self.word(symbol), all = lines(path), line = spot.place?.line ?? 1
        guard !word.isEmpty else { return nil }
        let ranges = spot.ids.compactMap { nodes[$0]?.path == path ? nodes[$0]?.lineRange : nil }
        let hits = all.indices.lazy.filter { Self.has(word, all[$0]) }.map { $0 + 1 }
        let inside = hits.filter { hit in ranges.isEmpty || ranges.contains { $0.start <= hit && hit <= $0.end } }
        return inside.min { abs($0 - line) < abs($1 - line) }.map { .init(path: path, line: $0) }
    }

    /// The nodes with everything in them.
    func inside(_ ids: [String]) -> Set<String> {
        var all: Set<String> = [], next = ids
        while let id = next.popLast() { if all.insert(id).inserted { next += children[id] ?? [] } }
        return all
    }

    /// Links from the code at `spot`: from what Claude names, or on the very line.
    func edges(from spot: Spot, to targets: Set<String>) -> [Edge] {
        guard !targets.isEmpty else { return [] }
        let own = inside(spot.ids).flatMap { outgoing[$0] ?? [] }.filter { targets.contains($0.to) }
        let onLine = spot.place.map { place in place.line.map { line in outgoing.values.joined().filter { $0.path == place.path && $0.lines.contains(line) && targets.contains($0.to) } } ?? [] } ?? []
        // The exact line first, then what is certain.
        func rank(_ edge: Edge) -> (Int, Int, Int, String) { (edge.lines.contains(spot.place?.line ?? -1) ? 0 : 1, edge.source == .index ? 0 : 1, edge.line ?? .max, edge.to) }
        return (own + onLine).sorted { rank($0) < rank($1) }
    }

    /// ArchLens sees something start here: a button, a screen that opens, the program itself.
    func starts(_ spot: Spot) -> Bool {
        var ids = inside(spot.ids)
        // `Button { save() }` is in the code around it.
        for id in spot.ids { if let node = nodes[id], node.kind == .function, let parent = node.parent, nodes[parent]?.kind == .function { ids.insert(parent) } }
        let isStart = ids.contains { id in
            guard let node = nodes[id] else { return false }
            return node.isEntry == true || node.kind == .screen || !(node.taps ?? []).isEmpty || !(node.triggers ?? []).isEmpty
        }
        // Or a button, a timer or a message runs it.
        return isStart || outgoing.values.joined().contains { edge in
            guard ids.contains(edge.to), let node = nodes[edge.from] else { return false }
            let lines = (node.taps ?? []).map(\.lines) + (node.triggers ?? []).map(\.lines)
            return lines.contains { range in edge.lines.contains { range.start <= $0 && $0 <= range.end } }
        }
    }

    /// Something that ArchLens saw on this very line: it saves, sends or calls.
    func does(_ spot: Spot) -> Bool {
        guard let line = spot.place?.line else { return false }
        return inside(spot.ids).contains { id in nodes[id]!.path == spot.place!.path && (nodes[id]!.effects ?? []).contains { $0.line == line } }
    }

    func canReach(_ targets: Set<String>, from starts: Set<String>) -> Bool {
        var seen = starts, level = starts
        for _ in 0..<Comparison.reach {
            var next: Set<String> = [], redrawn: Set<String> = []
            for id in level { for edge in outgoing[id] ?? [] where seen.insert(edge.to).inserted { if edge.kind == .updates { redrawn.insert(edge.to) } else { next.insert(edge.to) } } }
            if !next.isDisjoint(with: targets) || !redrawn.isDisjoint(with: targets) { return true }
            // A screen drawn again runs nothing more by itself: what it calls waits for a tap.
            level = next
        }
        return false
    }
}
