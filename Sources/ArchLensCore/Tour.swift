import Foundation

/// A guided first look at a project, made from its graph alone.
public struct Tour: Codable, Sendable {
    /// By language code.
    public typealias Text = [String: String]

    public struct Item: Codable, Sendable {
        /// The node it shows.
        public var id: String
        public var name: String
        public var note: Text
        /// From the source's documentation comment, as written there.
        public var doc: String?
        public var path: String
        public var line: Int?
    }

    public struct Step: Codable, Sendable {
        public enum Kind: String, Codable, Sendable { case start, screens, flow, used, linked, risky }
        public var kind: Kind
        public var title: Text
        public var text: Text
        public var items: [Item]
        /// Where the flow of a `flow` step starts.
        public var flow: Start?
    }

    /// One of the flows that go through the most code.
    public struct Start: Codable, Sendable {
        /// As `Flow` takes them.
        public var id: String
        public var tap: Int?
        public var files: Int
        /// The screens that it can update.
        public var screens: Int
    }

    /// Steps the project has nothing for are left out.
    public var steps: [Step]

    public init(_ graph: Graph, plain: Plain) { steps = Guide(graph, plain).steps() }

    public func markdown(project: String, language: String) -> String {
        var lines = [language == "tr" ? "# \(project): projeye giriş turu" : "# \(project): a tour of the project"]
        for (number, step) in steps.enumerated() {
            lines += ["", "## \(number + 1). \(step.title[language] ?? "")", "", step.text[language] ?? "", ""]
            for (index, item) in step.items.enumerated() {
                let place = item.path + (item.line.map { ":\($0)" } ?? "")
                let note = [item.note[language], item.doc].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
                lines.append("\(step.kind == .flow ? "\(index + 1)." : "-") **`\(item.name)`**" + (note.isEmpty ? "" : ": \(note)")
                    + (place.isEmpty ? "" : " (`\(place)`)"))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

private struct Guide {
    let graph: Graph
    let nodes: [String: Node]
    let edges: [Edge]
    let extended: [String: String]
    let plain: Plain

    init(_ graph: Graph, _ plain: Plain) {
        self.graph = graph
        self.plain = plain
        nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        edges = graph.edges.filter { $0.kind != .contains && $0.kind != .network }
        extended = Dictionary(edges.filter { $0.detail == "extension" }.map { ($0.from, $0.to) }, uniquingKeysWith: { first, _ in first })
    }

    func steps() -> [Tour.Step] {
        ([start(), screens()] + flows() + places()).filter { !$0.items.isEmpty }
    }

    // MARK: Lookups

    private func ancestor(_ id: String, _ kinds: Node.Kind...) -> Node? {
        var node = nodes[id]
        while let current = node, !kinds.contains(current.kind) { node = current.parent.flatMap { nodes[$0] } }
        return node
    }
    private func module(_ id: String) -> Node? { ancestor(id, .module) }
    private func isTest(_ id: String) -> Bool { module(id)?.name.hasSuffix("Tests") == true }
    /// The type a node belongs to; for an extension, the type it extends.
    private func owner(_ id: String) -> String? { ancestor(id, .type, .screen).map { extended[$0.id] ?? $0.id } }

    private func item(_ node: Node, _ en: String, _ tr: String, line: Int? = nil) -> Tour.Item {
        Tour.Item(id: node.id, name: nodes.label(node.id), note: ["en": en, "tr": tr], doc: node.doc, path: node.path,
                  line: line ?? (node.kind == .file ? nil : node.lineRange?.start))
    }

    private func names(_ ids: some Sequence<String>, _ limit: Int) -> String {
        let all = Array(ids)
        return all.prefix(limit).compactMap { nodes[$0]?.name }.joined(separator: ", ") + (all.count > limit ? "…" : "")
    }

    private static func plural(_ count: Int, _ word: String) -> String { "\(count) \(word)\(count == 1 ? "" : "s")" }

    // MARK: Steps

    private var starts: [Node] {
        let found = graph.nodes.filter { node in
            !isTest(node.id) && (node.isEntry == true || node.inheritedTypes?.contains("App") == true
                || node.name == "main()" && node.parent.flatMap { nodes[$0] }?.isEntry != true
                || node.kind == .file && node.name == "main.swift")
        }
        return found.filter(isApp) + found.filter { !isApp($0) }
    }

    private func isApp(_ node: Node) -> Bool { node.inheritedTypes?.contains("App") == true }

    private func start() -> Tour.Step {
        let starts = starts
        let items = starts.map { node in
            // The app's own `@main`, when it is not the app itself.
            if !isApp(node), let app = starts.first(where: { isApp($0) && module($0.id)?.id == module(node.id)?.id }) {
                return item(node, "Also starts here: runs before \(app.name).", "Burada da başlar: \(app.name)'ten önce çalışır.")
            }
            let opens = edges.filter { $0.kind == .navigates && $0.from == node.id }.map(\.to)
            let name = module(node.id)?.name ?? ""
            return item(node, "Starts \(name)." + (opens.isEmpty ? "" : " Opens \(names(opens, 4))."),
                        "\(name) buradan başlar." + (opens.isEmpty ? "" : " Açtığı ekranlar: \(names(opens, 4))."))
        }
        return Tour.Step(kind: .start, title: ["en": "Where it starts", "tr": "Nerede başlıyor"], text: [
            "en": "The first code that runs. Reading from here shows what the app sets up.",
            "tr": "İlk çalışan kod. Buradan okumaya başlarsan uygulamanın neleri hazırladığını görürsün.",
        ], items: items)
    }

    private func screens() -> Tour.Step {
        var opens: [String: Set<String>] = [:], parts: [String: Set<String>] = [:]
        for edge in edges where !isTest(edge.from) {
            if edge.kind == .navigates {
                opens[edge.from, default: []].insert(edge.to)
            } else if let from = owner(edge.from), nodes[edge.to]?.kind == .screen, from != edge.to {
                parts[from, default: []].insert(edge.to)
            }
        }
        let scenes = ["WindowGroup", "MenuBarExtra", "Window", "Settings"]
        let first = starts.filter(isApp).compactMap { app in
            edges.filter { $0.kind == .navigates && $0.from == app.id }.min { (scenes.firstIndex(of: $0.detail ?? "") ?? 9, $0.line ?? 0) < (scenes.firstIndex(of: $1.detail ?? "") ?? 9, $1.line ?? 0) }?.to
        }
        let items = first.map { id in
            let targets = (opens[id] ?? []).sorted(), inside = parts[id, default: []].subtracting(targets).sorted()
            var en: [String] = [], tr: [String] = []
            if !targets.isEmpty { en.append("Opens \(names(targets, 4))."); tr.append("Açtığı ekranlar: \(names(targets, 4)).") }
            if !inside.isEmpty { en.append("Built from \(names(inside, 4))."); tr.append("İçindeki parçalar: \(names(inside, 4)).") }
            return item(nodes[id]!, en.joined(separator: " "), tr.joined(separator: " "))
        }
        return Tour.Step(kind: .screens, title: items.count == 1 ? ["en": "The first screen", "tr": "İlk ekran"] : ["en": "The first screens", "tr": "İlk ekranlar"], text: [
            "en": "What people see first, what it is made of and where they can go from there.",
            "tr": "Kullanıcının ilk gördüğü yer, nelerden oluştuğu ve oradan nereye gidilebildiği.",
        ], items: items)
    }

    // MARK: Flows

    private typealias Candidate = (start: Tour.Start, kind: Trigger.Kind?, name: String?, owner: String, module: String, flow: Flow, score: Int)

    /// At most 5 flows that go through the most code, each from another screen: in each app what a person does, what arrives, then what runs by itself.
    private func flows() -> [Tour.Step] {
        let linked = Set(plain.path.flatMap { [$0.from, $0.to] }).intersection(plain.parts.map(\.id)), first = Set(plain.parts.filter { linked.contains($0.id) }.compactMap(\.app))
        let apps = (plain.apps.filter { first.contains($0.id) } + plain.apps.filter { !first.contains($0.id) }).prefix(2).map(\.id), order = plain.apps.map(\.id).filter(apps.contains)
        var starts: [(id: String, tap: Int?, kind: Trigger.Kind?, name: String?, node: Node)] = []
        for node in graph.nodes {
            guard let module = module(node.id)?.id, order.contains(module) else { continue }
            let drags = (node.triggers ?? []).filter { $0.kind == .gesture }.map(\.lines)
            for (index, tap) in (node.taps ?? []).enumerated() {
                // Only a button with a name, and not a drag that ends: that is a gesture.
                guard let name = plain.taps[node.id]?[index], !name.contains(/\ on line \d+$/),
                      tap.hint?.trigger != "onEnded" || !drags.contains(where: { $0.start <= tap.lines.start && tap.lines.start <= $0.end }) else { continue }
                starts.append((node.id, index, nil, name, node))
            }
            for trigger in node.triggers ?? [] where trigger.kind != .app && trigger.kind != .screen && !["django", "server"].contains(trigger.event) && (trigger.kind != .queue || trigger.event != "get") { starts.append((trigger.id, nil, trigger.kind, nil, node)) }
        }
        let lookup = Flow.Lookup(graph)
        let all = starts.compactMap { start -> Candidate? in
            guard let flow = Flow(from: start.id, tap: start.tap, in: graph, lookup) else { return nil }
            var files: Set<String> = [], waiting = [flow.start]
            while let step = waiting.popLast() { files.insert(step.path); waiting += step.steps }
            let screens = Set(flow.story.changes.flatMap(\.screens)).count
            guard files.count > 1 else { return nil }
            return (Tour.Start(id: start.id, tap: start.tap, files: files.count, screens: screens), start.kind, start.name, owner(start.node.id) ?? start.node.id, module(start.node.id)!.id, flow,
                    files.count + flow.story.changes.count + 2 * screens)
        }.enumerated().sorted { (-$0.element.score, $0.offset) < (-$1.element.score, $1.offset) }.map(\.element)
        var picked: [Candidate] = []
        let kinds: [[Trigger.Kind?]] = [[nil], [.message], [.timer, .gesture, .notification], [nil], [.system]]
        for kinds in graph.metadata.language == "python" || !starts.contains { $0.kind == nil } ? [[.script], [.queue], [.web], [.message, .timer], [.script], [.system, .gesture, .notification]] : kinds {
            for app in order where picked.count < 5 {
                if let next = all.first(where: { one in one.module == app && kinds.contains(one.kind) && !picked.contains { $0.owner == one.owner } }) { picked.append(next) }
            }
        }
        return picked.map(step)
    }

    private func step(_ one: Candidate) -> Tour.Step {
        let place = nodes[one.owner]?.name ?? "", story = one.flow.story
        let (en, tr): (String, String) = switch one.kind {
        case nil: ("Someone uses “\(one.name ?? "")”", "Biri “\(one.name ?? "")” düğmesini kullanır")
        case .message: ("A message comes to \(place)", "\(place) bir mesaj alır")
        case .timer: ("A timer runs in \(place)", "\(place) içinde bir zamanlayıcı çalışır")
        case .gesture: ("Someone drags or swipes on \(place)", "Biri \(place) üzerinde sürükler veya kaydırır")
        case .script: ("Someone runs \(place)", "Biri \(place) dosyasını çalıştırır")
        case .system: ("The system asks for \(place)", "Sistem \(place) bölümünü çalıştırır")
        case .web: ("Someone opens a web address of \(place)", "Biri \(place) içindeki bir web adresini açar")
        case .queue: ("\(place) takes something from a queue", "\(place) kuyruktan bir şey alır")
        default: ("A notice comes to \(place)", "\(place) bir bildirim alır")
        }
        let start = nodes[one.flow.start.id]!
        var items = [item(start, "Here it starts.", "Burada başlar.", line: one.flow.start.line)], seen: Set<String> = [start.id]
        func add(_ line: Story.Line, _ sometimes: Bool) {
            guard items.count < 6, let node = nodes[line.id], seen.insert(line.id).inserted else { return }
            items.append(item(node, (sometimes ? "Only in some cases." : "") + (line.confirmed ? "" : " Best guess by name."), (sometimes ? "Yalnızca bazı durumlarda." : "") + (line.confirmed ? "" : " İsimle eşleşti.")))
        }
        for block in story.blocks {
            if let line = block.step { add(line, false) }
            for option in block.options ?? [] { if let line = option.lines.first { add(line, true) } }
        }
        var shown: [String] = []
        for id in story.changes.flatMap(\.screens) where !shown.contains(id) { shown.append(id) }
        let files = one.start.files
        return Tour.Step(kind: .flow, title: ["en": en, "tr": tr], text: [
            "en": "Chosen because it goes through \(Self.plural(files, "file"))" + (shown.isEmpty ? "." : " and can update \(Self.plural(shown.count, "screen")): \(names(shown, 4))."),
            "tr": "\(files) dosyadan geçtiği" + (shown.isEmpty ? " için seçildi." : " ve \(shown.count) ekranı değiştirebildiği için seçildi: \(names(shown, 4))."),
        ], items: items, flow: one.start)
    }

    // MARK: Important places

    private func places() -> [Tour.Step] {
        var users: [String: Set<String>] = [:], uses: [String: Set<String>] = [:], tests: Set<String> = []
        let files = graph.nodes.filter { $0.kind == .file && $0.name != "Package.swift" && !isTest($0.id) }
        let known = Set(files.map(\.id))
        for edge in edges {
            guard let from = ancestor(edge.from, .file)?.id, let to = ancestor(edge.to, .file)?.id, from != to else { continue }
            if isTest(from) { tests.insert(to) } else if known.contains(from), known.contains(to) {
                users[to, default: []].insert(from)
                uses[from, default: []].insert(to)
            }
        }
        var outside: [String: Set<Effect.Kind>] = [:]
        for node in graph.nodes { for effect in node.effects ?? [] where effect.kind != .state { outside[ancestor(node.id, .file)?.id ?? "", default: []].insert(effect.kind) } }
        func count(_ file: Node) -> Int { users[file.id]?.count ?? 0 }
        func most(_ files: [Node], _ score: (Node) -> Int) -> [Node] { files.map { ($0, score($0)) }.filter { $0.1 > 0 }.sorted { (-$0.1, $0.0.id) < (-$1.1, $1.0.id) }.prefix(4).map(\.0) }
        func usedBy(_ file: Node) -> String { count(file) == 1 ? "1 file uses it" : "\(count(file)) files use it" }

        let used = most(files, count), top = Set(used.map(\.id))
        let linked = most(files.filter { !top.contains($0.id) }) { count($0) + (uses[$0.id]?.count ?? 0) }
        let risky = most(files.filter { count($0) > 1 && !tests.contains($0.id) }) { count($0) * (outside[$0.id]?.count ?? 0) }
        return [
            Tour.Step(kind: .used, title: ["en": "Most used", "tr": "En çok kullanılanlar"], text: [
                "en": "Many files need these. A change here reaches far.", "tr": "Birçok dosyanın bunlara ihtiyacı var. Buradaki bir değişiklik çok yere dokunur.",
            ], items: used.map { item($0, usedBy($0) + ".", "\(count($0)) dosya kullanıyor.") }),
            Tour.Step(kind: .linked, title: ["en": "Most connected", "tr": "En çok bağlantısı olanlar"], text: [
                "en": "The crossroads. Much of the app passes through here.", "tr": "Kavşaklar. Uygulamanın büyük kısmı buradan geçer.",
            ], items: linked.map { item($0, usedBy($0) + ", it uses \(uses[$0.id]?.count ?? 0).", "\(count($0)) dosya kullanıyor, kendisi \(uses[$0.id]?.count ?? 0) dosya kullanıyor.") }),
            Tour.Step(kind: .risky, title: ["en": "Be careful here", "tr": "Burada dikkatli ol"], text: [
                "en": "Others need it, it works outside the code, and no test uses it.", "tr": "Başka dosyalar kullanıyor, kodun dışında iş yapıyor ve hiçbir test kullanmıyor.",
            ], items: risky.map { file in
                let can = Effect.Kind.allCases.filter { outside[file.id]!.contains($0) }.compactMap { Self.can[$0] }
                return item(file, "Can \(Self.joined(can.map(\.en), "en_GB")). \(usedBy(file)).", "Yaptıkları: \(Self.joined(can.map(\.tr), "tr")). \(count(file)) dosya kullanıyor.")
            }),
        ]
    }

    private static func joined(_ words: [String], _ language: String) -> String { words.formatted(.list(type: .and).locale(Locale(identifier: language))) }
    private static let can: [Effect.Kind: (en: String, tr: String)] = [
        .network: ("use the network", "ağı kullanmak"), .fileWrite: ("write files", "dosyaya yazmak"), .fileRead: ("read files", "dosya okumak"), .settings: ("save settings", "ayar kaydetmek"),
        .keychain: ("use the Keychain", "anahtar zincirini kullanmak"), .process: ("run programs", "program çalıştırmak"), .system: ("control the system or other apps", "sistemi veya başka uygulamaları kontrol etmek"),
    ]
}
