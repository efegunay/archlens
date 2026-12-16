import ArchLensCore
import Foundation

/// What one file says by itself. Names are not resolved yet.
struct FileFacts {
    struct Declaration {
        var isClass: Bool
        var name: String
        var lines: LineRange
        var bytes: Range<UInt32>
        /// The names around it, the outermost first.
        var scope: [String]
        var parent: Int?
        var doc: String?
        /// Base classes as written, and those that are plain names.
        var baseTexts: [String] = []
        var bases: [[String]] = []
        var members: [Member] = []
        /// Functions: parameters and what it assigns. These hide the names of the file.
        var locals: Set<String> = []
        /// The class of a local variable, or for a class of `self.name`, as far as the source says. `nil`: not always the same.
        var instances: [String: [String]?] = [:]

        var shownName: String { isClass ? name : name + "()" }
    }

    struct Import {
        /// How the file calls it; nil for `from x import *`.
        var name: String?
        /// What the name stands for, or for `from x import y` where y comes from.
        var module: [String]
        /// `import a.b` gives the name a, and loads a.b.
        var loads: [String]?
        /// The dots of `from ..x import y`.
        var level = 0
        /// `y` in `from x import y`.
        var member: String?
        var line: Int
    }

    /// What starts a declaration, as its decorators or base class say.
    struct Start {
        var kind: Trigger.Kind
        var event: String
        var detail: String?
        var on: Int
        /// The app or router it belongs to.
        var holder: String?
    }

    /// A function given to something that runs it later: `scheduler.add_job(clean, "cron")`.
    struct Handed {
        var kind: Trigger.Kind
        var event: String
        var detail: String?
        var target: [String]
        var from: Int?
        var line: Int
    }

    /// `app.include_router(users.router, prefix="/users")`
    struct Mount {
        var target: [String]
        var prefix: String?
        /// Flask: the address given here is used in place of the blueprint's own.
        var replaces: Bool
        var on: String
    }

    /// Work for another process: `resize.delay(id)`, `queue.enqueue(resize, id)`.
    struct Send {
        var target: [String]
        var queue: String?
        var from: Int?
        var line: Int
    }

    enum Word: Equatable {
        case text(String)
        case name([String])
    }

    /// `path("report/", views.report)` in Django.
    struct Route {
        var pattern: String
        var target: [String]?
        /// The file of `include("app.urls")`.
        var included: [String]?
        var lines: LineRange
    }

    struct QueueUse {
        /// The name of the queue itself, else the variable it is in.
        var name: Word?
        var variable: String
        var isAttribute: Bool
        var isRead: Bool
        var from: Int?
        var line: Int
    }

    struct Use {
        /// `a.b().c` is a, b, (), c.
        var chain: [String]
        var isCall: Bool
        var line: Int
        /// The declaration it is in.
        var from: Int?
    }

    var path: String
    var lineCount = 0
    var hasErrors = false
    var doc: String?
    /// From the first `if __name__ == "__main__"` to the end of the last one.
    var main: LineRange?
    /// Calls outside functions and that check: they run when the file does.
    var loose: LineRange?
    /// The words that `argparse` takes: `--workers`.
    var arguments: [String] = []
    var starts: [Start] = []
    var routes: [Route] = []
    /// `name = "products"` in a Scrapy spider, by the class.
    var spiderNames: [Int: String] = [:]
    /// `redis_key = "shop:urls"` in one that reads its addresses from Redis.
    var redisKeys: [Int: String] = [:]
    var queues: [QueueUse] = []
    /// The queue in a variable or attribute; nil when it holds another kind of queue.
    var queueNames: [String: Word?] = [:]
    var sends: [Send] = []
    /// Conditions, by the declaration they are in; -1 for the file.
    var branches: [Int: [Branch]] = [:]
    /// Lines with an `open` that writes.
    var writes: Set<Int> = []
    var handed: [Handed] = []
    var mounts: [Mount] = []
    /// `router = APIRouter(prefix="/users")`
    var prefixes: [String: String] = [:]
    /// `router.register("users", UserViews)` in Django REST, by the router.
    var registered: [(router: String, route: Route)] = []
    /// Functions that a cloud service calls: `def handler(event, context)`.
    var handlers: [Int] = []
    /// `QUEUE = "jobs"`
    var texts: [String: String] = [:]
    var declarations: [Declaration] = []
    var imports: [Import] = []
    var uses: [Use] = []
    /// Names that the file itself assigns, outside functions and classes.
    var globals: Set<String> = []
    var instances: [String: [String]?] = [:]
}

/// Walks one file.
struct FactCollector {
    private(set) var facts: FileFacts
    /// Names that a function takes from the file with `global`.
    private var shared: [Int: Set<String>] = [:]
    private var isInMain = false
    private var choices = 0

    static func collect(path: String, tree: PythonTree) -> FileFacts {
        var collector = FactCollector(facts: FileFacts(path: path))
        let root = tree.root
        collector.facts.hasErrors = tree.hasErrors
        collector.facts.lineCount = max(1, root.endLine)
        collector.facts.doc = collector.doc(of: root)
        collector.visit(root, in: nil)
        return collector.facts
    }

    private mutating func visit(_ node: Syntax?, in from: Int?) {
        guard let node else { return }
        switch node.type {
        case "comment": return
        case "try_statement":
            choices += 1
            for part in node.children where part.type == "except_clause" || part.type == "except_group_clause" { branch(.catch, [], part.children.last, in: from) }
            node.children.forEach { visit($0, in: from) }
        case "expression_statement":
            if from == nil, !isInMain { noteLoose(node) }
            node.children.forEach { visit($0, in: from) }
        case "decorated_definition":
            guard let definition = node["definition"] else { return }
            declare(definition, around: node, in: from)
        case "function_definition", "class_definition": declare(node, around: node, in: from)
        case "import_statement", "import_from_statement": read(node)
        case "future_import_statement": return
        case "global_statement", "nonlocal_statement":
            if let from { shared[from, default: []].formUnion(node.children.map(\.text)) }
        case "if_statement":
            noteIf(node, in: from)
            if from == nil, let condition = node["condition"]?.text, condition.contains("__name__"), condition.contains("__main__") {
                facts.main = LineRange(start: facts.main?.start ?? node.line, end: node.endLine)
                isInMain = true
                node.children.forEach { visit($0, in: from) }
                isInMain = false
            } else { node.children.forEach { visit($0, in: from) } }
        case "assignment":
            if let left = node["left"] {
                let made = node["type"].flatMap { chain($0.children.first ?? $0) } ?? node["right"].flatMap(madeBy)
                bind(left, to: made, value: node["right"], in: from)
                if let made, made.last?.hasSuffix("Queue") == true, let variable = chain(left)?.last {
                    let arguments = node["right"]?["arguments"]?.children ?? []
                    facts.queueNames[variable] = .some(word(arguments.first { $0.type != "keyword_argument" && $0.type != "comment" } ?? keyword("name", arguments)))
                }
                if from == nil, left.type == "identifier", let right = node["right"] {
                    if let text = text(right) { facts.texts[left.text] = text }
                    let arguments = right["arguments"]?.children ?? []
                    if let prefix = text(keyword("prefix", arguments) ?? keyword("url_prefix", arguments)) { facts.prefixes[left.text] = prefix }
                }
            }
            visit(node["type"], in: from)
            visit(node["right"], in: from)
        case "augmented_assignment":
            visit(node["left"], in: from)
            visit(node["right"], in: from)
        case "named_expression":
            if let name = node["name"] { bind(name, to: node["value"].flatMap(madeBy), in: from) }
            visit(node["value"], in: from)
        case "for_statement", "for_in_clause":
            if let left = node["left"] { bind(left, to: nil, in: from) }
            node.children.filter { $0.start != node["left"]?.start }.forEach { visit($0, in: from) }
        case "as_pattern":
            // `with open(path) as file`, `except Failure as error`
            let parts = node.children
            for target in parts where target.type == "as_pattern_target" {
                target.children.forEach { bind($0, to: parts.first.flatMap(madeBy), in: from) }
            }
            parts.filter { $0.type != "as_pattern_target" }.forEach { visit($0, in: from) }
        case "lambda":
            parameters(node["parameters"], in: from)
            visit(node["body"], in: from)
        case "case_clause":
            // shortcut: the names that a pattern gives are not followed.
            visit(node["consequence"], in: from)
            visit(node["guard"], in: from)
        case "call":
            guard let function = node["function"] else { return }
            use(function, isCall: true, in: from)
            look(at: node, in: from)
            visit(node["arguments"], in: from)
        case "identifier", "attribute": use(node, isCall: false, in: from)
        case "keyword_argument": visit(node["value"], in: from)
        default: node.children.forEach { visit($0, in: from) }
        }
    }

    // MARK: Declarations

    private mutating func declare(_ node: Syntax, around whole: Syntax, in parent: Int?) {
        guard let name = node["name"]?.text else { return }
        let isClass = node.type == "class_definition", index = facts.declarations.count
        let scope = parent.map { facts.declarations[$0].scope + [facts.declarations[$0].shownName] } ?? []
        facts.declarations.append(.init(isClass: isClass, name: name, lines: LineRange(start: whole.line, end: whole.endLine), bytes: whole.start..<whole.end,
                                        scope: scope, parent: parent, doc: node["body"].flatMap(doc)))
        // A function in a function is a name of that function only.
        if let parent, !facts.declarations[parent].isClass { facts.declarations[parent].locals.insert(name) }
        for decorator in whole.children where decorator.type == "decorator" {
            visit(decorator, in: index)
            if let call = decorator.children.first { start(index, by: call) }
        }
        if isClass {
            for base in node["superclasses"]?.children ?? [] where base.type != "comment" {
                if base.type != "keyword_argument" {
                    facts.declarations[index].baseTexts.append(base.text)
                    // `Generic[Item]`
                    if let chain = chain(base.type == "subscript" ? base["value"] ?? base : base) { facts.declarations[index].bases.append(chain) }
                }
                if chain(base) == nil { visit(base, in: index) }
            }
        } else {
            parameters(node["parameters"], in: index)
            let names = (node["parameters"]?.children ?? []).map { ($0["name"] ?? ($0.type == "typed_parameter" ? $0.children.first : $0))?.text }
            if parent == nil, name == "lambda_handler" || names == ["event", "context"] { facts.handlers.append(index) }
            visit(node["return_type"], in: index)
        }
        visit(node["body"], in: index)
    }

    private mutating func parameters(_ list: Syntax?, in from: Int?) {
        for parameter in list?.children ?? [] {
            let type = parameter["type"], name = parameter["name"] ?? (parameter.type == "typed_parameter" ? parameter.children.first : parameter)
            if let name { bind(name, to: type.flatMap { chain($0.children.first ?? $0) }, in: from) }
            visit(type, in: from)
            visit(parameter["value"], in: from)
        }
    }

    private func doc(of body: Syntax) -> String? {
        guard let first = body.children.first(where: { $0.type != "comment" }), isDoc(first), let text = first.children.first else { return nil }
        let words = text.children.filter { $0.type == "string_content" }.map(\.text).joined().split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }.drop(while: \.isEmpty).prefix { !$0.isEmpty }.joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.range(of: ". ").map { String(words[..<$0.lowerBound]) + "." } ?? words
    }

    // MARK: Conditions

    private mutating func branch(_ kind: Branch.Kind, _ conditions: [String], _ block: Syntax?, in from: Int?) {
        guard let block, block.type == "block" else { return }
        let statements = block.children.filter { $0.type != "comment" }, leaving: Set = ["return_statement", "raise_statement", "continue_statement", "break_statement", "pass_statement"]
        facts.branches[from ?? -1, default: []].append(Branch(kind: kind, conditions: conditions, choice: choices, lines: LineRange(start: block.line, end: block.endLine),
                                                              onlyLeaves: statements.allSatisfy { leaving.contains($0.type) }))
    }

    private mutating func noteIf(_ node: Syntax, in from: Int?) {
        if from == nil, node["condition"]?.text.contains("__name__") == true { return }
        choices += 1
        branch(.if, Self.conditions(node["condition"]?.text ?? ""), node["consequence"], in: from)
        for part in node.children {
            if part.type == "elif_clause" { branch(.if, Self.conditions(part["condition"]?.text ?? ""), part["consequence"], in: from) }
            if part.type == "else_clause" { branch(.else, [], part["body"], in: from) }
        }
    }

    /// As Swift would write it when it then has plain words, else as it is written.
    static func conditions(_ text: String) -> [String] {
        let parts = text.contains(" or ") || text.contains("(") ? [text] : text.components(separatedBy: " and ")
        let said = parts.map { part in
            var part = part.trimmingCharacters(in: .whitespacesAndNewlines).replacing(/\ is not None$/, with: " != nil").replacing(/\ is None$/, with: " == nil").replacing("'", with: "\"")
            if part.hasPrefix("not ") { part = "!" + part.dropFirst(4) }
            // `if rows` asks if there are any, not if it is on.
            if part.contains(/^!?[\w.]+$/), !part.contains(/^!?(\w+\.)*(is|has|can|use|should|enable|force|skip|stop|debug|verbose|dry)(_|$)/) {
                part = part.hasPrefix("!") ? part.dropFirst() + " == nil" : part + " != nil"
            }
            return part
        }
        return Branch(kind: .if, conditions: said, choice: 0, lines: LineRange(start: 0, end: 0), onlyLeaves: false).plain != nil ? said : [text]
    }

    // MARK: What starts code

    /// The first text in some arguments, also inside a call: `rkey("jobs")`. Without the parts that are worked out later.
    private func firstText(_ node: Syntax) -> String? {
        if node.type == "string" {
            let text = node.children.filter { $0.type == "string_content" }.map(\.text).joined().trimmingCharacters(in: CharacterSet(charactersIn: ": "))
            return text.isEmpty ? nil : text
        }
        return node.children.lazy.compactMap(firstText).first
    }

    /// The whole text of an argument that is nothing else.
    private func text(_ node: Syntax?) -> String? {
        guard let node, ["string", "concatenated_string"].contains(node.type) else { return nil }
        return node.type == "string" ? node.children.filter { $0.type == "string_content" }.map(\.text).joined() : node.children.compactMap { text($0) }.joined()
    }

    /// A name that is written there, or the constant that holds it.
    private func word(_ node: Syntax?) -> FileFacts.Word? {
        guard let node else { return nil }
        return firstText(node).map { .text($0) } ?? (node.type == "call" ? nil : chain(node).map { .name($0) })
    }

    private func keyword(_ name: String, _ arguments: [Syntax]) -> Syntax? { arguments.first { $0.type == "keyword_argument" && $0["name"]?.text == name }?["value"] }

    private static let methods: Set<String> = ["get", "post", "put", "delete", "patch", "head", "options"]
    /// Libraries in which `@bot.command()` answers a chat message.
    private static let bots: Set<String> = ["discord", "disnake", "nextcord", "telebot", "telegram", "aiogram", "pyrogram", "telethon", "slack_bolt", "twitchio"]

    private var isBot: Bool { facts.imports.contains { Self.bots.contains(($0.loads ?? $0.module).first ?? "") } }

    private static func address(_ methods: [String], _ path: String) -> String { (methods.isEmpty || methods == ["GET"] ? "" : methods.joined(separator: ", ") + " ") + path }

    private mutating func start(_ index: Int, by node: Syntax) {
        guard let chain = chain(node.type == "call" ? node["function"] ?? node : node), let last = chain.last else { return }
        let arguments = node["arguments"]?.children ?? [], first = text(arguments.first { $0.type != "keyword_argument" }), name = facts.declarations[index].name
        func add(_ kind: Trigger.Kind, _ event: String, _ detail: String?, holder: String? = nil) {
            facts.starts.append(.init(kind: kind, event: event, detail: detail, on: index, holder: holder))
        }
        if chain.count > 1, let path = first ?? text(keyword("path", arguments)), ["route", "websocket", "api_route"].contains(last) || Self.methods.contains(last) && (path.isEmpty || path.hasPrefix("/")) {
            let written = keyword("methods", arguments)?.children.compactMap { text($0) }
            add(.web, (Self.methods.contains(last) ? [last.uppercased()] : written ?? []).joined(separator: ", "), path, holder: chain[chain.count - 2])
        } else if chain.count > 1, isBot, ["command", "event", "message", "message_handler", "on_message", "on", "hybrid_command", "callback_query_handler"].contains(last) {
            add(.message, "chat", last.hasSuffix("command") ? "/" + (first ?? text(keyword("name", arguments)) ?? name) : nil)
        } else if ["scheduled_job", "repeat_every", "periodic_task", "on_schedule"].contains(last) { add(.timer, last, nil)
        } else if ["shared_task", "task", "actor", "db_task"].contains(last) { add(.queue, "task", name)
        } else if last == "command", chain.count > 1 {
            // `@click.command()` is the whole program, `@cli.command()` a part of one.
            add(.script, "command", chain[0] == "click" ? nil : first ?? text(keyword("name", arguments)) ?? name.replacingOccurrences(of: "_", with: "-"), holder: chain.contains("cli") && chain.count > 2 ? "flask" : nil)
        } else if last == "http" || last == "cloud_event", chain[0] == "functions_framework" { add(.message, "lambda", nil)
        } else if last == "receiver" || last == "listens_for" { add(.message, "signal", nil) }
    }

    private static let reads: Set<String> = ["get", "get_nowait", "consume"], writes: Set<String> = ["put", "lput", "put_nowait"]
    /// The first argument is the name of the list, channel or topic.
    private static let namedReads: Set<String> = ["blpop", "brpop", "lpop", "rpop", "subscribe", "psubscribe"], namedWrites: Set<String> = ["lpush", "rpush", "publish", "xadd", "produce"]
    /// Calls that prepare a file and do no work.
    private static let preparing: Set<String> = ["append", "insert", "extend", "update", "basicConfig", "load_dotenv", "mount", "filterwarnings", "simplefilter", "setdefault", "setup", "seed", "configure", "config", "init_app",
                                                 "create_all", "getLogger", "connect", "use", "autodiscover_tasks", "config_from_object", "warn", "super"]

    private mutating func noteLoose(_ statement: Syntax) {
        guard let call = statement.children.first, call.type == "call", let last = call["function"].flatMap(chain)?.last, !Self.preparing.contains(last),
              !["add_", "set_", "register", "include_"].contains(where: last.hasPrefix) else { return }
        facts.loose = LineRange(start: facts.loose?.start ?? statement.line, end: max(facts.loose?.end ?? 0, statement.endLine))
    }

    private mutating func look(at call: Syntax, in from: Int?) {
        guard let function = call["function"], let chain = chain(function), let last = chain.last else { return }
        let arguments = call["arguments"]?.children.filter { $0.type != "comment" } ?? [], plain = arguments.filter { $0.type != "keyword_argument" }
        let variable = chain.count > 1 ? chain[chain.count - 2] : "", made = from.flatMap { facts.declarations[$0].instances[variable] ?? nil } ?? facts.instances[variable] ?? nil
        func line(_ name: FileFacts.Word?, isRead: Bool) {
            if let name { facts.queues.append(.init(name: name, variable: variable, isAttribute: false, isRead: isRead, from: from, line: call.line)) }
        }
        func hand(_ kind: Trigger.Kind, _ event: String, _ detail: String?, to target: Syntax?) {
            if let target, let chain = self.chain(target) { facts.handed.append(.init(kind: kind, event: event, detail: detail, target: chain.filter { $0 != "()" && $0 != "as_view" }, from: from, line: call.line)) }
        }
        if last == "open", let mode = text(keyword("mode", arguments)) ?? plain.compactMap({ text($0) }).last(where: { $0.count < 4 }), mode.contains(/[wax+]/) { facts.writes.insert(function["attribute"]?.line ?? function.line) }
        let path = text(plain.first), second = plain.count > 1 ? plain[1] : nil
        if chain.count > 1 {
            if Self.reads.contains(last) || Self.writes.contains(last), variable != "()" {
                facts.queues.append(.init(variable: variable, isAttribute: chain.count > 2, isRead: Self.reads.contains(last), from: from, line: call.line))
            }
            switch last {
            case _ where Self.namedReads.contains(last): line(word(plain.first), isRead: true)
            case _ where Self.namedWrites.contains(last) && plain.count + (last == "produce" ? 1 : 0) > 1: line(word(plain.first), isRead: false)
            case "send" where made?.last?.hasSuffix("Producer") == true: line(word(plain.first), isRead: false)
            case "basic_publish": line(word(keyword("routing_key", arguments)), isRead: false)
            case "basic_consume", "basic_get": line(word(keyword("queue", arguments)), isRead: true)
            // The address often comes from outside. Its variable is all there is then.
            case "send_message" where keyword("QueueUrl", arguments) != nil: line(word(keyword("QueueUrl", arguments)), isRead: false)
            case "receive_message" where keyword("QueueUrl", arguments) != nil: line(word(keyword("QueueUrl", arguments)), isRead: true)
            case "delay", "apply_async", "send", "kiq", "send_with_options": facts.sends.append(.init(target: Array(chain.dropLast()), from: from, line: call.line))
            case "enqueue", "enqueue_in", "enqueue_at":
                if let job = plain.first(where: { self.chain($0) != nil && $0.type != "call" }).flatMap({ self.chain($0) }) { facts.sends.append(.init(target: job, queue: variable, from: from, line: call.line)) }
            case "add_argument":
                // Browsers take arguments with the same words.
                if made?.last == "ArgumentParser", let name = arguments.compactMap({ text($0) }).last { facts.arguments.append(name) }
            case "add_job": hand(.timer, last, nil, to: plain.first ?? keyword("func", arguments))
            case "do" where chain.contains(where: { $0 == "every" }): hand(.timer, last, nil, to: plain.first)
            case "add_url_rule": hand(.web, "", path, to: keyword("view_func", arguments) ?? (plain.count > 2 ? plain[2] : nil))
            case "add_api_route", "add_route", "add_websocket_route": hand(.web, "", path, to: keyword("endpoint", arguments) ?? second)
            case _ where last.hasPrefix("add_") && Self.methods.contains(String(last.dropFirst(4))): hand(.web, last.dropFirst(4).uppercased(), path, to: second)
            case _ where variable == "web" && Self.methods.contains(last) && second != nil: hand(.web, last.uppercased(), path, to: second)
            case "include_router", "register_blueprint":
                if let target = plain.first.flatMap({ self.chain($0) }) { facts.mounts.append(.init(target: target, prefix: text(keyword("prefix", arguments) ?? keyword("url_prefix", arguments)), replaces: last == "register_blueprint", on: variable)) }
            case "register" where made?.last?.hasSuffix("Router") == true:
                if let path, let second { facts.registered.append((variable, .init(pattern: path + "/", target: self.chain(second), lines: LineRange(start: call.line, end: call.endLine)))) }
            default: break
            }
        }
        if last == "KafkaConsumer" || last == "AIOKafkaConsumer" { line(word(plain.first), isRead: true) }
        if last == "Route" || last == "WebSocketRoute" { hand(.web, "", path, to: keyword("endpoint", arguments) ?? second) }
        if last == "CommandHandler" { hand(.message, "chat", path.map { "/" + $0 }, to: second) }
        if last == "MessageHandler" || last == "CallbackQueryHandler" { hand(.message, "chat", nil, to: second ?? plain.first) }
        if from == nil, ["path", "re_path", "url"].contains(last), arguments.count > 1, let pattern = path {
            var route = FileFacts.Route(pattern: pattern, lines: LineRange(start: call.line, end: call.endLine))
            if arguments[1].type == "call", arguments[1]["function"]?.text == "include" {
                let included = arguments[1]["arguments"]?.children.first
                route.included = (text(included) ?? included.flatMap { self.chain($0)?.joined(separator: ".") })?.split(separator: ".").map(String.init)
            } else {
                // `Home.as_view()`
                route.target = self.chain(arguments[1]).map { Array($0.prefix { $0 != "as_view" && $0 != "()" }) }
            }
            facts.routes.append(route)
        }
    }

    // MARK: Names

    /// `a.b().c` as a, b, (), c. Nil for anything that does not start with a name.
    private func chain(_ node: Syntax) -> [String]? {
        switch node.type {
        case "identifier": return [node.text]
        case "attribute":
            guard let object = node["object"], let name = node["attribute"]?.text else { return nil }
            return chain(object).map { $0 + [name] }
        case "call": return node["function"].flatMap(chain).map { $0 + ["()"] }
        case "parenthesized_expression": return node.children.count == 1 ? chain(node.children[0]) : nil
        default: return nil
        }
    }

    /// `Store` for `Store()`, and for `Store(...) or None`.
    private func madeBy(_ value: Syntax) -> [String]? {
        guard value.type == "call", let chain = chain(value), chain.last == "()" else { return nil }
        return chain.dropLast()
    }

    private mutating func use(_ node: Syntax, isCall: Bool, in from: Int?) {
        guard let chain = chain(node) else {
            // `rows[0].save()`: what is inside still counts.
            if node.type == "attribute" { visit(node["object"], in: from) } else { visit(node, in: from) }
            return
        }
        facts.uses.append(.init(chain: chain, isCall: isCall, line: node["attribute"]?.line ?? node.line, from: from))
        // `Store(path).save()` also calls `Store`.
        var inner: Syntax? = node
        while let part = inner {
            if part.type == "call" { return visit(part, in: from) }
            inner = part.type == "attribute" ? part["object"] : part.type == "parenthesized_expression" ? part.children.first : nil
        }
    }

    private mutating func bind(_ target: Syntax, to made: [String]?, value: Syntax? = nil, in from: Int?) {
        switch target.type {
        case "identifier":
            let name = target.text
            guard let from, shared[from]?.contains(name) != true else {
                facts.globals.insert(name)
                return Self.remember(name, made, in: &facts.instances)
            }
            if facts.declarations[from].isClass {
                add(Member(name: name, type: made.map(Self.written)), to: from, value: value)
                if name == "name", let text = text(value) { facts.spiderNames[from] = text }
                if name == "redis_key", let text = text(value) { facts.redisKeys[from] = text }
            } else {
                facts.declarations[from].locals.insert(name)
            }
            Self.remember(name, made, in: &facts.declarations[from].instances)
        case "attribute":
            guard let chain = chain(target), chain.count == 2, chain[0] == "self", let from, let owner = facts.owner(of: from) else { return visit(target["object"], in: from) }
            add(Member(name: chain[1], type: made.map(Self.written)), to: owner, value: nil)
            Self.remember(chain[1], made, in: &facts.declarations[owner].instances)
        case "subscript": visit(target, in: from)
        // `a, b = ...`, `*rest`
        default: target.children.forEach { bind($0, to: nil, in: from) }
        }
    }

    /// Two assignments of different classes: not known. A later `None` or a value that says nothing leaves what is known.
    private static func remember(_ name: String, _ made: [String]?, in instances: inout [String: [String]?]) {
        guard let made else { return }
        if let known = instances[name], known != made { instances[name] = .some(nil) } else { instances[name] = .some(made) }
    }

    private static func written(_ chain: [String]) -> String { chain.filter { $0 != "()" }.joined(separator: ".") }

    private mutating func add(_ member: Member, to type: Int, value: Syntax?) {
        var member = member
        if facts.declarations[type].isEnum, value != nil { (member.isCase, member.type) = (true, nil) }
        if member.name.hasPrefix("_") { member.isPrivate = true }
        if let known = facts.declarations[type].members.firstIndex(where: { $0.name == member.name }) {
            if facts.declarations[type].members[known].type == nil, member.isCase != true { facts.declarations[type].members[known].type = member.type }
        } else {
            facts.declarations[type].members.append(member)
        }
    }

    private mutating func read(_ node: Syntax) {
        func parts(_ name: Syntax) -> [String] { name.text.split(separator: ".").map { $0.trimmingCharacters(in: .whitespaces) } }
        let from = node.type == "import_from_statement" ? node["module_name"] : nil
        var module: [String] = [], level = 0
        if let from {
            let name = from.type == "relative_import" ? from.children.first { $0.type == "dotted_name" } : from
            module = name.map(parts) ?? []
            level = from.type == "relative_import" ? from.text.prefix { $0 == "." || $0 == " " }.count { $0 == "." } : 0
        }
        for child in node.children where child.start != from?.start {
            if child.type == "wildcard_import" {
                facts.imports.append(.init(name: nil, module: module, level: level, line: node.line))
                continue
            }
            guard let name = child.type == "aliased_import" ? child["name"] : child.type == "dotted_name" ? child : nil else { continue }
            let alias = child["alias"]?.text, named = parts(name)
            if from != nil {
                facts.imports.append(.init(name: alias ?? named[0], module: module, level: level, member: named[0], line: child.line))
            } else {
                facts.imports.append(.init(name: alias ?? named[0], module: alias == nil ? [named[0]] : named, loads: named, line: child.line))
            }
        }
    }
}

extension FileFacts.Declaration {
    var isEnum: Bool { bases.contains { ["Enum", "IntEnum", "StrEnum", "Flag", "TextChoices", "IntegerChoices"].contains($0.last) } }
}

extension FileFacts {
    /// The class whose method `index` is, or is inside of.
    func owner(of index: Int) -> Int? {
        var current = declarations[index].isClass ? index : declarations[index].parent
        while let found = current, !declarations[found].isClass { current = declarations[found].parent }
        return current
    }
}

/// A text alone as a statement: documentation.
func isDoc(_ statement: Syntax) -> Bool {
    statement.type == "expression_statement" && statement.children.count == 1 && statement.children[0].type == "string"
}
