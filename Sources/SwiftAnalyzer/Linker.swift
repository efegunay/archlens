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
    /// Where each edge is, by its ends and kind.
    private var seenEdges: [String: Int] = [:]
    /// Names of the observed properties of each type.
    private var observed: [String: Set<String>] = [:]
    /// The types of each type's properties, with the place their names are looked up from.
    private var properties: [String: [String: (chain: [String], scope: [String], file: Int)]] = [:]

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

    /// `UITableViewController`, `NSView`, `UICollectionViewCell`: their subclasses are drawn by UIKit or AppKit.
    private static func isPlatformView(_ name: String) -> Bool {
        name.wholeMatch(of: /(?:UI|NS)(?:[A-Z]\w*)?(?:View|ViewController|WindowController|TabBarController|NavigationController|Cell|Button|Control|Window|Panel|TextField|Label)/) != nil
    }

    /// Screens that stand alone, such as `UITableViewController`: whoever makes one opens it.
    private var controllers: Set<String> = []
    /// What answers the actions of a TCA feature, by its type.
    private var answers: [String: [(action: [String], function: String)]] = [:]
    /// What Objective-C calls the methods of each type, Swift ones too.
    private var selectors: [String: [String: [Candidate]]] = [:]
    private var parents: [String: String] = [:]
    private let segues: [ProjectTexts.Segue]
    private let hasObjC: Bool
    private let folders: [ArraySlice<Substring>]

    init(files: [(facts: FileFacts, module: String)], segues: Set<ProjectTexts.Segue> = []) {
        self.files = files
        hasObjC = files.contains { ObjCReader.isSource($0.facts.path) }
        folders = files.map { $0.facts.path.split(separator: "/").dropLast() }
        self.segues = segues.sorted { ($0.from, $0.to, $0.kind) < ($1.from, $1.to, $1.kind) }
    }

    mutating func link() {
        addModules()
        addDeclarations()
        indexFunctions()
        if hasObjC { findParents() }
        markScreens()
        for node in nodes {
            if let parent = node.parent { edges.append(Edge(from: parent, to: node.id, kind: .contains, confidence: 1)) }
        }
        addEffects()
        addStarts()
        linkSegues()
        for file in files.indices {
            linkInheritance(file)
            for use in files[file].facts.uses { link(use, in: file) }
        }
    }

    func graph(root: URL, analyzer: String) -> Graph {
        var graph = Graph(metadata: Metadata(root: root.path, language: "swift", analyzer: analyzer,
                                             filesWithSyntaxErrors: files.filter(\.facts.hasErrors).map(\.facts.path)),
                          nodes: nodes, edges: edges)
        graph.callbacks = callbacks(edges)
        return graph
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

    /// Web addresses, commands and code outside functions: what can be started in a project without screens.
    private mutating func addStarts() {
        let places = Dictionary(uniqueKeysWithValues: nodes.indices.map { (nodes[$0].id, $0) })
        func add(_ trigger: Trigger, to id: String, _ nodes: inout [Node]) {
            guard let index = places[id] else { return }
            var trigger = trigger
            trigger.id = "trigger:\(nodes[index].triggers?.count ?? 0):\(id)"
            nodes[index].triggers = (nodes[index].triggers ?? []) + [trigger]
        }

        var mounts: [String: Set<String>] = [:]
        for (file, entry) in files.enumerated() {
            for mount in entry.facts.mounts { if let type = resolveType(mount.type, [], file)?.candidate.id { mounts[type, default: []].insert(mount.prefix) } }
        }
        for (file, entry) in files.enumerated() {
            for (route, owner) in entry.facts.routes {
                let scope = owner.map { entry.facts.declarations[$0].innerScope } ?? []
                // Two different places for one type: neither is sure.
                let prefix = enclosingType(owner, file).flatMap { mounts[$0] }.flatMap { $0.count == 1 ? $0.first : nil } ?? "", address = (prefix + route.address).replacing(/\/{2,}/, with: "/")
                var trigger = Trigger(kind: .web, event: "path", detail: (route.method.isEmpty ? "" : route.method + " ") + (address.isEmpty ? "/" : address), lines: route.lines)
                if let handler = route.handler.flatMap({ resolveFunction($0, [], scope, file) })?.candidate.id, let lines = places[handler].flatMap({ nodes[$0].lineRange }) {
                    trigger.lines = lines
                    add(trigger, to: handler, &nodes)
                } else { add(trigger, to: owner.map { ids[file][$0] } ?? "file:\(entry.facts.path)", &nodes) }
            }
        }

        // A command is written with the names of the ones around it: `swiftlint rules`.
        var commands: [String: (facts: CommandFacts, name: String, module: String, isEntry: Bool)] = [:], parents: [String: String] = [:], order: [String] = []
        var registered: [String: String] = [:]
        for (file, entry) in files.enumerated() {
            for (type, name) in entry.facts.commandNames { if let id = resolveType(type, [], file)?.candidate.id { registered[id] = name } }
            for (command, owner) in entry.facts.commands {
                let id = ids[file][owner], declaration = entry.facts.declarations[owner]
                commands[id] = (command, declaration.name, entry.module, declaration.isEntry)
                order.append(id)
                for child in command.subcommands { if let child = resolveType(child, declaration.innerScope, file)?.candidate.id { parents[child] = id } }
            }
        }
        // Vapor's own commands run in the program that starts the server.
        let server = files.first { entry in entry.facts.declarations.contains(where: \.isEntry) || entry.facts.loose != nil }?.module
        for id in order {
            let command = commands[id]!
            guard let run = functions[id]?["run"]?.first(where: { command.facts.isVapor ? $0.labels.first == "using" : $0.labels.isEmpty })?.id, let place = places[run], let lines = nodes[place].lineRange else { continue }
            var words: [String] = []
            if command.facts.isVapor {
                guard let name = registered[id] else { continue }
                words = [server ?? command.module, name]
            } else {
                var current: String? = id, seen: Set<String> = []
                while let each = current, seen.insert(each).inserted, let known = commands[each] {
                    words.insert(known.facts.name ?? (parents[each] == nil ? known.module : ServerFinder.dashed(known.name)), at: 0)
                    current = parents[each]
                }
            }
            if nodes[place].doc == nil { nodes[place].doc = command.facts.help }
            add(Trigger(kind: .script, event: "command", detail: (words + command.facts.options).joined(separator: " "), lines: lines), to: run, &nodes)
        }

        for entry in files {
            guard let loose = entry.facts.loose else { continue }
            let hasWindow = !entry.facts.imports.isDisjoint(with: ["AppKit", "Cocoa", "UIKit", "SwiftUI"]), isMain = entry.facts.path.hasSuffix("main.swift")
            add(hasWindow ? Trigger(kind: .app, event: "launch", lines: loose) : Trigger(kind: .script, event: "main", detail: isMain ? entry.module : "swift \(entry.facts.path)", lines: loose), to: "file:\(entry.facts.path)", &nodes)
        }
    }

    /// The compiler's index knows nothing of a storyboard.
    private mutating func linkSegues() {
        for segue in segues {
            guard let from = types[segue.from]?.first, let to = types[segue.to]?.first else { continue }
            add(from.id, to.id, .navigates, 0.8, nodes.first { $0.id == from.id }?.lineRange?.start ?? 1, from.file, segue.kind == "embed" ? "inside" : segue.kind == "presentation" ? "present" : segue.kind)
        }
    }

    /// Buttons made by the project's own views and helpers, such as `MenuItem("Quit") { quit() }`.
    /// shortcut: by name, so a helper with the same name in the module counts too; use the resolved call if that shows.
    private func passedTaps() -> (Declaration, String) -> [Control] {
        var buttons: [String: [(label: String, title: String?)]] = [:]
        for entry in files {
            for declaration in entry.facts.declarations where !declaration.buttonClosures.isEmpty {
                let isType = declaration.kind != .function
                buttons[isType ? declaration.name.components(separatedBy: ".").last! : "\(entry.module)/\(declaration.baseName)",
                        default: []] += declaration.buttonClosures
            }
        }
        return { declaration, module in
            let passed = declaration.handlers.flatMap { handler -> [Control] in
                let own = buttons[handler.callee] ?? buttons["\(module)/\(handler.callee)"] ?? []
                // The trailing closure is the one that is not written with its label.
                let unnamed = own.first { handler.arguments[$0.label] == nil }?.label
                return own.compactMap { button in
                    guard let lines = handler.arguments[button.label] ?? (button.label == unnamed ? handler.trailing : nil) else { return nil }
                    let title = own.count > 1 ? button.title ?? handler.title : handler.title ?? button.title
                    return Control(tap: Tap(title: title, lines: lines, hint: title == nil ? handler.hints[lines] : nil), look: handler.look)
                }
            }
            return (declaration.controls + passed).sorted { ($0.tap.lines.start, $0.tap.lines.end) < ($1.tap.lines.start, $1.tap.lines.end) }
        }
    }

    private mutating func addDeclarations() {
        let controls = passedTaps(), seen = LookResolver(files)
        for (file, entry) in files.enumerated() {
            let facts = entry.facts
            let fileID = "file:\(facts.path)"
            nodes.append(Node(id: fileID, kind: .file, name: (facts.path as NSString).lastPathComponent,
                              path: facts.path, lineRange: LineRange(start: 1, end: facts.lineCount),
                              parent: "module:\(entry.module)"))
            nodes[nodes.count - 1].imports = facts.imports.isEmpty ? nil : facts.imports.sorted()
            ids.append([])
            for (index, declaration) in facts.declarations.enumerated() {
                let taps = controls(declaration, entry.module).flatMap { seen.taps($0, declaration: index, file: file) }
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
                    taps: taps.isEmpty ? nil : taps, isEntry: declaration.isEntry ? true : nil, doc: declaration.doc))
                if !declaration.triggers.isEmpty {
                    nodes[nodes.count - 1].triggers = declaration.triggers.enumerated().map { number, trigger in
                        var trigger = trigger
                        trigger.id = "trigger:\(number):\(id)"
                        return trigger
                    }
                }
                if !declaration.branches.isEmpty { nodes[nodes.count - 1].branches = declaration.branches }
                if !declaration.members.isEmpty { nodes[nodes.count - 1].members = declaration.members }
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
                let made = Candidate(id: ids[file][index], keyword: declaration.keyword, module: entry.module, file: file,
                                     isPrivate: declaration.isPrivate, labels: declaration.labels)
                functions[owner, default: [:]][declaration.baseName, default: []].append(made)
                for other in declaration.otherNames where other.base != declaration.baseName || other.labels != declaration.labels {
                    var made = made
                    made.labels = other.labels
                    functions[owner]![other.base, default: []].append(made)
                }
                if hasObjC { selectors[owner, default: [:]][declaration.selector ?? Self.selector(declaration), default: []].append(made) }
                if !declaration.answers.isEmpty, let feature = enclosingType(index, file) { answers[feature, default: []] += declaration.answers.map { ($0, ids[file][index]) } }
            }
        }
    }

    /// `load(name:count:)` is `loadWithName:count:`.
    private static func selector(_ declaration: Declaration) -> String {
        guard let first = declaration.labels.first else { return declaration.baseName }
        let isPart = first.contains(/^(with|for|from|in|to|at|by|on|of|using|as|into|and)([A-Z]|$)/), word = first.prefix(1).uppercased() + first.dropFirst()
        return declaration.baseName + (first == "_" ? "" : isPart ? word : "With" + word) + ":" + declaration.labels.dropFirst().map { $0 + ":" }.joined()
    }

    /// The method that a message runs: in the class of its receiver, or in the one it inherits from.
    private func answer(_ selector: String, _ use: Use, _ file: Int) -> Match? {
        guard let from = use.from, let first = use.chain.first else { return nil }
        var type = enclosingType(from, file), rest = use.chain[...]
        func property(_ type: String?, _ name: String) -> String? {
            var current = type
            for _ in 0..<10 {
                guard let type = current else { return nil }
                if let known = properties[type]?[name] ?? (name.hasPrefix("_") ? properties[type]?[String(name.dropFirst())] : nil) { return resolveType(known.chain, known.scope, known.file)?.candidate.id }
                current = parents[type]
            }
            return nil
        }
        if first == "super" { type = type.flatMap { parents[$0] } } else if first != "self" {
            if let known = files[file].facts.declarations[from].values[first] { type = resolveType(known, [], file)?.candidate.id } else { type = property(type, first) ?? resolveType([first], [], file)?.candidate.id }
        }
        rest = rest.dropFirst()
        // `Store.shared` is a `Store`.
        for name in rest { type = property(type, name) ?? (first.first?.isUppercase == true && name.contains(/^(shared|default|main|current|standard)/) ? type : nil) }
        for _ in 0..<10 {
            guard let current = type else { return nil }
            if let match = nearest(selectors[current]?[selector] ?? [], file) { return match }
            type = parents[current]
        }
        return nil
    }

    private mutating func findParents() {
        for (file, entry) in files.enumerated() {
            for (index, declaration) in entry.facts.declarations.enumerated() where declaration.keyword == "class" {
                if let parent = declaration.inherited.first.flatMap({ resolveType($0, declaration.scope, file) })?.candidate.id, parent != ids[file][index] { parents[ids[file][index]] = parent }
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
        // Classes can inherit from a project's own base class, which can be in any file: repeat until nothing is new.
        var classes: [(id: String, parent: [String], scope: [String], file: Int)] = []
        for (file, entry) in files.enumerated() {
            for (index, declaration) in entry.facts.declarations.enumerated() where declaration.keyword == "class" {
                guard let parent = declaration.inherited.first else { continue }
                if Self.isPlatformView(parent.last ?? "") {
                    screens.insert(ids[file][index])
                    if parent.last!.hasSuffix("Controller") { controllers.insert(ids[file][index]) }
                } else { classes.append((ids[file][index], parent, declaration.scope, file)) }
            }
        }
        var isNew = true
        while isNew {
            isNew = false
            classes.removeAll { item in
                guard let parent = resolveType(item.parent, item.scope, item.file), screens.contains(parent.candidate.id) else { return false }
                screens.insert(item.id)
                if controllers.contains(parent.candidate.id) { controllers.insert(item.id) }
                isNew = true
                return true
            }
        }
        for index in nodes.indices {
            if screens.contains(nodes[index].id), nodes[index].declaration != "extension" { nodes[index].kind = .screen }
            kinds[nodes[index].id] = nodes[index].kind
        }
    }

    private mutating func addEffects() {
        for (file, entry) in files.enumerated() {
            for (index, declaration) in entry.facts.declarations.enumerated() where declaration.kind != .function {
                let type = typeNode(index, file)
                if !declaration.observed.isEmpty { observed[type, default: []].formUnion(declaration.observed.map(\.name)) }
                for (name, chain) in declaration.values { properties[type, default: [:]][name] = (chain, declaration.innerScope, file) }
            }
        }
        var found: [String: [Effect]] = [:]
        for (file, entry) in files.enumerated() {
            for (index, declaration) in entry.facts.declarations.enumerated() {
                let effects = declaration.effects + declaration.libraryEffects + stateChanges(index, file)
                if !effects.isEmpty { found[ids[file][index]] = effects }
            }
            if entry.facts.loose != nil, !entry.facts.looseEffects.isEmpty { found["file:\(entry.facts.path)"] = entry.facts.looseEffects }
        }
        let reads = reads()
        for index in nodes.indices { (nodes[index].effects, nodes[index].reads) = (found[nodes[index].id], reads[nodes[index].id]) }
    }

    /// Writes to observed properties of the type around a declaration. An initializer only sets the first values.
    func stateChanges(_ index: Int, _ file: Int) -> [Effect] {
        let declaration = files[file].facts.declarations[index]
        guard declaration.keyword != "init", !declaration.assigned.isEmpty, let type = enclosingType(index, file),
              let names = observed[type], let owner = type.split(separator: "/").last else { return [] }
        return declaration.assigned.filter { names.contains($0.name) }
            .map { Effect(kind: .state, what: "\(owner).\($0.name)", line: $0.line, source: .syntax) }
    }

    /// The lines of a screen's own drawing: what its buttons and triggers run does not draw.
    func draws(_ index: Int, _ file: Int, at line: Int) -> Bool {
        let declaration = files[file].facts.declarations[index]
        guard declaration.kind != .function || declaration.isDrawing, let type = enclosingType(index, file), kinds[type] == .screen else { return false }
        return !(declaration.taps.map(\.lines) + declaration.triggers.map(\.lines)).contains { $0.start <= line && line <= $0.end && $0 != declaration.lines }
    }

    private func reads() -> [String: [Read]] {
        var found: [String: [Read]] = [:]
        for (file, entry) in files.enumerated() {
            for use in entry.facts.uses {
                guard let from = use.from, draws(from, file, at: use.line), let type = enclosingType(from, file) else { continue }
                // `items`, `$items`, `store.items`, `store.items.count`
                var chain = use.chain[...], owner: String? = type
                chain[0] = String(chain[0].drop { $0 == "$" })
                while let name = chain.first, let current = owner {
                    if observed[current]?.contains(name) == true, let label = current.split(separator: "/").last {
                        let read = Read(what: "\(label).\(name)", line: use.line, source: .syntax)
                        if found[ids[file][from]]?.contains(read) != true { found[ids[file][from], default: []].append(read) }
                    }
                    owner = properties[current]?[name].flatMap { resolveType($0.chain, $0.scope, $0.file)?.candidate.id }
                    chain = chain.dropFirst()
                }
            }
        }
        return found
    }

    /// Links whoever calls a closure property to what the closure assigned to it calls.
    func callbacks(_ edges: [Edge]) -> [Edge]? {
        // Who calls each property that holds a closure, by its type and name.
        var callers: [String: [(id: String, line: Int, path: String)]] = [:]
        for (file, entry) in files.enumerated() {
            for use in entry.facts.uses {
                guard case .call = use.kind, let from = use.from, use.chain.count == 1, let type = enclosingType(from, file) else { continue }
                callers["\(type)|\(use.chain[0])", default: []].append((ids[file][from], use.line, entry.facts.path))
            }
        }
        var found: [String: Edge] = [:], calls: [String: [Edge]]?
        for (file, entry) in files.enumerated() {
            for (index, declaration) in entry.facts.declarations.enumerated() {
                for callback in declaration.callbacks {
                    var type = callback.receiver.isEmpty ? enclosingType(index, file) : nil
                    if let first = callback.receiver.first {
                        let written = declaration.values[first].map { (chain: $0, scope: declaration.scope, file: file) } ?? enclosingType(index, file).flatMap { properties[$0]?[first] }
                        type = written.flatMap { resolveType($0.chain, $0.scope, $0.file)?.candidate.id }
                        for name in callback.receiver.dropFirst() { type = type.flatMap { properties[$0]?[name] }.flatMap { resolveType($0.chain, $0.scope, $0.file)?.candidate.id } }
                    }
                    guard let type, let callers = callers["\(type)|\(callback.property)"] else { continue }
                    if calls == nil { calls = Dictionary(grouping: edges.filter { $0.kind == .calls || $0.kind == .references }, by: \.from) }
                    for edge in calls?[ids[file][index]] ?? [] where edge.lines.contains(where: { callback.lines.start <= $0 && $0 <= callback.lines.end }) {
                        for caller in callers where caller.id != edge.to {
                            if found["\(caller.id)|\(edge.to)"]?.repeated(at: caller.line, in: caller.path) == nil {
                                found["\(caller.id)|\(edge.to)"] = Edge(from: caller.id, to: edge.to, kind: .calls, confidence: 0.6, line: caller.line, path: caller.path, detail: "callback")
                            }
                        }
                    }
                }
            }
        }
        return found.isEmpty ? nil : found.values.sorted { ($0.from, $0.to) < ($1.from, $1.to) }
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
            // `model.open`, given to someone who calls it later.
            if let function = resolveMethod(use, [], file) {
                add(source, function.candidate.id, .references, 0.6, use.line, file)
            } else {
                linkReference(use, from: source, in: file)
            }
        case .passed:
            guard let function = resolveFunction(use.chain, [], use.scope, file) else { return }
            add(source, function.candidate.id, .references, function.confidence, use.line, file)
        case .call(let labels):
            let chain = use.chain.last == "init" ? Array(use.chain.dropLast()) : use.chain
            if let type = resolveType(chain, use.scope, file) {
                add(source, type.candidate.id, .calls, type.confidence, use.line, file)
                opens(type.candidate.id, use, file)
            } else if let function = resolveFunction(chain, labels, use.scope, file) {
                openWithFactory(chain, use, file)
                add(source, function.candidate.id, .calls, function.confidence, use.line, file)
            } else if let function = resolveMethod(use, labels, file) {
                add(source, function.candidate.id, .calls, 0.6, use.line, file)
            } else {
                openWithFactory(chain, use, file)
                linkReference(use, from: source, in: file)
            }
        case .sends(let action):
            guard let from = use.from, let own = enclosingType(from, file) else { return }
            var feature: String? = use.chain == ["send"] ? own : nil
            if feature == nil {
                let store = files[file].facts.declarations[from].values[use.chain.last!].map { (chain: $0, scope: use.scope, file: file) } ?? properties[own]?[use.chain.last!] ?? properties[own]?["store"]
                feature = store.flatMap { $0.chain.count > 1 ? resolveType(Array($0.chain.dropLast()), $0.scope, $0.file)?.candidate.id : nil }
            }
            // `.alert(.presented)` is answered by `case .alert`, better by `case .alert(.presented)`.
            func shared(_ answer: [String]) -> Int { zip(answer, action).prefix { $0 == $1 }.count }
            let known = (feature.flatMap { answers[$0] } ?? []).filter { shared($0.action) == min($0.action.count, action.count) }
            guard let best = known.max(by: { shared($0.action) < shared($1.action) }) else { return }
            add(source, best.function, .calls, known.count == 1 ? 0.8 : 0.6, use.line, file)
        case .message(let selector, let isPassed):
            guard let function = answer(selector, use, file) else { return }
            add(source, function.candidate.id, isPassed ? .references : .calls, function.confidence, use.line, file)
        case .callOnNew(let labels):
            guard let function = resolveFunction(use.chain, labels, use.scope, file) else { return }
            add(source, function.candidate.id, .calls, function.confidence, use.line, file)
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

    private mutating func opens(_ type: String, _ use: Use, _ file: Int) {
        guard controllers.contains(type), let origin = enclosingType(use.from, file) else { return }
        add(origin, type, .navigates, 0.6, use.line, file, FactCollector.makes)
    }

    private static let factories = ["instantiate", "make", "create", "configured", "new", "present", "show", "load", "build"]

    /// `SettingsViewController.configuredWith(user: user)`
    private mutating func openWithFactory(_ chain: [String], _ use: Use, _ file: Int) {
        // Every call comes by here, and a regular expression is slow.
        guard chain.count > 1, let name = chain.last, Self.factories.contains(where: name.hasPrefix) || name.contains("ontroller"),
              let type = resolveType(Array(chain.dropLast()), use.scope, file) else { return }
        opens(type.candidate.id, use, file)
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

    /// One edge per pair and kind.
    private mutating func add(_ from: String, _ to: String, _ kind: Edge.Kind, _ confidence: Double, _ line: Int,
                              _ file: Int, _ detail: String? = nil) {
        // A type naming itself says nothing; a function calling itself is recursion.
        guard from != to || kind == .calls else { return }
        let key = "\(from)|\(to)|\(kind.rawValue)"
        if let first = seenEdges[key] {
            // `present(editor)` says more than `Editor()` before it.
            if edges[first].detail == FactCollector.makes, let detail { edges[first].detail = detail }
            return edges[first].repeated(at: line, in: files[file].facts.path)
        }
        seenEdges[key] = edges.count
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

    /// `store.cart.add(_:)`: follows the written types of variables and properties to the method.
    private func resolveMethod(_ use: Use, _ labels: [String], _ file: Int) -> Match? {
        guard use.chain.count > 1, let from = use.from else { return nil }
        let declaration = files[file].facts.declarations[from]
        var type: String?
        if declaration.kind == .function, let chain = declaration.values[use.chain[0]] {
            type = resolveType(chain, use.scope, file)?.candidate.id
        } else if let owner = enclosingType(from, file), let property = properties[owner]?[use.chain[0]] {
            type = resolveType(property.chain, property.scope, property.file)?.candidate.id
        }
        for name in use.chain.dropFirst().dropLast() {
            guard let property = type.flatMap({ properties[$0]?[name] }) else { return nil }
            type = resolveType(property.chain, property.scope, property.file)?.candidate.id
        }
        guard let type, properties[type]?[use.chain.last!] == nil else { return nil }
        return overload(functions[type]?[use.chain.last!] ?? [], labels, file)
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
            guard let first = group.first else { continue }
            if group.count == 1 { return (first, 0.8) }
            // Several programs in one repository can have an `App` with the same types: the one next to the use is meant.
            let own = folders[file], same = group.filter { $0.labels.count == first.labels.count }
            func shared(_ other: Int) -> Int { zip(own, folders[other]).prefix { $0 == $1 }.count }
            return (same.reduce(first) { shared($1.file) > shared($0.file) ? $1 : $0 }, 0.6)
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
