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

    /// The tapped button's text.
    public var title: String?
    public var start: Step
    public var depth: Int
    /// Files on the way that the compiler has not read since their last edit: calls can be missing there.
    public var unbuilt: [String]

    /// Follows calls from a function, or from one of a declaration's taps. With `changes`, steps say what changed in them.
    public init?(from id: String, tap index: Int? = nil, in graph: Graph, depth: Int = 6, changes: ChangeSet? = nil) {
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        guard let start = nodes[id], index != nil || start.kind == .function else { return nil }
        let tap = index.flatMap { start.taps?.indices.contains($0) == true ? start.taps![$0] : nil }
        if index != nil, tap == nil { return nil }
        func inTap(_ line: Int) -> Bool { tap.map { $0.lines.start <= line && line <= $0.lines.end } ?? true }

        var calls: [String: [Edge]] = [:], implementations: [String: [Edge]] = [:]
        for edge in graph.edges where edge.from != edge.to && nodes[edge.to]?.kind == .function && (edge.kind == .calls || edge.kind == .references) {
            if edge.detail == "override" { implementations[edge.to, default: []].append(edge) } else { calls[edge.from, default: []].append(edge) }
        }

        // Breadth first: each function is opened where it is closest to the start.
        struct Call { var to: String, line: Int?, confirmed: Bool, passed: Bool, implementation: Bool }
        func next(_ from: String) -> [Call] {
            var found: [String: Call] = [:]
            for edge in calls[from] ?? [] {
                guard let line = from == id ? edge.lines.filter(inTap).min() : edge.line ?? 0 else { continue }
                let call = Call(to: edge.to, line: line, confirmed: edge.source == .index, passed: edge.kind == .references, implementation: false)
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
            let isTap = id == start.id && tap != nil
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
        unbuilt = (index.map { files.intersection($0.staleFiles + $0.missingFiles) } ?? files).sorted()
        self.title = tap?.title
        self.depth = depth
        self.start = build(id, nil)
        if let tap { self.start.line = tap.lines.start }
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
