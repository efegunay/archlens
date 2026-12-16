import ArchLensCore
import Foundation
import SwiftSyntax

/// A web address, and the code that answers it. The rest of the address can be in another file.
struct Route {
    var address: String
    /// Empty for GET.
    var method: String
    /// `TodoController.list`; nil when the code is written in place.
    var handler: [String]?
    var lines: LineRange
}

/// A command of ArgumentParser or Vapor, before its parent is known.
struct CommandFacts {
    /// As written in the code; nil when the library makes it from the type's name.
    var name: String?
    var subcommands: [[String]] = []
    var options: [String] = []
    var help: String?
    /// Vapor gives it a name where it is registered.
    var isVapor = false
}

/// Web addresses of Vapor and Hummingbird, and commands of ArgumentParser and Vapor.
/// shortcut: an address made by a function (`SiteURL.faq.pathComponents`) is shown as written; run the project to know more.
final class ServerFinder: SyntaxVisitor {
    private(set) var routes: [(route: Route, at: AbsolutePosition)] = []
    /// `app.grouped("api").register(collection: TodoController())`: everything in the type is under `/api`.
    private(set) var mounts: [(type: [String], prefix: String)] = []
    private(set) var commands: [(command: CommandFacts, at: AbsolutePosition)] = []
    /// `app.asyncCommands.use(Analyze.Command(), as: "analyze")`
    private(set) var names: [(type: [String], name: String)] = []
    private let lines: (Syntax) -> LineRange
    private let servesWeb: Bool

    static func matters(_ imports: Set<String>) -> Bool { servesWeb(imports) || imports.contains("ArgumentParser") || imports.contains("ConsoleKit") }
    private static func servesWeb(_ imports: Set<String>) -> Bool { imports.contains { $0 == "Vapor" || $0.hasPrefix("Hummingbird") || $0 == "VaporToOpenAPI" } }

    init(imports: Set<String>, lines: @escaping (Syntax) -> LineRange) {
        (self.lines, servesWeb) = (lines, Self.servesWeb(imports))
        super.init(viewMode: .sourceAccurate)
    }

    // MARK: Addresses

    private static let methods: Set<String> = ["get", "post", "put", "patch", "delete", "head"]
    private static let builders: Set<String> = ["Get", "Post", "Put", "Patch", "Delete", "Head"]

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let member = node.calledExpression.as(MemberAccessExprSyntax.self), name = member?.declName.baseName.text ?? node.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text ?? ""
        func argument(_ label: String) -> ExprSyntax? { node.arguments.first { $0.label?.text == label }?.expression }

        if let member, name == "use", let type = node.arguments.first.flatMap({ Self.made($0.expression) }), let written = argument("as").flatMap(Self.text),
           member.base?.trimmedDescription.lowercased().hasSuffix("commands") == true { names.append((type, written)) }
        guard servesWeb else { return .visitChildren }

        if member == nil, Self.builders.contains(name) {
            add(node, name.uppercased(), Self.around(node), argument("handler"))
        } else if let base = member?.base, Self.methods.contains(name) || ["on", "webSocket", "ws"].contains(name), let prefix = prefix(base) {
            let method = name == "on" ? node.arguments.first?.expression.as(MemberAccessExprSyntax.self)?.declName.baseName.text : Self.methods.contains(name) ? name : "get"
            if let method { add(node, method.uppercased(), prefix, argument("use")) }
        } else if name == "register", let type = argument("collection").flatMap(Self.made), let prefix = member?.base.flatMap(prefix) {
            mounts.append((type, prefix))
        } else if name == "addRoutes", let made = node.arguments.first?.expression.as(MemberAccessExprSyntax.self)?.base.flatMap(Self.made) ?? node.arguments.first.flatMap({ Self.made($0.expression) }), let prefix = member?.base.flatMap(prefix) {
            mounts.append((made, prefix + (argument("atPath").flatMap(Self.text).map { "/" + $0 } ?? "")))
        } else if let type = member?.base.flatMap(Self.made), let prefix = argument("to").flatMap(prefix) {
            mounts.append((type, prefix))
        }
        return .visitChildren
    }

    private func add(_ node: FunctionCallExprSyntax, _ method: String, _ prefix: String, _ handler: ExprSyntax?) {
        guard let code = handler.map(Syntax.init) ?? node.trailingClosure.map({ $0.statements.isEmpty ? Syntax($0) : Syntax($0.statements) }) else { return }
        // Where it is called, so that each call of a chain has its own place.
        routes.append((Route(address: prefix + Self.path(node.arguments, all: true), method: method == "GET" ? "" : method,
                             handler: handler.flatMap { FactCollector.chain($0) }, lines: lines(code)), node.positionAfterSkippingLeadingTrivia))
    }

    /// The address that a router or group stands for; nil when nothing says that it is one.
    private func prefix(_ expression: ExprSyntax) -> String? {
        if let call = expression.as(FunctionCallExprSyntax.self), let member = call.calledExpression.as(MemberAccessExprSyntax.self) {
            let base = member.base.flatMap(prefix)
            return ["group", "grouped"].contains(member.declName.baseName.text) ? base.map { $0 + Self.path(call.arguments, all: false) } : base
        }
        if let made = Self.made(expression)?.last { return ["Router", "RouteCollection", "BasicRouter"].contains(made) ? "" : nil }
        guard let name = FactCollector.chain(expression)?.last else { return nil }
        if let known = given(name, from: Syntax(expression)) { return known }
        return name.contains(/^(app|application|api)$|[rR]out(e|er|es)$|[gG]roup$/) ? "" : nil
    }

    /// Looks for what `name` is, from the innermost block out: `let todos = routes.grouped("todos")`, `routes.group("todos") { todos in … }`.
    private func given(_ name: String, from use: Syntax) -> String? {
        var current = use
        while let up = current.parent {
            defer { current = up }
            if let closure = up.as(ClosureExprSyntax.self) {
                let parameters: [String] = switch closure.signature?.parameterClause {
                case .simpleInput(let list): list.map(\.name.text)
                case .parameterClause(let clause): clause.parameters.map { ($0.secondName ?? $0.firstName).text }
                case nil: ["$0"]
                }
                guard parameters.contains(name) else { continue }
                return closure.parent?.as(FunctionCallExprSyntax.self).flatMap { prefix(ExprSyntax($0)) }
            }
            for item in up.as(CodeBlockItemListSyntax.self) ?? [] where item.position < use.position {
                for binding in item.item.as(VariableDeclSyntax.self)?.bindings ?? [] where binding.pattern.trimmedDescription == name {
                    // `let app = app.grouped("x")` is not itself.
                    if let value = binding.initializer?.value, !(value.position <= use.position && use.position < value.endPosition), let found = prefix(value) { return found }
                }
            }
        }
        return nil
    }

    /// `RouteGroup("api") { Get("users") { … } }`
    private static func around(_ node: FunctionCallExprSyntax) -> String {
        var current = Syntax(node), found = ""
        while let up = current.parent {
            if let group = up.as(FunctionCallExprSyntax.self), ["RouteGroup", "Group"].contains(group.calledExpression.trimmedDescription) { found = path(group.arguments, all: false) + found }
            current = up
        }
        return found
    }

    /// `"users", ":id"` is `/users/:id`. `all`: also the parts that only the code knows, as written.
    private static func path(_ arguments: LabeledExprListSyntax, all: Bool) -> String {
        arguments.filter { [nil, "path"].contains($0.label?.text) }.compactMap { argument -> String? in
            if let text = text(argument.expression) { return text.split(separator: "/").map { "/" + $0 }.joined() }
            if let call = argument.expression.as(FunctionCallExprSyntax.self), let kind = call.calledExpression.as(MemberAccessExprSyntax.self), kind.base == nil, let inside = call.arguments.first.flatMap({ text($0.expression) }) {
                return kind.declName.baseName.text == "parameter" ? "/:\(inside)" : "/\(inside)"
            }
            if let kind = argument.expression.as(MemberAccessExprSyntax.self), kind.base == nil { return ["anything": "/*", "catchall": "/**"][kind.declName.baseName.text] }
            return all ? "‹\(argument.expression.trimmedDescription.replacing(/\.pathComponents$|\s+/, with: ""))›" : nil
        }.joined()
    }

    private static func text(_ expression: ExprSyntax) -> String? {
        expression.as(StringLiteralExprSyntax.self).map { $0.segments.map { $0.as(StringSegmentSyntax.self)?.content.text ?? "…" }.joined() }
    }

    /// `TodoController` in `TodoController(store: store)`.
    private static func made(_ expression: ExprSyntax) -> [String]? {
        expression.as(FunctionCallExprSyntax.self).flatMap { FactCollector.chain($0.calledExpression) }.flatMap { $0.last?.first?.isUppercase == true ? $0 : nil }
    }

    // MARK: Commands

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { read(node); return .visitChildren }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { read(node); return .visitChildren }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { read(node); return .visitChildren }

    private func read(_ type: some DeclGroupSyntax) {
        let inherited = Set(type.inheritanceClause?.inheritedTypes.compactMap { $0.type.trimmedDescription.split(separator: ".").last.map(String.init) } ?? [])
        var command = CommandFacts(isVapor: !inherited.isDisjoint(with: ["Command", "AsyncCommand"]))
        guard command.isVapor || !inherited.isDisjoint(with: ["ParsableCommand", "AsyncParsableCommand"]) else { return }
        for member in type.memberBlock.members {
            guard let variable = member.decl.as(VariableDeclSyntax.self), let binding = variable.bindings.first else { continue }
            let name = binding.pattern.trimmedDescription
            for case .attribute(let attribute) in variable.attributes where ["Option", "Flag"].contains(attribute.attributeName.trimmedDescription) {
                let own = attribute.trimmedDescription.firstMatch(of: /customLong\("([^"]+)"/).map { String($0.1) }
                command.options.append("--" + (own ?? Self.dashed(name.replacing("`", with: ""))))
            }
            if name == "help" || name == "configuration" {
                let finder = TextFinder(viewMode: .sourceAccurate)
                finder.walk(binding)
                (command.name, command.subcommands) = (finder.texts["commandName"], finder.subcommands)
                command.help = finder.texts["abstract"] ?? (name == "help" ? finder.first : nil)
            }
        }
        commands.append((command, type.positionAfterSkippingLeadingTrivia))
    }

    /// `AddUser` is `add-user`, as ArgumentParser does it.
    static func dashed(_ name: String) -> String {
        name.replacing(/([a-z0-9])([A-Z])/) { "\($0.1)-\($0.2)" }.replacing(/([A-Z])([A-Z][a-z])/) { "\($0.1)-\($0.2)" }.lowercased()
    }

    private final class TextFinder: SyntaxVisitor {
        var texts: [String: String] = [:], first: String?, subcommands: [[String]] = []

        override func visit(_ node: LabeledExprSyntax) -> SyntaxVisitorContinueKind {
            if let label = node.label?.text, let text = text(node.expression) { texts[label] = text }
            if node.label?.text == "subcommands" {
                for item in node.expression.as(ArrayExprSyntax.self)?.elements ?? [] { FactCollector.chain(item.expression).map { subcommands.append($0.last == "self" ? Array($0.dropLast()) : $0) } }
            }
            return .visitChildren
        }
        override func visit(_ node: StringLiteralExprSyntax) -> SyntaxVisitorContinueKind {
            if first == nil { first = text(ExprSyntax(node)) }
            return .skipChildren
        }
        private func text(_ expression: ExprSyntax) -> String? {
            let text = ServerFinder.text(expression)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return text?.isEmpty == false ? text : nil
        }
    }
}
