import ArchLensCore

/// Links between code that never calls each other by name: a closure kept for later, a case of an enum
/// that other code answers, a message to another program.
extension Linker {
    /// What the compiler says about the cases of enums: by file and position. A file it has not read is absent.
    typealias KnownCases = [Int: [Position: String]]

    private struct Place { var id: String, line: Int, path: String }

    /// The calls written on some lines of a declaration.
    private struct Calls {
        let byOwner: [String: [Edge]]
        init(_ edges: [Edge]) { byOwner = Dictionary(grouping: edges.filter { $0.kind == .calls || $0.kind == .references && $0.to.hasPrefix("function:") }, by: \.from) }
        func on(_ lines: LineRange, of id: String) -> [String] {
            (byOwner[id] ?? []).filter { $0.detail != "override" && $0.detail != "extension" && $0.lines.contains { lines.start <= $0 && $0 <= lines.end } }.map(\.to)
        }
    }

    private func isTest(_ file: Int) -> Bool { files[file].module.hasSuffix("Tests") }

    /// Best guesses that stay in one program, and messages between programs.
    func handOvers(_ edges: [Edge], cases known: KnownCases = [:]) -> (callbacks: [Edge], network: [Edge]) {
        let closures = callbacks(edges), calls = Calls(edges + closures)
        let enums = Enums(self, known)
        return (closures + answers(calls, enums), network(edges, calls, enums) + sockets(edges))
    }

    // MARK: Sockets

    /// A script kept as text (`#!`) that talks to a Unix socket, and the code that takes the socket's connections:
    /// a type that writes the socket's name itself, or else uses a type that does.
    private func sockets(_ edges: [Edge]) -> [Edge] {
        var named: [String: Set<String>] = [:], listeners: [String: [String]] = [:], typeOf: [String: String] = [:]
        var scripts: [(name: String, id: String, line: Int, path: String)] = []
        for (file, entry) in files.enumerated() where !isTest(file) {
            for (index, declaration) in entry.facts.declarations.enumerated() {
                let id = ids[file][index], type = enclosingType(index, file) ?? id
                typeOf[id] = type
                if declaration.triggers.contains(where: { $0.kind == .message && $0.event == "socket" }) { listeners[type, default: []].append(id) }
            }
            for socket in entry.facts.sockets {
                let id = ids[file][socket.owner]
                if socket.isScript {
                    scripts.append((socket.name, id, entry.facts.declarations[socket.owner].start.line, entry.facts.path))
                } else {
                    named[enclosingType(socket.owner, file) ?? id, default: []].insert(socket.name)
                }
            }
        }
        guard !scripts.isEmpty, !listeners.isEmpty else { return [] }
        func names(_ type: String) -> Set<String> {
            if let own = named[type] { return own }
            let used = Set(edges.lazy.filter { $0.kind != .contains && typeOf[$0.from] == type }.map { typeOf[$0.to] ?? $0.to })
            return used.reduce(into: Set()) { $0.formUnion(named[$1] ?? []) }
        }
        var found: [Edge] = [], seen = Set<String>()
        for (type, ids) in listeners.sorted(by: { $0.key < $1.key }) {
            let heard = names(type)
            for script in scripts where heard.contains(script.name) && typeOf[script.id] != type {
                for id in ids where seen.insert("\(script.id)|\(id)").inserted {
                    found.append(Edge(from: script.id, to: id, kind: .network, confidence: 0.6, line: script.line, path: script.path, detail: "socket"))
                }
            }
        }
        return found
    }

    // MARK: Closures

    /// More places than this pass a closure to it: a general part such as a button, where a link says nothing.
    private static let generalLimit = 8

    /// Links whoever calls a closure property to what the closure assigned or passed to it calls.
    private func callbacks(_ edges: [Edge]) -> [Edge] {
        let calls = Calls(edges)
        // Who runs each property that holds a closure, by its type and name.
        var runners: [String: [Place]] = [:], holders: [String: Set<String>] = [:]
        for (file, entry) in files.enumerated() {
            for (index, declaration) in entry.facts.declarations.enumerated() where !declaration.closureProperties.isEmpty {
                holders[typeNode(index, file), default: []].formUnion(declaration.closureProperties)
            }
        }
        for (file, entry) in files.enumerated() {
            // `client.onEvent = { … }` and `Row(onTap: onTap)` name the closure, but do not run it.
            var named: Set<String> = []
            for (index, declaration) in entry.facts.declarations.enumerated() {
                for callback in declaration.callbacks { named.insert("\(index)|\(callback.property)|\(callback.line)") }
                for handler in declaration.handlers where !handler.passed.isEmpty {
                    guard let type = resolveType([handler.callee], declaration.innerScope, file)?.candidate.id, let properties = holders[type] else { continue }
                    for (label, passed) in handler.passed where properties.contains(label) { named.insert("\(index)|\(passed.last!)|\(handler.arguments[label]!.start)") }
                }
            }
            for use in entry.facts.uses {
                guard let from = use.from, let name = use.chain.last else { continue }
                switch use.kind {
                case .call, .reference, .passed: break
                default: continue
                }
                guard let type = use.chain.count == 1 ? enclosingType(from, file) : type(of: use.chain.dropLast(), from, file) else { continue }
                // `onEvent(x)` runs it also when the source does not say that it is a closure.
                if case .call = use.kind {} else if holders[type]?.contains(name) != true || named.contains("\(from)|\(name)|\(use.line)") { continue }
                runners["\(type)|\(name)", default: []].append(Place(id: ids[file][from], line: use.line, path: entry.facts.path))
            }
        }

        // `KeyPress(onDown: onDown)`: whoever runs the inner one runs the outer one.
        var inner: [String: Set<String>] = [:], given: [(property: String, owner: String, lines: LineRange, function: String?)] = []
        for (file, entry) in files.enumerated() where !isTest(file) {
            for (index, declaration) in entry.facts.declarations.enumerated() {
                let own = enclosingType(index, file)
                for callback in declaration.callbacks {
                    guard let type = callback.receiver.isEmpty ? own : type(of: callback.receiver[...], index, file) else { continue }
                    // `client.onEvent = handle`
                    var function: String?
                    if let name = callback.function, holders[type]?.contains(callback.property) == true, declaration.values[name] == nil, !declaration.parameters.contains(where: { $0.name == name }) {
                        function = resolveFunction([name], [], declaration.innerScope, file)?.candidate.id
                    }
                    given.append(("\(type)|\(callback.property)", ids[file][index], callback.lines, function))
                }
                for handler in declaration.handlers {
                    guard let type = resolveType([handler.callee], declaration.innerScope, file)?.candidate.id, let properties = holders[type] else { continue }
                    let unnamed = properties.filter { handler.arguments[$0] == nil }
                    for name in properties {
                        guard let lines = handler.arguments[name] ?? (unnamed == [name] ? handler.trailing : nil) else { continue }
                        if let passed = handler.passed[name], passed.count == 1, let own, holders[own]?.contains(passed[0]) == true {
                            inner["\(own)|\(passed[0])", default: []].insert("\(type)|\(name)")
                        } else {
                            given.append(("\(type)|\(name)", ids[file][index], lines, nil))
                        }
                    }
                }
            }
        }
        func everyone(_ property: String) -> [Place] {
            var seen: Set<String> = [], next = [property], found: [Place] = []
            while let each = next.popLast() {
                guard seen.insert(each).inserted else { continue }
                found += runners[each] ?? []
                next += (inner[each] ?? []).sorted()
            }
            return found
        }

        var found = Found()
        for (property, places) in Dictionary(grouping: given, by: \.property).sorted(by: { $0.key < $1.key }) where places.count <= Self.generalLimit {
            let runners = everyone(property)
            for place in places {
                // `Bar(press: { … })` on one line also makes the bar.
                for target in Set(calls.on(place.lines, of: place.owner) + [place.function].compactMap { $0 }).sorted() where !property.hasPrefix(target + "|") {
                    for runner in runners where runner.id != target { found.add(runner, target, .calls, 0.6, "callback") }
                }
            }
        }
        return found.edges
    }

    /// `runner.output`: follows the written types.
    private func type(of chain: ArraySlice<String>, _ index: Int, _ file: Int) -> String? {
        guard let first = chain.first else { return enclosingType(index, file) }
        let declaration = files[file].facts.declarations[index]
        let written = declaration.values[first].map { (chain: $0, scope: declaration.scope, file: file) } ?? enclosingType(index, file).flatMap { properties[$0]?[first] }
        var type = written.flatMap { resolveType($0.chain, $0.scope, $0.file)?.candidate.id }
        for name in chain.dropFirst() { type = type.flatMap { properties[$0]?[name] }.flatMap { resolveType($0.chain, $0.scope, $0.file)?.candidate.id } }
        return type
    }

    /// One edge per pair.
    private struct Found {
        private(set) var edges: [Edge] = []
        private var places: [String: Int] = [:]
        mutating func add(_ from: Place, _ to: String, _ kind: Edge.Kind, _ confidence: Double, _ detail: String) {
            if let known = places["\(from.id)|\(to)"] { return edges[known].repeated(at: from.line, in: from.path) }
            places["\(from.id)|\(to)"] = edges.count
            edges.append(Edge(from: from.id, to: to, kind: kind, confidence: confidence, line: from.line, path: from.path, detail: detail))
        }
    }

    // MARK: Enums

    /// Which enum a case belongs to. The compiler knows; without it, the written types around it say it.
    private struct Enums {
        private let linker: Linker, known: KnownCases
        /// By the enum's node id.
        private(set) var cases: [String: Set<String>] = [:]
        /// `case deep, shallow` is an option; a message has something to say: `case play(id), stop`.
        private(set) var messages: Set<String> = []

        init(_ linker: Linker, _ known: KnownCases) {
            (self.linker, self.known) = (linker, known)
            for (file, entry) in linker.files.enumerated() {
                for (index, declaration) in entry.facts.declarations.enumerated() where !declaration.cases.isEmpty {
                    cases[linker.ids[file][index]] = Set(declaration.cases.map(\.name))
                    if declaration.carriesValues { messages.insert(linker.ids[file][index]) }
                }
            }
        }

        private func type(_ chain: [String]?, _ scope: [String], _ file: Int, has names: Set<String>) -> String? {
            guard let chain, let id = linker.resolveType(chain, scope, file)?.candidate.id, cases[id]?.isSuperset(of: names) == true else { return nil }
            return id
        }

        func given(_ made: GivenCase, _ owner: Int, _ file: Int) -> String? {
            if let known = known[file] { return known[made.at] }
            let declaration = linker.files[file].facts.declarations[owner], scope = declaration.innerScope, names: Set = [made.name]
            var found = made.type.flatMap { type($0, scope, file, has: names) }
            if made.type == nil {
                if let callee = made.callee {
                    if let function = linker.resolveFunction(callee, [], scope, file)?.candidate {
                        let target = linker.files[function.file].facts.declarations[linker.ids[function.file].firstIndex(of: function.id)!]
                        found = target.values.values.lazy.compactMap { type($0, target.scope, function.file, has: names) }.first
                    }
                } else { found = type(declaration.result, declaration.scope, file, has: names) }
            }
            return found.map { "\($0).\(made.name)" }
        }

        /// The enum that a `switch` asks about.
        func answered(_ asked: AnsweredCases, _ owner: Int, _ file: Int) -> String? {
            if let known = known[file] {
                return asked.cases.lazy.compactMap { each in known[each.at].map { String($0.dropLast(each.name.count + 1)) } }.first
            }
            let declaration = linker.files[file].facts.declarations[owner], names = asked.names
            if let parameter = asked.parameter, let id = type(declaration.values[parameter], declaration.scope, file, has: names) { return id }
            // One name alone, such as `error`, can be any enum.
            guard names.count > 1 else { return nil }
            let all = cases.filter { $0.value.isSuperset(of: names) }
            return all.count == 1 ? all.first!.key : nil
        }
    }

    /// Enums whose values are stored or sent: written as Codable anywhere.
    private func codable() -> Set<String> {
        var found: Set<String> = []
        for (file, entry) in files.enumerated() {
            for (index, declaration) in entry.facts.declarations.enumerated() where declaration.kind != .function {
                if declaration.inheritedTexts.contains(where: { $0.contains(/\b(Codable|Encodable|Decodable)\b/) }) { found.insert(typeNode(index, file)) }
            }
        }
        return found
    }

    /// More functions than this answer an enum: it is a state or a style that many ask about, not a message.
    private static let answerLimit = 4

    /// `return [.play(id)]` runs the code after `case .play` in the function that is given the list.
    private func answers(_ calls: Calls, _ enums: Enums) -> [Edge] {
        let stored = codable()
        var handlers: [String: [(id: String, cases: AnsweredCases)]] = [:]
        for (file, entry) in files.enumerated() where !isTest(file) {
            for (asked, owner) in entry.facts.answered where asked.parameter != nil {
                guard let type = enums.answered(asked, owner, file), enums.messages.contains(type), !stored.contains(type) else { continue }
                handlers[type, default: []].append((ids[file][owner], asked))
            }
        }
        var found = Found()
        for (file, entry) in files.enumerated() where !isTest(file) {
            for (made, owner) in entry.facts.given where !made.isKept {
                guard let key = enums.given(made, owner, file) else { continue }
                let from = Place(id: ids[file][owner], line: made.at.line, path: entry.facts.path), answers = handlers[String(key.dropLast(made.name.count + 1))] ?? []
                guard Set(answers.map(\.id)).count <= Self.answerLimit else { continue }
                for handler in answers where handler.id != from.id {
                    for each in handler.cases.cases where each.name == made.name {
                        // What the case calls; when it calls nothing of the project, the code of the case itself.
                        let runs = calls.on(each.lines, of: handler.id).filter { kinds[$0] == .function }
                        for target in runs.isEmpty ? [handler.id] : runs where target != from.id { found.add(from, target, .calls, 0.6, "answer") }
                    }
                }
            }
        }
        return found.edges
    }

    // MARK: Network

    /// A message has two ends in different programs: one codes it and sends it, the other reads it and answers it.
    private func network(_ edges: [Edge], _ calls: Calls, _ enums: Enums) -> [Edge] {
        // Functions that write to the network, and those that it starts.
        var writers: [String: Int] = [:], readers: Set<String> = [], typeOf: [String: String] = [:], moduleOf: [String: Int] = [:]
        let transports = Set(["receiveMessage", "receive", "socket", "onReceive"])
        for (file, entry) in files.enumerated() where !isTest(file) {
            for (index, declaration) in entry.facts.declarations.enumerated() {
                let id = ids[file][index]
                moduleOf[id] = file
                typeOf[id] = enclosingType(index, file) ?? "file:\(entry.facts.path)"
                if let sent = declaration.effects.first(where: { $0.kind == .network && $0.what.lowercased().contains("send") }) { writers[id] = sent.line }
                if declaration.triggers.contains(where: { $0.kind == .message && transports.contains($0.event) || $0.kind == .web }) { readers.insert(id) }
            }
        }
        guard !writers.isEmpty || !readers.isEmpty else { return [] }

        // The types that the code turns into bytes and back, and where.
        var coders: [(type: String, id: String, side: String, file: Int, coded: Coded)] = []
        for (file, entry) in files.enumerated() where !isTest(file) {
            for (value, owner) in entry.facts.coded {
                let declaration = entry.facts.declarations[owner], scope = declaration.innerScope
                var type = value.type.flatMap { resolveType($0, scope, file)?.candidate.id ?? ($0.count == 1 ? declaration.values[$0[0]].flatMap { resolveType($0, scope, file)?.candidate.id } : nil) }
                // `WireCoding.decode(data)` says in its result what it is.
                if type == nil, let function = value.callee.flatMap({ resolveFunction($0, [], scope, file) })?.candidate {
                    let target = files[function.file].facts.declarations[ids[function.file].firstIndex(of: function.id)!]
                    type = target.result.flatMap { resolveType($0, target.scope, function.file)?.candidate.id }
                }
                let id = ids[file][owner]
                if let type, let side = typeOf[id], side != type { coders.append((type, id, side, file, value)) }
            }
        }

        /// The enums that travel in each coded type, itself included.
        let stored = codable()
        func carried(_ type: String) -> Set<String> {
            Set((properties[type] ?? [:]).values.compactMap { resolveType($0.chain, $0.scope, $0.file)?.candidate.id }.filter { enums.cases[$0] != nil } + (enums.cases[type] != nil ? [type] : []))
        }
        var senders: [String: Set<String>] = [:], receivers: [String: Set<String>] = [:], containers: Set<String> = []
        for coder in coders where stored.contains(coder.type) {
            for type in carried(coder.type) {
                if coder.coded.isDecoded { receivers[type, default: []].insert(coder.id) } else { senders[type, default: []].insert(coder.side) }
            }
            containers.insert(coder.type)
        }

        // The types next to the network: they write or read themselves, or they call the type that codes.
        func near(_ own: Set<String>) -> Set<String> {
            own.union(edges.lazy.filter { $0.kind == .calls }.compactMap { edge in typeOf[edge.from].flatMap { own.contains($0) ? typeOf[edge.to] ?? edge.to : nil } })
        }
        let writing = near(Set(writers.keys.compactMap { typeOf[$0] })), reading = near(Set(readers.compactMap { typeOf[$0] }))

        var sent: [MessageEnd] = [], answered: [MessageEnd] = []
        for (file, entry) in files.enumerated() where !isTest(file) {
            for (made, owner) in entry.facts.given {
                let id = ids[file][owner]
                guard let key = enums.given(made, owner, file), let side = typeOf[id] else { continue }
                let type = String(key.dropLast(made.name.count + 1))
                // The code that turns the message into bytes builds it too.
                guard let coding = senders[type], coding.contains(side), !containers.contains(side), side != type else { continue }
                sent.append(MessageEnd(message: key, id: id, side: side, line: made.at.line, path: entry.facts.path, isSure: writing.contains(side)))
            }
            for (asked, owner) in entry.facts.answered {
                let id = ids[file][owner]
                guard let type = enums.answered(asked, owner, file), receivers[type]?.contains(id) == true, let side = typeOf[id] else { continue }
                for each in asked.cases {
                    answered.append(MessageEnd(message: "\(type).\(each.name)", id: id, side: side, line: each.at.line, path: entry.facts.path, isSure: reading.contains(side),
                                               runs: calls.on(each.lines, of: id).filter { kinds[$0] == .function && typeOf[$0] == side }))
                }
            }
        }
        // A type without cases that one program codes and another, which does not know it, decodes.
        for coder in coders where stored.contains(coder.type) && enums.cases[coder.type] == nil && carried(coder.type).isEmpty {
            let end = MessageEnd(message: coder.type, id: coder.id, side: "module:\(files[coder.file].module)", line: coder.coded.at.line, path: files[coder.file].facts.path, isSure: false)
            if coder.coded.isDecoded { if reading.contains(coder.side) { answered.append(end) } } else if writing.contains(coder.side) { sent.append(end) }
        }
        var found = Graph.network(from: sent, to: answered)

        // The last step out and the first step in: `connection.send(data)` here, `connection.receiveMessage` there.
        var links = Set<String>()
        let ends = Set(found.compactMap { edge -> [String]? in
            guard let from = typeOf[edge.from], let to = typeOf[edge.to], edge.detail == "message", from != to else { return nil }
            return [from, to]
        })
        for end in ends {
            let out = writers.filter { writer in edges.contains { $0.kind == .calls && typeOf[$0.from] == typeOf[writer.key] && typeOf[$0.to] == end[0] } }
            let into = readers.filter { reader in edges.contains { $0.kind == .calls && $0.from == reader && typeOf[$0.to] == end[1] } }
            for (writer, line) in out.sorted(by: { $0.key < $1.key }) {
                for reader in into.sorted() where typeOf[reader] != typeOf[writer] && links.insert("\(writer)|\(reader)").inserted {
                    found.append(Edge(from: writer, to: reader, kind: .network, confidence: 0.6, line: line, path: files[moduleOf[writer]!].facts.path, detail: "connection"))
                }
            }
        }
        return found
    }
}
