import Foundation

/// What runs after a tap or a call, step by step, with the points where it leaves the code.
public struct Flow: Codable, Sendable {
    /// What the compared changes did to a step.
    public enum Mark: String, Codable, Sendable {
        case added, modified
        /// Its own code is the same, but it directly uses code that was modified.
        case uses
    }

    public struct Step: Codable, Sendable {
        public var id: String
        public var name: String
        public var module: String
        public var doc: String?
        /// Where it is written.
        public var path: String
        public var line: Int?
        /// The line of the call, in the caller's file.
        public var calledAt: Int?
        /// The compiler resolved the call.
        public var confirmed = true
        /// Handed over as a value: it runs when the receiver calls it.
        public var passed = false
        /// One of the implementations of a protocol's method, or an override.
        public var implementation = false
        /// Functions between the caller and this one that only pass the call on.
        public var via: [String] = []
        public var effects: [Effect] = []
        /// Called functions with no effect found in them or after them.
        public var helpers: [Link] = []
        public var steps: [Step] = []
        /// Its own steps are shown elsewhere in the flow.
        public var repeated = false
        /// Calls that were not followed because of the depth.
        public var cut = 0
        public var mark: Mark?
    }

    public struct Link: Codable, Sendable {
        public var id: String
        public var name: String
        public var mark: Mark?
    }

    /// The same flow as a story: what is worth a line, in the order of the code, with the cases apart.
    public var story = Story()
    /// The tapped button's text.
    public var title: String?
    public var start: Step
    public var depth: Int
    /// Files on the way that the compiler has not read since their last edit: calls can be missing there.
    public var unbuilt: [String]

    /// What every flow of a graph needs. Made once when many flows are asked for.
    struct Lookup {
        var nodes: [String: Node]
        var calls: [String: [Edge]] = [:], implementations: [String: [Edge]] = [:]
        /// From an extension to the type it extends.
        var extended: [String: String]
        var readers: [String: [(screen: String, read: Read)]] = [:]
        private let told = Told()

        /// The conditions in plain words, by node. Finding the words is slow, and many flows pass the same code.
        private final class Told { var known: [String: [Story.Case]] = [:] }

        func branches(_ id: String) -> [(branch: Branch, when: Story.Case)] {
            let own = nodes[id]?.branches ?? []
            let cases = told.known[id] ?? own.map { Story.Case(text: $0.plain ?? $0.conditions.joined(separator: ", "), isPlain: $0.plain != nil, isError: $0.isError) }
            told.known[id] = cases
            return Array(zip(own, cases))
        }

        init(_ graph: Graph) {
            nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
            extended = Dictionary(graph.edges.filter { $0.detail == "extension" }.map { ($0.from, $0.to) }, uniquingKeysWith: { first, _ in first })
            // Python: to call a class is to call its `__init__`.
            let makers = graph.metadata.language != "python" ? [:] : Dictionary(graph.nodes.filter { $0.declaration == "init" }.compactMap { node in node.parent.map { ($0, node.id) } }) { first, _ in first }
            for var edge in graph.edges + (graph.callbacks ?? []) {
                if edge.kind == .calls, let maker = makers[edge.to] { edge.to = maker }
                // Python: `python work.py` runs the code of that file.
                guard edge.from != edge.to && (nodes[edge.to]?.kind == .function || edge.detail == "run") && (edge.kind == .calls || edge.kind == .references) else { continue }
                if edge.detail == "override" { implementations[edge.to, default: []].append(edge) } else { calls[edge.from, default: []].append(edge) }
            }
            for node in graph.nodes {
                guard let reads = node.reads else { continue }
                var type: Node? = node
                while let current = type, current.kind == .function { type = current.parent.flatMap { nodes[$0] } }
                guard let type else { continue }
                for read in reads { readers[read.what, default: []].append((extended[type.id] ?? type.id, read)) }
            }
        }
    }

    /// Follows calls from a function, or from one of a declaration's taps. With `changes`, steps say what changed in them.
    public init?(from id: String, tap index: Int? = nil, in graph: Graph, depth: Int = 6, changes: ChangeSet? = nil) {
        self.init(from: id, tap: index, in: graph, Lookup(graph), depth: depth, changes: changes)
    }

    init?(from id: String, tap index: Int? = nil, in graph: Graph, _ lookup: Lookup, depth: Int = 6, changes: ChangeSet? = nil) {
        let nodes = lookup.nodes, calls = lookup.calls, implementations = lookup.implementations, readers = lookup.readers
        let trigger = id.hasPrefix("trigger:") ? graph.nodes.lazy.compactMap { node in node.triggers?.first { $0.id == id }.map { (node: node.id, lines: $0.lines) } }.first : nil
        let id = trigger?.node ?? id
        guard let start = nodes[id], index != nil || trigger != nil || start.kind == .function else { return nil }
        let tap = index.flatMap { start.taps?.indices.contains($0) == true ? start.taps![$0] : nil }
        if index != nil, tap == nil { return nil }
        let range = tap?.lines ?? trigger?.lines
        func inTap(_ line: Int) -> Bool { range.map { $0.start <= line && line <= $0.end } ?? true }

        // Breadth first: each function is opened where it is closest to the start.
        struct Call { var to: String, line: Int?, confirmed: Bool, passed: Bool, implementation: Bool, lines: [Int] = [] }
        func next(_ from: String) -> [Call] {
            var found: [String: Call] = [:]
            for edge in calls[from] ?? [] {
                guard let line = from == id ? edge.lines.filter(inTap).min() : edge.line ?? 0 else { continue }
                var call = Call(to: edge.to, line: line, confirmed: edge.source == .index, passed: edge.kind == .references, implementation: false)
                call.lines = from == id ? edge.lines.filter(inTap) : edge.lines
                // Called and passed on: the call says more.
                if found[edge.to]?.passed != false { found[edge.to] = call }
            }
            return found.values.sorted { ($0.line ?? 0, $0.to) < ($1.line ?? 0, $1.to) }
                + (implementations[from] ?? []).sorted { $0.from < $1.from }.map {
                    Call(to: $0.from, line: nil, confirmed: $0.source == .index, passed: false, implementation: true)
                }
        }
        var opened: [String: [Call]] = [id: next(id)], owner: [String: String] = [:], cut: [String: Int] = [:]
        var level = [id]
        for distance in stride(from: 1, through: depth, by: 1) {
            var following: [String] = []
            for from in level {
                for call in opened[from]! where opened[call.to] == nil {
                    owner[call.to] = from
                    opened[call.to] = next(call.to)
                    following.append(call.to)
                }
            }
            if distance == depth {
                for last in following {
                    let calls = opened[last]!, known = calls.filter { opened[$0.to] != nil }
                    cut[last] = calls.count - known.count
                    opened[last] = known
                }
            }
            level = following
        }

        var status: [String: Change] = [:]
        for change in changes?.changes ?? [] { if let id = change.id { status[id] = change } }
        var uses: [String: [Edge]] = [:]
        if !status.isEmpty {
            for edge in graph.edges where edge.kind != .contains && status[edge.to]?.status == .modified { uses[edge.from, default: []].append(edge) }
        }
        func mark(_ id: String) -> Mark? {
            // A new type stands for everything in it.
            var node = nodes[id]
            while let current = node {
                if status[current.id]?.status == .added { return .added }
                node = current.parent.flatMap { nodes[$0] }
            }
            // Of the start, only the tapped control's lines count, not the whole screen.
            let isTap = id == start.id && range != nil
            if let change = status[id], !isTap || change.lines.contains(where: inTap) { return .modified }
            return uses[id]?.contains { !isTap || $0.lines.contains(where: inTap) } == true ? .uses : nil
        }

        func effects(_ id: String) -> [Effect] { nodes[id]?.effects ?? [] }
        let own = effects(id).filter { inTap($0.line) }
        var matters = Set(opened.keys.filter { $0 != id && (!effects($0).isEmpty || cut[$0, default: 0] > 0 || [.added, .modified].contains(mark($0))) })
        var grew = true
        while grew {
            grew = false
            for (from, calls) in opened where !matters.contains(from) && calls.contains(where: { matters.contains($0.to) }) {
                matters.insert(from)
                grew = true
            }
        }
        // With no effect anywhere, the calls themselves are the answer.
        let everything = matters.isEmpty && own.isEmpty

        func module(_ id: String) -> String {
            var node = nodes[id]
            while let current = node, current.kind != .module { node = current.parent.flatMap { nodes[$0] } }
            return node?.name ?? ""
        }
        func plain(_ id: String, _ call: Call?) -> Step {
            let node = nodes[id]!
            var step = Step(id: id, name: nodes.label(id), module: module(id), doc: node.doc, path: node.path, line: node.lineRange?.start)
            step.mark = mark(id)
            if let call {
                (step.calledAt, step.confirmed, step.passed, step.implementation) = (call.line, call.confirmed, call.passed, call.implementation)
            }
            return step
        }
        func build(_ id: String, _ call: Call?) -> Step {
            var step = plain(id, call)
            step.effects = call == nil ? own : effects(id)
            step.cut = cut[id] ?? 0
            for call in opened[id]! where call.to != start.id {
                if !everything, !matters.contains(call.to) {
                    step.helpers.append(Link(id: call.to, name: nodes.label(call.to), mark: mark(call.to)))
                } else if owner[call.to] == id {
                    var child = build(call.to, call)
                    // A function that only passes the call on becomes a note on the next one.
                    if !everything, child.mark == nil, child.effects.isEmpty, child.helpers.isEmpty, child.cut == 0, child.steps.count == 1, !child.steps[0].repeated {
                        var only = child.steps[0]
                        only.via.insert(child.name, at: 0)
                        only.calledAt = child.calledAt
                        only.confirmed = only.confirmed && child.confirmed
                        only.passed = only.passed || child.passed
                        child = only
                    }
                    step.steps.append(child)
                } else {
                    var again = plain(call.to, call)
                    again.repeated = true
                    step.steps.append(again)
                }
            }
            return step
        }
        let files = Set(opened.keys.compactMap { nodes[$0]?.path })
        let index = graph.metadata.index
        // Only a compiler reads Swift again when it builds.
        unbuilt = graph.metadata.language == "python" ? [] : (index.map { files.intersection($0.staleFiles + $0.missingFiles) } ?? files).sorted()
        self.title = tap?.title
        self.depth = depth
        self.start = build(id, nil)
        if let range { self.start.line = range.start }

        // MARK: The story

        var story = Story()
        typealias Case = (choice: String, kind: Branch.Kind, when: Story.Case)
        func branches(_ id: String) -> [(branch: Branch, when: Story.Case)] {
            // A condition around the button itself was true when it was pressed.
            lookup.branches(id).filter { id != start.id || range == nil || inTap($0.branch.lines.start) && inTap($0.branch.lines.end) }
        }
        /// The cases around a line, the outermost first.
        func cases(_ id: String, _ line: Int) -> [Case] {
            let around = branches(id).filter { $0.branch.lines.start <= line && line <= $0.branch.lines.end }
            // `if a { b() } else { c() }` on one line does not say which one it is.
            return around.filter { one in !around.contains { $0.branch.choice == one.branch.choice && $0.branch != one.branch } }
                .sorted { ($0.branch.lines.start, -$0.branch.lines.end, $0.branch.choice) < ($1.branch.lines.start, -$1.branch.lines.end, $1.branch.choice) }
                .map { ("\(id)#\($0.branch.choice)", $0.branch.kind, $0.when) }
        }
        func line(_ id: String, _ effects: [Effect], sure: Bool) -> Story.Line {
            let node = nodes[id]!
            return Story.Line(id: id, name: nodes.label(id), path: node.path, line: effects.first?.line ?? node.lineRange?.start, confirmed: sure, mark: mark(id), effects: effects)
        }
        var lines: [(cases: [Case], line: Story.Line?)] = []
        func tell(_ from: String, _ around: [Case], sure: Bool) {
            let isStart = from == start.id, all = isStart ? own : effects(from)
            var items: [(at: Int, write: () -> Void)] = [], always: [Effect] = [], sometimes: [(cases: [Case], effects: [Effect])] = []
            for effect in all {
                let cases = cases(from, effect.line)
                if cases.isEmpty { always.append(effect) } else if let same = sometimes.firstIndex(where: { $0.cases.map(\.when) == cases.map(\.when) && $0.cases.map(\.choice) == cases.map(\.choice) }) { sometimes[same].effects.append(effect) } else { sometimes.append((cases, [effect])) }
            }
            if isStart { story.start = always } else if !always.isEmpty || sometimes.isEmpty && [.added, .modified].contains(mark(from)) { lines.append((around, line(from, always, sure: sure))) }
            for (cases, effects) in sometimes { items.append((effects[0].line, { lines.append((around + cases, line(from, effects, sure: sure))) })) }
            for call in opened[from]! where call.to != start.id && owner[call.to] == from && (everything || matters.contains(call.to)) {
                let places = call.lines.map { cases(from, $0) }
                var shared = places.first ?? [], at = call.lines.min() ?? Int.max
                for other in places.dropFirst() { shared = Array(zip(shared, other).prefix { $0.choice == $1.choice && $0.when == $1.when }.map(\.0)) }
                // Called in several cases: it comes after them.
                if let first = places.first, shared.count < first.count { at = call.lines.max()! }
                items.append((at, {
                    let before = lines.count
                    if !everything { tell(call.to, around + shared, sure: sure && call.confirmed) }
                    if everything, before == lines.count { lines.append((around + shared, line(call.to, [], sure: call.confirmed))) }
                }))
            }
            // The ways out when something is missing or goes wrong, if they can be said in plain words.
            if around.isEmpty, isStart || !all.isEmpty {
                for (branch, when) in branches(from) where branch.onlyLeaves && when.isError && when.isPlain && cases(from, branch.lines.start).count <= 1 {
                    items.append((branch.lines.start, { lines.append(([("\(from)#\(branch.choice)", branch.kind, when)], nil)) }))
                }
            }
            for item in items.enumerated().sorted(by: { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }) { item.element.write() }
        }
        tell(start.id, [], sure: true)
        // All of it in one case: said once, not around every step.
        while story.start.isEmpty, let first = lines.first(where: { $0.line != nil })?.cases.first, lines.allSatisfy({ $0.line == nil || $0.cases.first.map { $0.choice == first.choice && $0.when == first.when } == true }) {
            story.given.append(first.when)
            for index in lines.indices where lines[index].line != nil { lines[index].cases.removeFirst() }
        }
        var last: String?
        for (cases, line) in lines {
            guard let first = cases.first else {
                story.blocks.append(Story.Block(step: line))
                last = nil
                continue
            }
            if last != first.choice { story.blocks.append(Story.Block(options: [])) }
            last = first.choice
            let block = story.blocks.count - 1
            var option = story.blocks[block].options!.firstIndex { $0.when == first.when }
            if option == nil {
                story.blocks[block].options!.append(Story.Option(when: first.when))
                option = story.blocks[block].options!.count - 1
            }
            if var line {
                line.also = cases.dropFirst().map(\.when)
                story.blocks[block].options![option!].lines.append(line)
            }
        }

        // What changed, and who shows it.
        var seen: Set<String> = []
        for (effect, _) in self.effects where effect.kind == .state && seen.insert(effect.what).inserted {
            let found = Dictionary(grouping: readers[effect.what] ?? [], by: \.screen)
            story.changes.append(Story.Change(what: effect.what, isGuess: effect.source == .syntax || found.values.contains { $0.allSatisfy { $0.read.source == .syntax } }, screens: found.keys.sorted()))
        }
        self.story = story
    }

    /// What the flow reaches: each thing once per function, the closest to the start first.
    public var effects: [(effect: Effect, step: Step)] {
        var found: [(Effect, Step)] = [], level = [start], seen: Set<String> = []
        while !level.isEmpty {
            for step in level {
                for effect in step.effects where seen.insert("\(step.id) \(effect.what)").inserted { found.append((effect, step)) }
            }
            level = level.flatMap(\.steps)
        }
        return found
    }
}

extension Flow {
    public func markdown(language: String) -> String {
        func say(_ en: String, _ tr: String) -> String { language == "tr" ? tr : en }
        func kind(_ effect: Effect) -> String { effect.kind.words[language] ?? effect.kind.rawValue }
        func guess(_ source: Edge.Source) -> String { source == .index ? "" : say(" (best guess by name)", " (isimle eşleşti)") }

        let heading = title.map { "“\($0)” (\(start.name))" } ?? start.name
        var lines = ["# \(heading)", "", "`\(start.path)\(start.line.map { ":\($0)" } ?? "")`", "", "## \(say("What it reaches", "Nereye ulaşıyor"))", ""]
        let effects = self.effects
        if !unbuilt.isEmpty {
            let names = unbuilt.prefix(3).map { "`\($0)`" }.joined(separator: ", ") + (unbuilt.count > 3 ? "…" : "")
            lines += [say("Some calls can be missing: files on the way were edited after their last build, or never built (\(names)).",
                          "Bazı çağrılar eksik olabilir: yoldaki bazı dosyalar son derlemeden sonra değişti ya da hiç derlenmedi (\(names))."), ""]
        }
        if !effects.isEmpty { lines += [say("Everything it can reach. Which of it runs depends on the conditions in the code.", "Ulaşabileceği her yer. Hangisinin çalışacağı koddaki koşullara bağlı."), ""] }
        if effects.isEmpty { lines.append(say("No network, file, system or state change was found.", "Ağ, dosya, sistem veya state değişikliği bulunmadı.")) }
        for kind in Effect.Kind.allCases {
            let found = effects.filter { $0.effect.kind == kind }
            guard !found.isEmpty else { continue }
            lines.append("- **\(kind.words[language] ?? "")**")
            // The closest ones say most; the rest are in the steps below.
            for (effect, step) in found.prefix(6) { lines.append("  - `\(effect.what)`\(guess(effect.source)), \(step.name) (`\(step.path):\(effect.line)`)") }
            if found.count > 6 { lines.append("  - " + say("\(found.count - 6) more, further away", "\(found.count - 6) tane daha, daha uzakta")) }
        }
        lines += ["", "## \(say("Step by step", "Adım adım"))", ""]

        func write(_ step: Step, _ indent: String) {
            var notes: [String] = []
            if step.implementation { notes.append(say("one of the implementations", "uygulamalardan biri")) }
            if step.passed { notes.append(say("passed on, runs later", "değer olarak verilir, sonra çalışır")) }
            if !step.via.isEmpty { notes.append(say("through ", "aradan geçtiği: ") + step.via.map { "`\($0)`" }.joined(separator: ", ")) }
            if !step.confirmed { notes.append(say("best guess by name", "isimle eşleşti")) }
            if step.repeated { notes.append(say("shown elsewhere in this flow", "bu akışta başka yerde açık")) }
            if step.cut > 0 { notes.append(say("\(step.cut) more calls not followed, see --depth", "\(step.cut) çağrı daha izlenmedi, bkz. --depth")) }
            lines.append("\(indent)- **`\(step.name)`** \(step.module), `\(step.path)\(step.line.map { ":\($0)" } ?? "")`"
                + (notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"))
            for effect in step.effects { lines.append("\(indent)  - \(kind(effect)): `\(effect.what)`, \(say("line", "satır")) \(effect.line)\(guess(effect.source))") }
            if !step.helpers.isEmpty {
                lines.append("\(indent)  - \(say("No effect found in", "Etki bulunmayan")) \(step.helpers.count): " + step.helpers.prefix(8).map { "`\($0.name)`" }.joined(separator: ", ")
                    + (step.helpers.count > 8 ? "…" : ""))
            }
            for next in step.steps { write(next, indent + "  ") }
        }
        write(start, "")
        return lines.joined(separator: "\n") + "\n"
    }
}

extension Graph {
    /// Taps and functions that `text` can mean: an id, `Type.method(_:)`, `method`, a button's text or `File.swift:120`. The closest kind of match only.
    public func flowStarts(matching text: String) -> [(id: String, tap: Int?)] {
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        let functions = nodes.filter { $0.kind == .function }
        let taps = nodes.flatMap { node in (node.taps ?? []).enumerated().map { (id: node.id, index: $0.offset, tap: $0.element, path: node.path) } }
        func bare(_ name: String) -> String { String(name.prefix { $0 != "(" }) }
        let place = text.split(separator: ":"), line = place.count == 2 ? Int(place[1]) : nil

        let attempts: [() -> [(id: String, tap: Int?)]] = [
            { functions.filter { $0.id == text }.map { ($0.id, nil) } },
            { taps.filter { $0.tap.title == text }.map { ($0.id, $0.index) } },
            { functions.filter { byID.label($0.id) == text }.map { ($0.id, nil) } },
            { functions.filter { bare(byID.label($0.id)) == text || bare($0.name) == text || $0.name == text }.map { ($0.id, nil) } },
            { taps.filter { $0.tap.title?.lowercased() == text.lowercased() }.map { ($0.id, $0.index) } },
            { line == nil ? [] : taps.filter { "/\($0.path)".hasSuffix("/\(place[0])") && $0.tap.lines.start <= line! && line! <= $0.tap.lines.end }.map { ($0.id, $0.index) } },
            { nodes.filter { ($0.kind == .screen || $0.kind == .type) && $0.name == text }
                .flatMap { type in taps.filter { $0.id == type.id || byID[$0.id]?.parent == type.id }.map { ($0.id, $0.index) } } },
        ]
        for attempt in attempts {
            let found = attempt()
            if !found.isEmpty { return found }
        }
        return []
    }
}
