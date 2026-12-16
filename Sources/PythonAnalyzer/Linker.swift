import ArchLensCore
import Foundation

/// Turns the facts of all files into nodes, and follows names through the imports into edges.
/// An edge is certain when imports and definitions lead to it, and a guess when the class of a value had to be worked out.
struct Linker {
    var nodes: [Node] = []
    private(set) var edges: [Edge] = []
    private(set) var queues: [Queue] = []
    private let commands: [(name: String, module: [String], function: String)]

    let files: [FileFacts]
    private let byPath: [String: Int]
    private let directories: Set<String>
    var ids: [[String]] = []
    /// Top-level functions and classes of each file; the last one of a name counts.
    private var top: [[String: Int]] = []
    /// What is written in each declaration.
    private var inside: [Place: [String: Int]] = [:]
    var imports: [[String: FileFacts.Import]] = []
    private var methods: [String: [Place]] = [:]
    private var seenEdges: [String: Int] = [:]

    struct Place: Hashable { var file: Int, index: Int }

    /// What a name stands for.
    enum Meaning {
        case file(Int)
        case package(String)
        case declaration(Place)
        /// A value of a class.
        case instance(Place)
        /// A variable of a file.
        case variable(Int)
        /// Not in the project.
        case outside
    }
    typealias Found = (meaning: Meaning, isSure: Bool)

    init(_ files: [FileFacts], commands: [(name: String, module: [String], function: String)] = []) {
        (self.files, self.commands) = (files, commands)
        byPath = Dictionary(uniqueKeysWithValues: files.enumerated().map { ($1.path, $0) })
        var directories: Set<String> = []
        for file in files {
            var directory = Self.directory(file.path)
            while !directory.isEmpty, directories.insert(directory).inserted { directory = Self.directory(directory) }
        }
        self.directories = directories
    }

    private static func directory(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
    private static func join(_ directory: String, _ name: String) -> String { directory.isEmpty ? name : directory + "/" + name }

    mutating func link() {
        addNodes()
        for (file, facts) in files.enumerated() {
            var own: [String: FileFacts.Import] = [:]
            for item in facts.imports { if let name = item.name { own[name] = item } }
            imports.append(own)
            var outer: [String: Int] = [:]
            for (index, declaration) in facts.declarations.enumerated() {
                if let parent = declaration.parent {
                    inside[Place(file: file, index: parent), default: [:]][declaration.name] = index
                    if facts.declarations[parent].isClass, !declaration.isClass { methods[declaration.name, default: []].append(Place(file: file, index: index)) }
                } else { outer[declaration.name] = index }
            }
            top.append(outer)
        }
        for file in files.indices {
            linkImports(file)
            linkClasses(file)
            for use in files[file].uses { link(use, file) }
        }
        findQueues()
        addTriggers()
        addEffects()
    }

    // MARK: Nodes

    /// The box of a file on the map: the first folder, and tests by themselves.
    private static func modules(_ files: [FileFacts]) -> [String] {
        let folders = files.map { file -> [Substring] in
            let parts = directory(file.path).split(separator: "/")
            return parts.first == "src" ? Array(parts.dropFirst()) : parts
        }
        // One package with everything in it says nothing: its folders do.
        let isSingle = Set(folders.compactMap(\.first)).subtracting(["tests", "test"]).count == 1
        return zip(files, folders).map { file, folder in
            let name = folder.prefix(isSingle ? 2 : 1).joined(separator: "/")
            let box = name.isEmpty ? "Main folder" : name
            guard isTest(file.path) else { return box }
            return name.isEmpty || ["tests", "test"].contains(name) ? "Tests" : box + " Tests"
        }
    }

    /// As pytest and Django find them.
    private static func isTest(_ path: String) -> Bool {
        let parts = path.split(separator: "/"), name = parts.last ?? ""
        return parts.dropLast().contains { $0 == "tests" || $0 == "test" } || name.hasPrefix("test_") || name.hasSuffix("_test.py") || ["tests.py", "conftest.py"].contains(name)
    }

    private mutating func addNodes() {
        let modules = Self.modules(files)
        for (module, members) in Dictionary(grouping: files.indices, by: { modules[$0] }).sorted(by: { $0.key < $1.key }) {
            var common = Self.directory(files[members[0]].path).split(separator: "/")
            for member in members { common = zip(common, Self.directory(files[member].path).split(separator: "/")).prefix { $0 == $1 }.map(\.0) }
            nodes.append(Node(id: "module:\(module)", kind: .module, name: module, path: common.joined(separator: "/")))
        }
        var used: Set<String> = []
        for (file, facts) in files.enumerated() {
            let fileID = "file:\(facts.path)"
            var node = Node(id: fileID, kind: .file, name: (facts.path as NSString).lastPathComponent, path: facts.path, lineRange: LineRange(start: 1, end: facts.lineCount),
                            parent: "module:\(modules[file])", isEntry: facts.main == nil ? nil : true, doc: facts.doc)
            let imported = Set(facts.imports.filter { $0.level == 0 }.map { ($0.loads ?? $0.module).joined(separator: ".") })
            node.imports = imported.isEmpty ? nil : imported.sorted()
            nodes.append(node)
            ids.append([])
            for declaration in facts.declarations {
                let base = "\(declaration.isClass ? "type" : "function"):\(facts.path)/\((declaration.scope + [declaration.shownName]).joined(separator: "."))"
                var id = base, number = 2
                while !used.insert(id).inserted { (id, number) = ("\(base)#\(number)", number + 1) }
                ids[file].append(id)
                let isSetUp = declaration.name == "__init__" && declaration.parent.map { facts.declarations[$0].isClass } == true
                var node = Node(id: id, kind: declaration.isClass ? .type : .function, name: declaration.shownName, path: facts.path, lineRange: declaration.lines,
                                parent: declaration.parent.map { ids[file][$0] } ?? fileID,
                                declaration: declaration.isEnum ? "enum" : declaration.isClass ? "class" : isSetUp ? "init" : "def",
                                inheritedTypes: declaration.baseTexts.isEmpty ? nil : declaration.baseTexts, doc: declaration.doc)
                node.members = declaration.members.isEmpty ? nil : declaration.members
                nodes.append(node)
            }
        }
    }

    // MARK: What starts code

    /// The text of a name in a queue: written there, or in a constant of this or another file.
    private func text(_ word: FileFacts.Word?, _ file: Int) -> String? {
        switch word {
        case nil: return nil
        case .text(let text): return text
        case .name(let chain):
            if chain.count == 1, let own = files[file].texts[chain[0]] { return own }
            return holder(chain, file).flatMap { files[$0.file].texts[$0.name] }
        }
    }

    /// The file and the name in it of a variable such as `users.router`, also after `import router as users`.
    private func holder(_ chain: [String], _ file: Int) -> (file: Int, name: String)? {
        guard let last = chain.last else { return nil }
        if chain.count == 1 {
            if files[file].globals.contains(last) { return (file, last) }
            guard let item = files[file].imports.last(where: { $0.name == last }), let member = item.member,
                  case .file(let other) = module(item.module, level: item.level, from: file)?.meaning, files[other].globals.contains(member) else { return nil }
            return (other, member)
        }
        guard case .file(let other) = resolve(Array(chain.dropLast()), from: nil, file)?.meaning else { return nil }
        return (other, last)
    }

    private mutating func findQueues() {
        // `obj.jobs = Queue("jobs")` in a helper names the attribute for every file.
        var shared: [String: Set<String>] = [:]
        for (file, facts) in files.enumerated() { for (variable, name) in facts.queueNames { if let name = text(name ?? nil, file) { shared[variable, default: []].insert(name) } } }
        var found: [String: Queue] = [:]
        func add(_ name: String, _ id: String, _ line: Int, _ isSure: Bool, _ list: WritableKeyPath<Queue, [Queue.Use]>) {
            if found[name]?[keyPath: list].contains(where: { $0.id == id }) != true { found[name, default: Queue(name: name)][keyPath: list].append(.init(id: id, line: line, confirmed: isSure)) }
        }
        let tasks = Set(files.enumerated().flatMap { file, facts in facts.starts.filter { $0.event == "task" }.map { ids[file][$0.on] } })
        for (file, facts) in files.enumerated() where !Self.isTest(facts.path) {
            func place(_ from: Int?) -> String { from.map { ids[file][$0] } ?? "file:\(facts.path)" }
            for use in facts.queues {
                let own = facts.queueNames[use.variable], isSure = use.name != nil || own != nil
                guard let name = use.name != nil ? text(use.name, file) : own != nil ? text(own!, file)
                        : use.isAttribute && shared[use.variable]?.count == 1 ? shared[use.variable]!.first : nil else { continue }
                add(name, place(use.from), use.line, isSure, use.isRead ? \.readers : \.writers)
            }
            for send in facts.sends {
                guard let target = resolve(send.target, from: send.from, file), target.left.isEmpty, case .declaration(let job) = target.meaning, send.queue != nil || tasks.contains(id(job)) else { continue }
                // Each kind of job is its own line: which one a worker takes is what matters.
                let name = files[job.file].declarations[job.index].name
                add(name, place(send.from), send.line, target.isSure, \.writers)
                add(name, id(job), files[job.file].declarations[job.index].lines.start, target.isSure, \.readers)
            }
            for (index, spider) in facts.declarations.enumerated() where spider.isClass && spider.bases.contains(where: { $0.last?.hasPrefix("Redis") == true && $0.last?.hasSuffix("Spider") == true }) {
                // scrapy-redis waits for addresses in this list.
                if let name = facts.redisKeys[index] ?? facts.spiderNames[index].map({ $0 + ":start_urls" }) { add(name, ids[file][index], spider.lines.start, true, \.readers) }
            }
        }
        queues = found.values.sorted { $0.name < $1.name }
    }

    private static func quoted(_ path: String) -> String { path.contains(" ") ? "\"\(path)\"" : path }

    /// `shop.api` for shop/api.py, as a command takes it.
    private static func dotted(_ path: String) -> String {
        let name = path.hasSuffix("/__init__.py") ? String(path.dropLast(12)) : String(path.dropLast(3))
        return (name.hasPrefix("src/") ? String(name.dropFirst(4)) : name).replacingOccurrences(of: "/", with: ".")
    }

    /// How a server or worker is started that the code only describes.
    private func servers(_ facts: FileFacts) -> [String] {
        let path = Self.dotted(facts.path)
        // `def create_app(): app = Flask(__name__)`
        let factories = facts.declarations.filter { $0.name == "create_app" || $0.name == "make_app" }.flatMap { $0.instances.values }
        if factories.contains(where: { $0?.last == "Flask" }) { return ["flask --app \(path) run"] }
        return facts.instances.sorted { $0.key < $1.key }.compactMap { name, made in
            switch made?.last {
            case "FastAPI", "Starlette", "Litestar", "Quart": "uvicorn \(path):\(name)"
            case "Flask": "flask --app \(path) run"
            case "Celery": "celery -A \(path) worker"
            default: nil
            }
        }
    }

    private mutating func addTriggers() {
        let places = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($1.id, $0) })
        func add(_ kind: Trigger.Kind, _ event: String, _ detail: String?, to id: String, lines: LineRange? = nil) {
            guard let place = places[id], let lines = lines ?? nodes[place].lineRange else { return }
            var trigger = Trigger(kind: kind, event: event, detail: detail, lines: lines)
            trigger.id = "trigger:\(nodes[place].triggers?.count ?? 0):\(id)"
            nodes[place].triggers = (nodes[place].triggers ?? []) + [trigger]
        }
        // `[project.scripts]` names a command for a function.
        var named: [Int: String] = [:], taken: Set<String> = []
        for command in commands {
            guard let module = module(command.module, level: 0, from: nil), case .file(let file) = module.meaning else { continue }
            named[file] = command.name
            guard let index = top[file][command.function], !files[file].starts.contains(where: { $0.event == "command" }) else { continue }
            add(.script, "command", command.name, to: ids[file][index])
            taken.insert(ids[file][index])
        }
        let imported = Set(edges.filter { $0.detail == "import" }.map(\.to))
        for (file, facts) in files.enumerated() where !Self.isTest(facts.path) {
            let fileID = "file:\(facts.path)", name = (facts.path as NSString).lastPathComponent
            let run = "python " + (name == "__main__.py" ? "-m " + (facts.path.contains("/") ? Self.dotted(Self.directory(facts.path) + ".py") : ".") : Self.quoted(facts.path))
            let commands = facts.starts.filter { $0.event == "command" }
            for start in facts.starts where !taken.contains(ids[file][start.on]) {
                var event = start.event, detail = start.detail
                if start.kind == .web {
                    detail = addresses(of: start.holder, file).first.map { before in
                        let path = before + (start.detail ?? "")
                        return (event.isEmpty || event == "GET" ? "" : event + " ") + (path.hasPrefix("/") ? path : "/" + path)
                    }
                    event = "route"
                } else if event == "command" {
                    // A program with one command does not ask for its name.
                    let word = commands.count == 1 && facts.instances.values.contains { $0?.last == "Typer" } ? nil : start.detail
                    detail = [start.holder == "flask" ? "flask" : named[file] ?? run, word].compactMap { $0 }.joined(separator: " ")
                }
                add(start.kind, event, detail, to: ids[file][start.on])
            }
            for handed in facts.handed {
                let detail = handed.kind != .web ? handed.detail : (handed.event.isEmpty || handed.event == "GET" ? "" : handed.event + " ") + (handed.detail ?? "")
                if handed.kind == .web, handed.detail?.hasPrefix("/") != true { continue }
                if let found = resolve(handed.target, from: handed.from, file), case .declaration(let place) = found.meaning { add(handed.kind, handed.kind == .web ? "route" : handed.event, detail, to: id(place)) }
            }
            let servers = servers(facts)
            if facts.path.contains("management/commands/"), let command = top[file]["Command"] {
                let handle = method("handle", of: Place(file: file, index: command)).map(id) ?? ids[file][command]
                add(.script, "command", "python manage.py \(name.dropLast(3))", to: handle)
            } else if let main = facts.main {
                if commands.isEmpty { add(.script, name == "manage.py" ? "django" : "main", ([run] + facts.arguments).joined(separator: " "), to: fileID, lines: main) }
            } else if !servers.isEmpty {
                for server in servers { add(.script, "server", server, to: fileID, lines: LineRange(start: 1, end: facts.lineCount)) }
            } else if let loose = facts.loose, commands.isEmpty, !imported.contains(fileID), facts.routes.isEmpty, !facts.starts.contains(where: { $0.kind == .web || $0.kind == .queue }), !Self.isLoaded(facts.path) {
                let isStreamlit = facts.imports.contains { ($0.loads ?? $0.module).first == "streamlit" }
                add(.script, "file", isStreamlit ? "streamlit run \(Self.quoted(facts.path))" : ([run] + facts.arguments).joined(separator: " "), to: fileID, lines: loose)
            }
            for (index, declaration) in facts.declarations.enumerated() where declaration.isClass && declaration.bases.contains(where: { $0.last?.hasSuffix("Spider") == true }) {
                guard let spider = facts.spiderNames[index] else { continue }
                let first = ["start_requests", "start", "parse"].compactMap { method($0, of: Place(file: file, index: index)) }.first
                add(.script, "scrapy", "scrapy crawl \(spider)", to: first.map(id) ?? ids[file][index])
            }
            for handler in facts.handlers { add(.message, "lambda", nil, to: ids[file][handler]) }
        }
        for (address, route, file) in addresses() {
            let detail = "/" + address
            if let chain = route.target, let found = resolve(chain, from: nil, file), case .declaration(let place) = found.meaning {
                // A class answers with a method for each way of asking.
                let methods = !isClass(place) ? [] : ["get", "post", "put", "patch", "delete"].compactMap { name in method(name, of: place).map { (name, $0) } }
                for (name, method) in methods { add(.web, "path", (name == "get" ? "" : name.uppercased() + " ") + detail, to: id(method)) }
                if methods.isEmpty { add(.web, "path", detail, to: id(place)) }
            } else { add(.web, "path", detail, to: "file:\(files[file].path)", lines: route.lines) }
        }
        findPrograms()
        for queue in queues { for reader in queue.readers where nodes[places[reader.id]!].triggers?.contains(where: { $0.event == "task" }) != true { add(.queue, "get", queue.name, to: reader.id) } }
    }

    /// Which programs get to a queue: the code that puts something in it is often in a helper.
    private mutating func findPrograms() {
        guard !queues.isEmpty else { return }
        let functions = Set(nodes.filter { $0.kind == .function }.map(\.id)), makers = Dictionary(nodes.filter { $0.declaration == "init" }.compactMap { node in node.parent.map { ($0, node.id) } }) { first, _ in first }
        // `resize.delay(id)` does not run `resize` here.
        let tasks = Set(nodes.filter { $0.triggers?.contains { $0.event == "task" } == true }.map(\.id))
        let next = Dictionary(grouping: edges.filter { !tasks.contains($0.to) && ($0.kind == .calls || $0.kind == .references && functions.contains($0.to)) }, by: \.from)
        var programs: [String: Set<String>] = [:]
        for node in nodes {
            let starts = (node.triggers ?? []).filter { $0.kind != .queue }
            guard !starts.isEmpty else { continue }
            var seen: Set = [node.id], open = [node.id]
            while let id = open.popLast() {
                for to in (next[id] ?? []).map(\.to) + [makers[id]].compactMap({ $0 }) where seen.insert(to).inserted { open.append(to) }
            }
            for id in seen { programs[id, default: []].insert(node.id) }
        }
        for queue in queues.indices {
            for list in [\Queue.writers, \Queue.readers] {
                for use in queues[queue][keyPath: list].indices { queues[queue][keyPath: list][use].programs = programs[queues[queue][keyPath: list][use].id]?.sorted() ?? [] }
            }
        }
    }

    /// What comes before the addresses of a router, through every place that takes it in.
    private func addresses(of router: String?, _ file: Int, depth: Int = 0) -> [String] {
        guard let router, depth < 5 else { return [""] }
        let own = files[file].prefixes[router] ?? ""
        let found = files.indices.flatMap { other in
            files[other].mounts.filter { mount in mount.target.last.map { _ in holder(mount.target, other).map { $0.file == file && $0.name == router } ?? false } ?? false }
                .flatMap { mount in addresses(of: mount.on, other, depth: depth + 1).map { $0 + (mount.replaces ? mount.prefix ?? own : (mount.prefix ?? "") + own) } }
        }
        return found.isEmpty ? [own] : found
    }

    /// Files that a framework or a tool loads, so running them by hand does nothing.
    private static func isLoaded(_ path: String) -> Bool {
        ["__init__.py", "settings.py", "urls.py", "wsgi.py", "asgi.py", "admin.py", "apps.py", "models.py", "setup.py", "conftest.py", "noxfile.py", "fabfile.py"].contains((path as NSString).lastPathComponent) || path.contains("migrations/")
    }

    /// Every web address of Django's `urlpatterns`, with what comes before it through `include`.
    private func addresses() -> [(address: String, route: FileFacts.Route, file: Int)] {
        var included: Set<Int> = [], found: [(address: String, route: FileFacts.Route, file: Int)] = []
        func target(_ route: FileFacts.Route, _ file: Int) -> Int? {
            guard let name = route.included, let module = module(name, level: 0, from: file), case .file(let other) = module.meaning else { return nil }
            return other
        }
        for file in files.indices { for route in files[file].routes { if let other = target(route, file), other != file { included.insert(other) } } }
        func walk(_ file: Int, _ before: String, _ depth: Int) {
            for route in files[file].routes {
                // `^login/$` is login/.
                let address = before + route.pattern.replacing(/^\^|\$$/, with: "")
                if let router = route.included, router.last == "urls", case let own = files[file].registered.filter({ $0.router == router[0] }), !own.isEmpty {
                    found += own.map { (address + $0.route.pattern, $0.route, file) }
                } else if route.included == nil { found.append((address, route, file)) } else if depth < 5, let other = target(route, file) { walk(other, address, depth + 1) }
            }
        }
        for file in files.indices where !included.contains(file) && !Self.isTest(files[file].path) { walk(file, "", 0) }
        return found
    }

    // MARK: Edges

    private mutating func add(_ from: String, _ to: String, _ kind: Edge.Kind, _ isSure: Bool, _ line: Int, _ file: Int, _ detail: String? = nil) {
        guard from != to || kind == .calls else { return }
        let key = "\(from)|\(to)|\(kind.rawValue)"
        if let first = seenEdges[key] {
            if isSure { (edges[first].source, edges[first].confidence) = (.index, 1) }
            return edges[first].repeated(at: line, in: files[file].path)
        }
        seenEdges[key] = edges.count
        edges.append(Edge(from: from, to: to, kind: kind, source: isSure ? .index : .syntax, confidence: isSure ? 1 : 0.6, line: line, path: files[file].path, detail: detail))
    }

    private mutating func linkImports(_ file: Int) {
        for item in files[file].imports {
            var target = module(item.loads ?? item.module, level: item.level, from: file)
            // `from package import file`
            if let name = item.member, let found = target, let member = member(name, of: found.meaning, 0), case .file = member.meaning { target = (member.meaning, found.isSure) }
            guard let target, case .file(let other) = target.meaning, other != file else { continue }
            add("file:\(files[file].path)", "file:\(files[other].path)", .references, target.isSure, item.line, file, "import")
        }
    }

    private mutating func linkClasses(_ file: Int) {
        for (index, declaration) in files[file].declarations.enumerated() where declaration.isClass {
            let place = Place(file: file, index: index)
            for base in declaration.bases {
                guard let found = resolve(base, from: declaration.parent, file), found.left.isEmpty, case .declaration(let parent) = found.meaning, isClass(parent) else { continue }
                add(ids[file][index], id(parent), .inherits, found.isSure, declaration.lines.start, file)
            }
            // Whoever calls the method of the base class can run this one.
            for (name, own) in inside[place] ?? [:] where !files[file].declarations[own].isClass && name != "__init__" {
                guard let base = inherited(name, of: place) else { continue }
                add(ids[file][own], id(base), .references, true, files[file].declarations[own].lines.start, file, "override")
            }
        }
    }

    private mutating func link(_ use: FileFacts.Use, _ file: Int) {
        guard let found = resolve(use.chain, from: use.from, file) else {
            // A value that nothing is known about. One method with that name in the whole project is a good guess.
            if use.isCall, use.chain.count > 1, let name = use.chain.last, !Self.common.contains(name), let own = methods[name], own.count == 1 {
                add(source(use, file), id(own[0]), .calls, false, use.line, file)
            }
            return
        }
        let from = source(use, file), isWhole = found.left.isEmpty
        switch found.meaning {
        case .declaration(let place): add(from, id(place), isWhole && use.isCall ? .calls : .references, found.isSure, use.line, file)
        case .variable(let other), .file(let other): if other != file { add(from, "file:\(files[other].path)", .references, found.isSure, use.line, file) }
        case .instance, .package, .outside: break
        }
    }

    private func source(_ use: FileFacts.Use, _ file: Int) -> String { use.from.map { ids[file][$0] } ?? "file:\(files[file].path)" }
    private func id(_ place: Place) -> String { ids[place.file][place.index] }
    private func isClass(_ place: Place) -> Bool { files[place.file].declarations[place.index].isClass }

    /// Methods of Python's own values and common libraries: a project's method with the same name is most likely not meant.
    private static let common: Set<String> = ["add", "append", "clear", "close", "commit", "connect", "copy", "count", "create", "delete", "encode", "decode", "execute", "extend", "fetch", "filter", "find",
        "flush", "format", "get", "index", "info", "insert", "items", "join", "keys", "load", "open", "pop", "post", "put", "quit", "read", "remove", "replace", "reset", "run", "save", "search", "seek", "send",
        "set", "sort", "split", "start", "stop", "strip", "submit", "text", "update", "upload", "values", "wait", "write"]

    // MARK: Names

    /// Follows `chain` as far as the source says. `left` is what could not be followed. Nil: nothing is known about the first name.
    func resolve(_ chain: [String], from: Int?, _ file: Int, depth: Int = 0) -> (meaning: Meaning, isSure: Bool, left: ArraySlice<String>)? {
        guard depth < 8, let name = chain.first, var found = start(name, from: from, file, depth) else { return nil }
        var rest = chain.dropFirst()
        // `super().save()`
        if name == "super", rest.first == "()" {
            rest = rest.dropFirst()
            guard let method = rest.first, case .instance(let own) = found.meaning,
                  let base = inherited(method, of: own) else { return (.outside, true, []) }
            return (.declaration(base), true, rest.dropFirst())
        }
        while let next = rest.first {
            switch found.meaning {
            case .file, .package:
                // An unknown name of a known file is one that it makes while it runs.
                guard let member = member(next, of: found.meaning, depth) else { return (found.meaning, found.isSure, rest) }
                found = (member.meaning, member.isSure && found.isSure)
            case .declaration(let place):
                if next == "()" {
                    guard isClass(place) else { return (.outside, true, []) }
                    found.meaning = .instance(place)
                } else {
                    guard isClass(place), let inner = method(next, of: place) else { return (found.meaning, found.isSure, rest) }
                    found.meaning = .declaration(inner)
                }
            case .instance(let place):
                if let inner = method(next, of: place) {
                    found.meaning = .declaration(inner)
                } else if next == "start", let run = method("run", of: place) {
                    // A thread or process: `start` runs `run`.
                    found = (.declaration(run), false)
                } else if let value = value(next, of: place, depth) {
                    found = (value.meaning, false)
                } else { return (.outside, true, []) }
            case .variable, .outside: return (found.meaning, found.isSure, rest)
            }
            rest = rest.dropFirst()
        }
        return (found.meaning, found.isSure, rest)
    }

    private func start(_ name: String, from: Int?, _ file: Int, _ depth: Int) -> Found? {
        let facts = files[file]
        if ["self", "cls", "super"].contains(name), let from, let owner = facts.owner(of: from) { return (name == "cls" ? .declaration(Place(file: file, index: owner)) : .instance(Place(file: file, index: owner)), true) }
        var around = from, isFirst = true
        while let index = around {
            let declaration = facts.declarations[index]
            // The names of a class are not seen from inside its methods.
            if !declaration.isClass || isFirst {
                if let inner = inside[Place(file: file, index: index)]?[name] { return (.declaration(Place(file: file, index: inner)), true) }
                if declaration.locals.contains(name) || declaration.isClass && declaration.instances[name] != nil {
                    return instance(declaration.instances[name] ?? nil, from: declaration.parent, file, depth, in: name)
                }
            }
            (around, isFirst) = (declaration.parent, false)
        }
        return global(name, file, depth)
    }

    /// A value made by calling `made`.
    private func instance(_ made: [String]?, from: Int?, _ file: Int, _ depth: Int, in name: String) -> Found? {
        guard let made, made.first != name, let found = resolve(made, from: from, file, depth: depth + 1) else { return nil }
        if case .outside = found.meaning { return (.outside, true) }
        guard found.left.isEmpty, case .declaration(let place) = found.meaning, isClass(place) else { return nil }
        return (.instance(place), false)
    }

    /// A name at the top of a file: imported, defined or assigned there.
    private func global(_ name: String, _ file: Int, _ depth: Int) -> Found? {
        guard depth < 8 else { return nil }
        if let index = top[file][name] { return (.declaration(Place(file: file, index: index)), true) }
        if let item = imports[file][name] {
            guard let found = module(item.module, level: item.level, from: file) else { return (.outside, true) }
            guard let wanted = item.member else { return found }
            return member(wanted, of: found.meaning, depth + 1).map { ($0.meaning, $0.isSure && found.isSure) } ?? found
        }
        if files[file].globals.contains(name) { return instance(files[file].instances[name] ?? nil, from: nil, file, depth, in: name) ?? (.variable(file), true) }
        // The last `import *` that has the name counts.
        for item in files[file].imports.reversed() where item.name == nil && !name.hasPrefix("_") {
            if let found = module(item.module, level: item.level, from: file), case .file(let other) = found.meaning, other != file,
               let member = global(name, other, depth + 1) {
                if case .outside = member.meaning { return member }
                return (member.meaning, member.isSure && found.isSure)
            }
        }
        return nil
    }

    private func member(_ name: String, of meaning: Meaning, _ depth: Int) -> Found? {
        switch meaning {
        case .file(let file):
            if let found = global(name, file, depth) { return found }
            // `package/__init__.py` also holds the files next to it.
            return files[file].path.hasSuffix("/__init__.py") ? member(name, of: .package(Self.directory(files[file].path)), depth) : nil
        case .package(let directory): return at(Self.join(directory, name)).map { ($0, true) }
        default: return nil
        }
    }

    /// The file or folder of a module at `path`.
    private func at(_ path: String) -> Meaning? {
        if let file = byPath[path + "/__init__.py"] ?? byPath[path + ".py"] { return .file(file) }
        return directories.contains(path) ? .package(path) : nil
    }

    func module(_ parts: [String], level: Int, from file: Int?) -> Found? {
        var directory = file.map { Self.directory(files[$0].path) } ?? ""
        if level > 0 {
            for _ in 1..<level { directory = Self.directory(directory) }
            if parts.isEmpty { return directory.isEmpty ? (.package(""), true) : at(directory).map { ($0, true) } }
            return at(Self.join(directory, parts.joined(separator: "/"))).map { ($0, true) }
        }
        let path = parts.joined(separator: "/")
        // Next to the file, then in the folders around it: where a script is started from, or what it adds to `sys.path`.
        while true {
            if let found = at(Self.join(directory, path)) {
                return (found, true)
            }
            if directory.isEmpty { break }
            directory = Self.directory(directory)
        }
        if let found = at("src/" + path) { return (found, true) }
        let ends = files.indices.filter { files[$0].path.hasSuffix("/\(path).py") || files[$0].path.hasSuffix("/\(path)/__init__.py") }
        return parts.count > 1 && ends.count == 1 ? (.file(ends[0]), false) : nil
    }

    // MARK: Classes

    /// The project's classes that a class inherits from, the closest first.
    private func bases(of place: Place) -> [(place: Place, isSure: Bool)] {
        var found: [(place: Place, isSure: Bool)] = [], waiting = [place], seen: Set<Place> = [place]
        while !waiting.isEmpty {
            let current = waiting.removeFirst(), declaration = files[current.file].declarations[current.index]
            for base in declaration.bases {
                guard let parent = resolve(base, from: declaration.parent, current.file), parent.left.isEmpty, case .declaration(let next) = parent.meaning,
                      isClass(next), seen.insert(next).inserted else { continue }
                found.append((next, parent.isSure))
                waiting.append(next)
            }
        }
        return found
    }

    private func method(_ name: String, of place: Place) -> Place? {
        inside[place]?[name].map { Place(file: place.file, index: $0) } ?? inherited(name, of: place)
    }

    private func inherited(_ name: String, of place: Place) -> Place? {
        for base in bases(of: place) { if let own = inside[base.place]?[name] { return Place(file: base.place.file, index: own) } }
        return nil
    }

    /// `self.store`, where the class says `self.store = Store()`.
    private func value(_ name: String, of place: Place, _ depth: Int) -> Found? {
        for owner in [place] + bases(of: place).map(\.place) {
            let declaration = files[owner.file].declarations[owner.index]
            guard let made = declaration.instances[name] else { continue }
            // `self.store = Store()` was written in a method, so the names of the class are not seen.
            return instance(made, from: nil, owner.file, depth, in: "")
        }
        return nil
    }
}
