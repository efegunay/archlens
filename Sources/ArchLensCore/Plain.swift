import Foundation

/// The project for someone who does not read code: its apps, the parts they are made of and plain words for names.
/// Made from the graph alone, so the same code always gives the same words.
public struct Plain: Codable, Sendable {
    public enum Layer: String, Codable, Sendable, CaseIterable { case see, does, talks, shared }
    public enum Device: String, Codable, Sendable { case mac, phone }

    public struct App: Codable, Sendable {
        /// The module's node.
        public var id: String
        public var name: String
        public var device: Device?
        /// It has screens of its own or starts as an app; otherwise it is a program without a window.
        public var isApp: Bool
    }

    /// Types with one purpose, in one app.
    public struct Part: Codable, Sendable, Equatable {
        public var id: String
        /// The app's module; nil for shared code.
        public var app: String?
        public var layer: Layer
        public var name: String
        public var purpose: String
        /// The types in it, the most connected first.
        public var types: [String]
    }

    public struct Link: Codable, Sendable, Equatable {
        public var from: String
        public var to: String
        public var count: Int
        /// Read from names only, or not a link in the code at all: both sides use the network.
        public var isGuess: Bool
    }

    public var summary: String
    public var apps: [App]
    public var parts: [Part]
    public var links: [Link]
    /// The main way through the parts, from what a person touches to what it does outside.
    public var path: [Link]
    /// By node: types, screens, files and functions (`Renew the token`).
    public var names: [String: String]
    /// One sentence for types and screens, and for functions what a step does (`renews the token`), or its own comment when that is plain.
    public var purposes: [String: String]
    /// Properties and enum cases, by their name in code.
    public var words: [String: String]
    /// The words on each control of a node, in the order of `taps`.
    public var taps: [String: [String]]

    public init(_ graph: Graph, readme: String? = nil) { self = Planner(graph).plain(readme) }

    private init(summary: String, apps: [App], parts: [Part], links: [Link], path: [Link], names: [String: String], purposes: [String: String],
                 words: [String: String], taps: [String: [String]]) {
        (self.summary, self.apps, self.parts, self.links, self.path) = (summary, apps, parts, links, path)
        (self.names, self.purposes, self.words, self.taps) = (names, purposes, words, taps)
    }

    fileprivate static func make(_ summary: String, _ apps: [App], _ parts: [Part], _ links: [Link], _ path: [Link], _ names: [String: String],
                                 _ purposes: [String: String], _ words: [String: String], _ taps: [String: [String]]) -> Plain {
        Plain(summary: summary, apps: apps, parts: parts, links: links, path: path, names: names, purposes: purposes, words: words, taps: taps)
    }
}

private struct Planner {
    let graph: Graph
    let nodes: [String: Node]
    /// From an extension to the type it extends.
    let extended: [String: String]
    /// The outermost type around each node.
    private(set) var tops: [String: String] = [:]
    private(set) var modules: [String: String] = [:]
    /// Uses between outermost types.
    private(set) var uses: [Pair: (count: Int, sure: Bool)] = [:]
    private(set) var degree: [String: Int] = [:]
    /// What each outermost type does outside the code, with everything in it.
    private(set) var effects: [String: [Effect]] = [:]
    /// The controls of each outermost type, with everything in it.
    private var taps: [String: [Tap]] = [:]
    /// The words of the types in a module that start with the same one, by module and that word.
    private var namesakes: [Pair: [[String]]] = [:]

    struct Pair: Hashable { var from: String, to: String }

    init(_ graph: Graph) {
        self.graph = graph
        nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        extended = Dictionary(graph.edges.filter { $0.detail == "extension" }.map { ($0.from, $0.to) }, uniquingKeysWith: { first, _ in first })
        for node in graph.nodes {
            var type: String?, file: String?, current: Node? = node
            while let up = current {
                if up.kind == .type || up.kind == .screen { type = up.id }
                if up.kind == .file { file = up.id }
                if up.kind == .module { modules[node.id] = up.id }
                current = up.parent.flatMap { nodes[$0] }
            }
            if let type { tops[node.id] = extended[type] ?? type }
            // Much of Python is written outside classes: there a file is a piece too.
            else if graph.metadata.language == "python", let file { tops[node.id] = file }
        }
        for edge in graph.edges where edge.kind != .contains && edge.kind != .network {
            guard let from = tops[edge.from], let to = tops[edge.to], from != to else { continue }
            let pair = Pair(from: from, to: to), old = uses[pair] ?? (0, false)
            uses[pair] = (old.count + 1 + (edge.otherLines?.count ?? 0), old.sure || edge.source == .index)
        }
        for (pair, use) in uses {
            degree[pair.from, default: 0] += use.count
            degree[pair.to, default: 0] += use.count
        }
        for node in graph.nodes {
            guard let top = tops[node.id] else { continue }
            effects[top, default: []] += node.effects ?? []
            taps[top, default: []] += node.taps ?? []
            guard top == node.id, node.kind == .type, node.declaration != "extension" else { continue }
            let words = Words.split(node.name)
            if let first = words.first { namesakes[Pair(from: modules[node.id] ?? "", to: first), default: []].append(words) }
        }
    }

    private func isTest(_ module: String) -> Bool { nodes[module]?.name.hasSuffix("Tests") == true }

    // MARK: Apps

    /// Modules with code, without tests and package manifests.
    private var codeModules: [String] {
        let withCode = Set(graph.nodes.filter { $0.kind == .file && $0.name != "Package.swift" }.compactMap(\.parent))
        return graph.nodes.filter { $0.kind == .module && withCode.contains($0.id) && !isTest($0.id) }.map(\.id)
    }

    private func apps(_ code: [String]) -> [Plain.App] {
        var used: Set<String> = [], started: Set<String> = [], appModules: Set<String> = []
        for pair in uses.keys { if let a = modules[pair.from], let b = modules[pair.to], a != b, !isTest(a) { used.insert(b) } }
        for node in graph.nodes {
            guard let module = modules[node.id] else { continue }
            if node.isEntry == true || node.kind == .file && node.name == "main.swift" { started.insert(module) }
            if node.inheritedTypes?.contains(where: ["App", "UIApplicationDelegate", "NSApplicationDelegate"].contains) == true { appModules.insert(module) }
        }
        started.formUnion(appModules)
        // Without a start, the modules that nothing else uses lead; a lone library leads itself.
        var chosen = code.filter(started.contains)
        if chosen.isEmpty { chosen = code.filter { !used.contains($0) } }
        if chosen.isEmpty { chosen = code }

        let scenes = Set(graph.edges.filter { $0.kind == .navigates }.map { "\(modules[$0.from] ?? "") \($0.detail ?? "")" })
        var found = chosen.map { id -> Plain.App in
            let imports = Set(graph.nodes.filter { $0.kind == .file && $0.parent == id }.flatMap { $0.imports ?? [] })
            let isMac = imports.contains("AppKit") || imports.contains("Cocoa") || ["MenuBarExtra", "Settings", "NSHostingView"].contains { scenes.contains("\(id) \($0)") }
            let isPhone = !isMac && !imports.isDisjoint(with: ["UIKit", "ARKit", "CoreHaptics", "WidgetKit"])
            let isApp = appModules.contains(id) || isMac && started.contains(id) && graph.nodes.contains { $0.kind == .screen && modules[$0.id] == id }
            let device: Plain.Device? = isMac ? .mac : isPhone ? .phone : nil
            let name = isApp && device == .phone ? "iPhone and iPad app" : isApp ? device == .mac ? "Mac app" : "The app" : Words.thing(nodes[id]!.name)
            return Plain.App(id: id, name: name, device: device, isApp: isApp)
        }
        for (name, same) in Dictionary(grouping: found.indices, by: { found[$0].name }) where same.count > 1 {
            for index in same { found[index].name = "\(Words.thing(nodes[found[index].id]!.name)) (\(name))" }
        }
        // What a person touches comes first: the phone, then the Mac, then programs without a window.
        func rank(_ app: Plain.App) -> Int { app.isApp ? app.device == .phone ? 0 : 1 : 2 }
        let size = Dictionary(grouping: graph.nodes, by: { modules[$0.id] ?? "" }).mapValues(\.count)
        return found.sorted { (rank($0), -(size[$0.id] ?? 0), $0.id) < (rank($1), -(size[$1.id] ?? 0), $1.id) }
    }

    // MARK: Layers

    private static let outside: Set<Effect.Kind> = [.network, .fileWrite, .fileRead, .keychain, .process, .system]

    private func layer(_ type: Node, screenFiles: Set<String>) -> Plain.Layer {
        if type.kind == .screen || type.inheritedTypes?.contains("App") == true { return .see }
        let kinds = Set((effects[type.id] ?? []).map(\.kind))
        // Something that keeps what the screens show runs the app, also when it opens a file itself.
        if kinds.contains(.state) { return .does }
        if !kinds.isDisjoint(with: Self.outside) { return .talks }
        // Styles and small values written next to the screens they are for.
        return ["struct", "enum", "extension"].contains(type.declaration ?? "") && screenFiles.contains(type.path) ? .see : .does
    }

    /// What the last word of a name says about the job.
    private static let roles: [(name: String, purpose: String, words: Set<String>)] = [
        ("Live status", "Keeps an eye on", ["monitor", "watcher", "observer", "tracker", "meter", "stats", "status", "usage", "activity"]),
        ("Connections", "Sends and receives data:", ["server", "client", "connection", "socket", "listener", "receiver", "sender", "downloader", "session", "interfaces",
                                                     "driver", "fetcher", "service", "api", "bridge", "channel", "link"]),
        ("Setup", "Gets things ready:", ["setup", "installer", "updater", "script", "launch", "launcher", "item", "helper", "permissions", "permission", "migration", "main"]),
        ("Saved data", "Keeps things for later:", ["store", "cache", "keychain", "identity", "storage", "password", "registry", "write", "database", "record", "settings", "icons"]),
        ("Actions", "Carries out:", ["runner", "mover", "action", "actions", "controller", "manager", "engine", "output", "player", "handler", "coordinator", "model"]),
    ]
    private static let pythonRoles: [(name: String, purpose: String, words: Set<String>)] = [
        ("Workers", "Does the work:", ["worker", "spider", "crawler", "scraper", "job", "task"]),
        ("Data in and out", "Moves data in or out:", ["loader", "importer", "exporter", "reader", "writer", "uploader", "downloader", "parser", "parsers"]),
    ]
    private var roles: [(name: String, purpose: String, words: Set<String>)] { (graph.metadata.language == "python" ? Self.pythonRoles : []) + Self.roles }

    /// `redis_loader.py` is called `redis_loader`.
    private static func title(_ node: Node) -> String { node.kind == .file ? String(node.name.prefix { $0 != "." }) : node.name }

    private static let editing: Set<String> = ["settings", "setup", "inspector", "editor", "preferences", "pairing", "onboarding", "assistant"]
    private static let pieces: Set<String> = ["card", "tile", "row", "cell", "bar", "button", "key", "label", "ring", "handle", "strip", "knob", "slider", "meter", "menu",
                                              "header", "title", "field", "style", "item", "thumbnail", "metrics", "frame", "icon", "toggle", "badge", "look", "theme"]

    private func role(_ type: Node, _ layer: Plain.Layer, opened: Set<String>) -> (name: String, purpose: String, word: String?) {
        let words = Words.split(Self.title(type)).map { $0.lowercased() }
        if layer == .see {
            if words.contains(where: Self.editing.contains) { return ("Settings and editing", "Where you set things up:", nil) }
            let last = words.last(where: { !["view", "screen", "sheet"].contains($0) }) ?? ""
            if type.kind != .screen || !opened.contains(type.id) && Self.pieces.contains(last) { return ("Building blocks", "Small pieces the screens are made of:", nil) }
            return ("Screens", "What you look at and tap:", nil)
        }
        for word in words.reversed() { if let role = roles.first(where: { $0.words.contains(word) }) { return (role.name, role.purpose, word) } }
        return layer == .talks ? ("Files and system", "Works with files or other apps:", nil) : ("Rules and helpers", "Small helpers and details:", nil)
    }

    /// Django writes these by itself.
    private func isMade(_ node: Node) -> Bool { graph.metadata.language == "python" && "/\(node.path)".contains("/migrations/") }

    // MARK: Everything

    func plain(_ readme: String?) -> Plain {
        let code = codeModules, apps = apps(code), appIDs = Set(apps.map(\.id))
        let scripts = Set(graph.nodes.filter { $0.kind == .function && $0.parent?.hasPrefix("file:") == true || $0.kind == .file && $0.isEntry == true }.map { $0.kind == .file ? $0.id : $0.parent! })
        let types = graph.nodes.filter { tops[$0.id] == $0.id && ($0.kind == .type || $0.kind == .screen || $0.kind == .file && scripts.contains($0.id)) && modules[$0.id].map(code.contains) == true
            && $0.declaration != "extension" && !isMade($0) }
        let screenFiles = Set(types.filter { $0.kind == .screen }.map(\.path))
        let opened = Set(graph.edges.filter { $0.kind == .navigates }.map(\.to))
        let layers = Dictionary(uniqueKeysWithValues: types.map { ($0.id, appIDs.contains(modules[$0.id]!) ? layer($0, screenFiles: screenFiles) : .shared) })
        func busier(_ a: String, _ b: String) -> Bool { (-(degree[a] ?? 0), a) < (-(degree[b] ?? 0), b) }

        var names: [String: String] = [:], purposes: [String: String] = [:], words: [String: String] = [:], taps: [String: [String]] = [:]
        for node in graph.nodes where modules[node.id].map(isTest) != true {
            for member in node.members ?? [] { words[member.name] = Words.thing(member.name) }
            if let own = node.taps { taps[node.id] = own.map { $0.title?.replacing(" / ", with: " or ") ?? Words.tap($0, in: node) } }
            switch node.kind {
            case .module: names[node.id] = apps.first { $0.id == node.id }?.name ?? Words.thing(node.name)
            case .file:
                names[node.id] = Words.thing(String(node.name.split(separator: ".").first ?? ""), isScreen: screenFiles.contains(node.path))
                if scripts.contains(node.id) { purposes[node.id] = Words.plain(node.doc) ?? purpose(node) }
            case .function:
                if node.declaration == "init", let owner = node.parent.flatMap({ nodes[$0] }) {
                    (names[node.id], purposes[node.id]) = ("Set up: \(Words.thing(owner.name))", "Sets up: \(Words.thing(owner.name)).")
                    continue
                }
                names[node.id] = Words.capitalized(Words.action(node.name, thirdPerson: false))
                // Comments describe what a function does as "Renews ...".
                let doc = Words.plain(node.doc).flatMap { $0.contains(/^[A-Z][a-z]+s\s/) ? $0 : nil }
                let action = Words.action(node.name, thirdPerson: true), owner = tops[node.id].flatMap { nodes[$0] }
                // "Starts" alone does not say what.
                purposes[node.id] = doc ?? (action.contains(" ") || owner == nil ? Words.capitalized(action) : "\(Words.thing(owner!.name, isScreen: owner!.kind == .screen)): \(action)") + "."
            case .type, .screen:
                names[node.id] = Words.thing(node.name, isScreen: node.kind == .screen)
                purposes[node.id] = Words.plain(node.doc) ?? purpose(node)
            }
        }

        // The parts on the main path stand alone; the rest are grouped by what their names say.
        let route = route(apps, layers: layers, busier: busier)
        let alone = Set(route.flatMap(\.types))
        var groups: [String: (part: Plain.Part, words: Set<String>)] = [:], partOf: [String: String] = [:]
        for type in types.sorted(by: { busier($0.id, $1.id) }) {
            let layer = layers[type.id]!, module = modules[type.id]!
            let role = layer == .shared ? topic(type) : role(type, layer, opened: opened)
            let isAlone = alone.contains(type.id) && layer != .see
            let id = isAlone ? "part:\(type.id)" : "part:\(layer == .shared ? "shared" : module)/\(layer.rawValue)/\(role.name)"
            partOf[type.id] = id
            if groups[id] == nil {
                groups[id] = (Plain.Part(id: id, app: layer == .shared ? nil : module, layer: layer, name: isAlone ? names[type.id]! : role.name,
                                         purpose: isAlone ? purposes[type.id]! : role.purpose, types: []), [])
            }
            groups[id]!.part.types.append(type.id)
        }
        let parts = groups.values.map { group -> Plain.Part in
            var part = group.part
            guard !part.id.hasPrefix("part:type:"), part.types.count == 1 || part.purpose.hasSuffix(":") || part.layer != .shared else { return part }
            if part.types.count == 1 {
                (part.name, part.purpose) = (names[part.types[0]]!, purposes[part.types[0]]!)
            } else {
                // "Keeps an eye on weather, calendar and 4 more."
                let drop = roles.first { $0.name == part.name }?.words ?? []
                var topics: [String] = []
                for type in part.types {
                    var own = Words.split(Self.title(nodes[type]!))
                    while own.count > 1, drop.contains(own.last!.lowercased()) || ["view", "screen", "sheet"].contains(own.last!) { own.removeLast() }
                    let text = own.joined(separator: " ")
                    if !topics.contains(text), text != "content" { topics.append(text) }
                }
                let more = topics.count - 3
                part.purpose += " " + (more > 1 ? topics.prefix(3).joined(separator: ", ") + " and \(more) more" : Self.listed(topics)) + "."
            }
            return part
        }.sorted { a, b in
            func weight(_ part: Plain.Part) -> Int { part.types.reduce(0) { $0 + (degree[$1] ?? 0) } }
            let onRoute = (alone.isDisjoint(with: a.types) ? 1 : 0, alone.isDisjoint(with: b.types) ? 1 : 0)
            return (onRoute.0, -weight(a), a.id) < (onRoute.1, -weight(b), b.id)
        }

        var links: [Pair: (count: Int, sure: Bool)] = [:]
        for (pair, use) in uses {
            guard let from = partOf[pair.from], let to = partOf[pair.to], from != to else { continue }
            let old = links[Pair(from: from, to: to)] ?? (0, false)
            links[Pair(from: from, to: to)] = (old.count + use.count, old.sure || use.sure)
        }
        func link(_ from: String, _ to: String) -> Plain.Link {
            let known = links[Pair(from: from, to: to)] ?? links[Pair(from: to, to: from)]
            return Plain.Link(from: from, to: to, count: known?.count ?? 0, isGuess: known?.sure != true)
        }
        let stops = route.flatMap(\.types).map { partOf[$0]! }
        return Plain.make(readme.flatMap(Words.summary) ?? summary(apps), apps, parts,
                          links.keys.sorted { ($0.from, $0.to) < ($1.from, $1.to) }.map { link($0.from, $0.to) },
                          zip(stops, stops.dropFirst()).filter { $0 != $1 }.map(link), names, purposes, words, taps)
    }

    private func summary(_ apps: [Plain.App]) -> String {
        let name = URL(filePath: graph.metadata.root).lastPathComponent
        guard !apps.isEmpty else { return "\(name) has no \(graph.metadata.language.capitalized) code yet." }
        let kinds = apps.prefix(3).map { $0.isApp && !$0.name.contains("(") && $0.name != "The app" ? ($0.device == .phone ? "an " : "a ") + $0.name : $0.name }
        return "\(name) is made of \(Self.listed(kinds))\(apps.count > 3 ? " and \(apps.count - 3) more" : "")."
    }

    private static func listed(_ words: [String]) -> String {
        words.count < 2 ? words.joined() : words.dropLast().joined(separator: ", ") + " and " + words.last!
    }

    private static let vague: Set<String> = ["raw", "local", "input", "key", "push", "summary", "other", "my", "base", "default", "data", "core", "lossy", "auto", "dynamic"]

    /// Shared code by its subject: the words that at least three names start with.
    private func topic(_ type: Node) -> (name: String, purpose: String, word: String?) {
        let words = Words.split(Self.title(type))
        guard let first = words.first, !Self.vague.contains(first) else { return ("Other rules", "Rules and details:", nil) }
        let same = namesakes[Pair(from: modules[type.id] ?? "", to: first)] ?? []
        guard same.count > 2 else { return ("Other rules", "Rules and details:", nil) }
        // "Final cut" and "now playing" are two words everywhere.
        let subject = words.count > 1 && same.allSatisfy { $0.count > 1 && $0[1] == words[1] } ? "\(first) \(words[1])" : first
        return (Words.capitalized(subject), "Rules and details about \(subject).", nil)
    }

    private func purpose(_ node: Node) -> String {
        let words = Words.split(Self.title(node)), last = words.last?.lowercased() ?? "", rest = words.dropLast().joined(separator: " ")
        if node.kind == .screen {
            var titles: [String] = []
            for tap in taps[node.id] ?? [] {
                if let title = tap.title, !title.contains("…"), !titles.contains(title) { titles.append(title) }
            }
            let subject = Words.thing(node.name, isScreen: true)
            return titles.isEmpty ? "Shows “\(subject)”." : "Has buttons such as \(Self.listed(titles.prefix(3).map { "“\($0)”" }))."
        }
        if node.inheritedTypes?.contains("App") == true { return "Starts the app." }
        let kinds = Set((effects[node.id] ?? []).map(\.kind)), name = words.joined(separator: " ")
        if kinds.contains(.state), node.declaration == "class" { return "Decides what the screens show." }
        if kinds.contains(.network) {
            if ["server", "listener", "receiver"].contains(last) { return "Waits for messages from the network and answers them." }
            if ["client", "connection", "session", "socket"].contains(last) { return "Sends and receives messages over the network." }
        }
        let watches = ["monitor", "watcher", "observer", "tracker"].contains(last)
        let does: [(Effect.Kind, String)] = [(.process, "runs programs"), (.system, "controls the device or other apps"), (.network, "uses the network"), (.keychain, "keeps secrets in the Keychain"),
                                             (.fileWrite, "saves files"), (.fileRead, "reads files")]
        let outside = does.filter { kinds.contains($0.0) }.map(\.1)
        if !outside.isEmpty, !watches { return Words.capitalized(Self.listed(outside)) + "." }
        if !rest.isEmpty {
            switch last {
            case "monitor", "watcher", "observer", "tracker": return "Keeps an eye on: \(rest)."
            case "store", "cache", "keychain", "storage", "registry": return "Keeps for later: \(rest)."
            case "client", "connection", "session": return "Talks to: \(rest)."
            case "server", "listener", "receiver": return "Waits for messages and answers them: \(rest)."
            case "controller", "manager", "coordinator", "model": return "Runs this part: \(rest)."
            case "runner": return "Carries out: \(rest)."
            case "setup", "installer", "updater", "launcher": return "Gets this ready: \(rest)."
            case "error", "failure": return "What can go wrong: \(rest)."
            default: break
            }
        }
        return switch node.declaration {
        case "enum" where node.members?.contains { $0.isCase == true } == true: "The choices for: \(name)."
        case "struct": "Holds the details of: \(name)."
        case "protocol": "What every \(name) must be able to do."
        default: "Helps with: \(name)."
        }
    }

    // MARK: The main path

    /// From the busiest screen through what runs it to what it talks to, and on to a Mac app that it can reach over the network.
    private func route(_ apps: [Plain.App], layers: [String: Plain.Layer], busier: (String, String) -> Bool) -> [(app: String, types: [String])] {
        func members(_ app: Plain.App, _ layer: Plain.Layer) -> [String] { layers.filter { $0.value == layer && modules[$0.key] == app.id }.map(\.key).sorted(by: busier) }
        func linked(_ a: String, _ b: String) -> Int { (uses[Pair(from: a, to: b)]?.count ?? 0) + (uses[Pair(from: b, to: a)]?.count ?? 0) }
        func closest(_ list: [String], _ type: String) -> String? { list.filter { linked($0, type) > 0 }.max { (linked($0, type), $1) < (linked($1, type), $0) } }
        func has(_ type: String, _ kinds: Set<Effect.Kind>) -> Bool { (effects[type] ?? []).contains { kinds.contains($0.kind) } }

        // The first app with a whole way through it, else what the first one has.
        let ways = apps.prefix(4).map { route(from: $0, apps, members, linked, closest, has, layers: layers) }
        return ways.first { $0.flatMap(\.types).count > 2 } ?? ways.first ?? []
    }

    private func route(from first: Plain.App, _ apps: [Plain.App], _ members: (Plain.App, Plain.Layer) -> [String], _ linked: (String, String) -> Int,
                       _ closest: ([String], String) -> String?, _ has: (String, Set<Effect.Kind>) -> Bool, layers: [String: Plain.Layer]) -> [(app: String, types: [String])] {
        let controllers = members(first, .does).filter { has($0, [.state]) } + members(first, .does).filter { !has($0, [.state]) }
        guard let hub = controllers.first(where: { hub in members(first, .see).contains { linked($0, hub) > 0 } }) ?? controllers.first else { return [] }
        let mac = first.device == .phone ? apps.first { $0.isApp && $0.device == .mac } : nil
        let shown = members(first, .see).filter { nodes[$0]?.kind == .screen && linked($0, hub) > 0 }
        let seen = shown.filter { role(nodes[$0]!, .see, opened: []).name == "Screens" }
        let talks = members(first, .talks), network = mac == nil ? [] : talks.filter { has($0, [.network]) }
        let way = closest(network, hub) ?? closest(talks, hub)
        var found = [(first.id, [closest(seen.isEmpty ? shown : seen, hub), hub, way].compactMap { $0 })]
        if let mac, let way, has(way, [.network]), let server = members(mac, .talks).first(where: { has($0, [.network]) }) {
            let acts = members(mac, .talks).filter { $0 != server && has($0, [.process, .system]) && !has($0, [.network]) }
            // Something named for acting says more than something that also watches.
            let runners = acts.filter { role(nodes[$0]!, .talks, opened: []).name == "Actions" }
            found.append((mac.id, [server, closest(runners, server) ?? closest(acts, server)].compactMap { $0 }))
        }
        return found
    }
}
