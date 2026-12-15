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
        public enum Kind: String, Codable, Sendable { case start, modules, screens, types, flow }
        public var kind: Kind
        public var title: Text
        public var text: Text
        public var items: [Item]
    }

    /// Steps the project has nothing for are left out.
    public var steps: [Step]

    public init(_ graph: Graph) { steps = Guide(graph).steps() }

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

    init(_ graph: Graph) {
        self.graph = graph
        nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        edges = graph.edges.filter { $0.kind != .contains }
        extended = Dictionary(edges.filter { $0.detail == "extension" }.map { ($0.from, $0.to) }, uniquingKeysWith: { first, _ in first })
    }

    func steps() -> [Tour.Step] {
        [start(), modules(), screens(), types(), flow()].filter { !$0.items.isEmpty }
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

    /// Most first, then by id.
    private func ranked(_ counts: [String: Int]) -> [(id: String, count: Int)] {
        counts.map { ($0.key, $0.value) }.sorted { ($1.1, $0.0) < ($0.1, $1.0) }
    }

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

    private func modules() -> Tour.Step {
        var clients: [String: Set<String>] = [:], uses: [String: Set<String>] = [:]
        for edge in edges {
            guard let from = module(edge.from)?.id, let to = module(edge.to)?.id, from != to else { continue }
            clients[to, default: []].insert(from)
            uses[from, default: []].insert(to)
        }
        let files = Dictionary(grouping: graph.nodes.filter { $0.kind == .file }, by: { $0.parent ?? "" })
        let screens = Dictionary(grouping: graph.nodes.filter { $0.kind == .screen }, by: { module($0.id)?.id ?? "" })
        let started = Set(starts.compactMap { module($0.id)?.id })
        let users = typeUsers()
        let items = graph.nodes.filter { $0.kind == .module }.compactMap { node -> (order: Int, item: Tour.Item)? in
            let own = files[node.id] ?? []
            // A package's manifest says how to build, not what the code does.
            guard own.contains(where: { $0.name != "Package.swift" }) else { return nil }
            let needs = (uses[node.id] ?? []).sorted(), clients = (clients[node.id] ?? []).filter { !isTest($0) }.sorted()
            var en: String, tr: String, order: Int
            if isTest(node.id) {
                (en, tr, order) = ("Tests" + (needs.isEmpty ? "" : " for \(names(needs, 3))"), "Testler" + (needs.isEmpty ? "" : " (\(names(needs, 3)))"), 3)
            } else if started.contains(node.id) {
                let isApp = screens[node.id] != nil
                (en, tr, order) = ((isApp ? "An app" : "A program") + (needs.isEmpty ? "" : ", uses \(names(needs, 3))"), (isApp ? "Bir uygulama" : "Bir program") + (needs.isEmpty ? "" : ", kullandığı: \(names(needs, 3))"), 0)
            } else if !clients.isEmpty {
                (en, tr, order) = ("Shared code for \(names(clients, 3))", "Ortak kod, kullananlar: \(names(clients, 3))", 1)
            } else {
                (en, tr, order) = ("No other module uses it", "Onu kullanan başka modül yok", 2)
            }
            let views = screens[node.id]?.count ?? 0
            en += ". \(Self.plural(own.count, "file"))" + (views > 0 ? ", \(Self.plural(views, "view"))" : "") + "."
            tr += ". \(own.count) dosya" + (views > 0 ? ", \(views) görünüm" : "") + "."
            if order < 3 {
                let central = ranked(users.filter { module($0.key)?.id == node.id }.mapValues(\.count)).prefix(3).map(\.id)
                if !central.isEmpty {
                    en += " Most used: \(names(central, 3))."
                    tr += " En çok kullanılanlar: \(names(central, 3))."
                }
            }
            return (order, item(node, en, tr))
        }
        return Tour.Step(kind: .modules, title: ["en": "The modules", "tr": "Modüller"], text: [
            "en": "The large parts of the project and what each is for, read from what they contain and who uses them.",
            "tr": "Projenin büyük parçaları ve görevleri. Görevleri, içlerindeki koddan ve onları kimin kullandığından çıkarılır.",
        ], items: items.sorted { ($0.order, $0.item.id) < ($1.order, $1.item.id) }.map(\.item))
    }

    private func screens() -> Tour.Step {
        // Screens that open others or are opened come first, then the ones that hold the most views.
        var opens: [String: Set<String>] = [:], opened: Set<String> = [], parts: [String: Set<String>] = [:]
        for edge in edges where !isTest(edge.from) {
            if edge.kind == .navigates {
                opens[edge.from, default: []].insert(edge.to)
                opened.insert(edge.to)
            } else if let from = owner(edge.from), nodes[edge.to]?.kind == .screen, from != edge.to {
                parts[from, default: []].insert(edge.to)
            }
        }
        let scores = graph.nodes.filter { $0.kind == .screen && !isTest($0.id) }.map { screen in
            let moves = (opens[screen.id]?.count ?? 0) + (opened.contains(screen.id) ? 1 : 0)
            return (screen.id, (moves > 0 ? 1000 : 0) + moves * 2 + (parts[screen.id]?.count ?? 0))
        }
        let items = ranked(Dictionary(uniqueKeysWithValues: scores)).prefix(8).map { id, _ in
            let targets = (opens[id] ?? []).sorted(), inside = parts[id, default: []].subtracting(targets).sorted()
            var en: [String] = [], tr: [String] = []
            if !targets.isEmpty { en.append("Opens \(names(targets, 4))."); tr.append("Açtığı ekranlar: \(names(targets, 4)).") }
            if !inside.isEmpty { en.append("Built from \(names(inside, 4))."); tr.append("İçindeki parçalar: \(names(inside, 4)).") }
            return item(nodes[id]!, en.joined(separator: " "), tr.joined(separator: " "))
        }
        return Tour.Step(kind: .screens, title: ["en": "The main screens", "tr": "Ana ekranlar"], text: [
            "en": "What people see: first the screens that open each other, then the ones built from the most parts. The Screens tab draws how they connect.",
            "tr": "Kullanıcının gördüğü yerler: önce birbirini açan ekranlar, sonra en çok parçadan oluşanlar. Screens sekmesi aralarındaki bağlantıları çizer.",
        ], items: items)
    }

    /// The files that use each type, or a member of it, from outside its own file. Tests do not count.
    private func typeUsers() -> [String: Set<String>] {
        var users: [String: Set<String>] = [:]
        for edge in edges where edge.detail != "extension" && !isTest(edge.from) {
            // An extension without an owner extends a type from outside the project.
            guard let type = owner(edge.to), nodes[type]?.declaration != "extension", let file = ancestor(edge.from, .file), file.path != nodes[type]?.path else { continue }
            users[type, default: []].insert(file.id)
        }
        return users
    }

    private func types() -> Tour.Step {
        let counts = typeUsers().filter { nodes[$0.key]?.kind == .type && !isTest($0.key) }.mapValues(\.count)
        let items = ranked(counts).prefix(8).map { id, count in
            item(nodes[id]!, "Used in \(Self.plural(count, "other file")).", "\(count) başka dosyada kullanılıyor.")
        }
        return Tour.Step(kind: .types, title: ["en": "The most used types", "tr": "En çok kullanılan tipler"], text: [
            "en": "The project's own vocabulary. Know these and most files become readable; a change here reaches far.",
            "tr": "Projenin kendi sözlüğü. Bunları bilirsen çoğu dosya okunur hale gelir. Buradaki bir değişiklik çok yere dokunur.",
        ], items: items)
    }

    // MARK: Flow

    private typealias Chain = (tap: Tap, from: Node, calls: [Edge])

    private func flow() -> Tour.Step {
        var items: [Tour.Item] = []
        if let chain = longestFlow() {
            let title = chain.tap.title
            items.append(item(chain.from, title.map { "Someone taps “\($0)”." } ?? "Someone taps here.",
                              title.map { "Biri “\($0)” düğmesine dokunur." } ?? "Biri buraya dokunur.", line: chain.tap.lines.start))
            var last = module(chain.from.id)?.id
            for edge in chain.calls {
                let node = nodes[edge.to]!, next = module(node.id)
                let moved = next?.id != last
                let guess = edge.source != .index
                items.append(item(node, (moved ? "Now in \(next?.name ?? "")." : "") + (guess ? " Best guess by name." : ""),
                                  (moved ? "Artık \(next?.name ?? "") modülünde." : "") + (guess ? " İsimle eşleşti." : "")))
                last = next?.id
            }
        }
        return Tour.Step(kind: .flow, title: ["en": "One tap, step by step", "tr": "Bir dokunuşun yolu"], text: [
            "en": "One example of how the parts work together: each function calls the next. Chosen because it passes through the most modules and files; the functions also do other things on the way.",
            "tr": "Parçaların birlikte nasıl çalıştığına bir örnek: her fonksiyon bir sonrakini çağırır. En çok modül ve dosyadan geçtiği için seçildi. Fonksiyonlar bu arada başka işler de yapar.",
        ], items: items)
    }

    /// The chain of calls from a tap through the most modules and files, as short as that allows.
    private func longestFlow() -> Chain? {
        let calls = Dictionary(grouping: edges.filter { edge in
            [.calls, .references].contains(edge.kind) && nodes[edge.to]?.kind == .function && nodes[edge.to]?.declaration != "init"
                && edge.detail == nil && edge.from != edge.to
        }, by: \.from)
        var best: (score: [Int], chain: Chain)?
        for node in graph.nodes where node.taps != nil && !isTest(node.id) {
            for tap in node.taps! {
                var budget = 3000
                func visit(_ chain: [Edge], _ seen: Set<String>) {
                    budget -= 1
                    let files = Set([node.path] + chain.compactMap { nodes[$0.to]?.path }).count
                    let modules = Set(([node.id] + chain.map(\.to)).compactMap { module($0)?.id }).count
                    // A certain chain is better, but not one that shows nothing.
                    let score = [files > 2 && chain.allSatisfy { $0.source == .index } ? 1 : 0, modules, files, tap.title == nil ? 0 : 1, -chain.count]
                    if best == nil || best!.score.lexicographicallyPrecedes(score) { best = (score, (tap, node, chain)) }
                    guard chain.count < 7, budget > 0 else { return }
                    for edge in calls[chain.last!.to] ?? [] where edge.kind == .calls && !seen.contains(edge.to) {
                        visit(chain + [edge], seen.union([edge.to]))
                    }
                }
                for edge in calls[node.id] ?? [] where edge.lines.contains(where: { tap.lines.start <= $0 && $0 <= tap.lines.end }) {
                    visit([edge], [node.id, edge.to])
                }
            }
        }
        return best?.chain
    }
}
