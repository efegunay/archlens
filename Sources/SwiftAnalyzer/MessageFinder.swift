import ArchLensCore
import SwiftSyntax

/// A case of an enum that is made and handed on: `.send(data)` in `return [.send(data)]`.
struct GivenCase {
    var name: String
    /// `Output` in `Output.send(data)`.
    var type: [String]?
    /// The call it is an argument of: `onEvent` in `onEvent(.ready)`.
    var callee: [String]?
    /// `phase = .ready`: it stays here, nobody is given it.
    var isKept: Bool
    var at: Position
}

/// A `switch` that answers the cases of an enum.
struct AnsweredCases {
    struct Case {
        var name: String
        var at: Position
        var lines: LineRange
    }

    /// Every case that is named, also the ones it leaves to someone else.
    var names: Set<String>
    var cases: [Case]
    /// The parameter that is asked about; nil when it is something else.
    var parameter: String?
    var at: Position
}

/// `encode(message)` and `decode(Message.self, from: data)`: where a value leaves the program or comes in.
struct Coded {
    var isDecoded: Bool
    /// The type, or the variable that holds it, when it is written there.
    var type: [String]?
    /// `WireCoding.decode`
    var callee: [String]?
    var at: Position
}

/// What code hands to other code without calling it: cases of enums, and values that are coded.
final class MessageFinder: SyntaxVisitor {
    private(set) var given: [GivenCase] = []
    private(set) var answered: [AnsweredCases] = []
    private(set) var coded: [Coded] = []
    /// `"run/claude.sock"`: the name of a Unix socket, and whether the text is a script (`#!`) that talks to it.
    private(set) var sockets: [(name: String, isScript: Bool, at: Position)] = []
    private let converter: SourceLocationConverter

    init(_ converter: SourceLocationConverter) {
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: SwitchExprSyntax) -> SyntaxVisitorContinueKind {
        var cases: [AnsweredCases.Case] = [], names: Set<String> = []
        for case .switchCase(let each) in node.cases {
            // `case .send, .close: break` leaves them to someone else.
            guard case .case(let label) = each.label else { continue }
            let isLeft = each.statements.allSatisfy { $0.item.is(BreakStmtSyntax.self) }
            for item in label.caseItems {
                guard let name = Self.name(item.pattern) else { continue }
                names.insert(name.text)
                if !isLeft { cases.append(.init(name: name.text, at: position(name), lines: lines(each.statements))) }
            }
        }
        if !cases.isEmpty { answered.append(AnsweredCases(names: names, cases: cases, parameter: Self.parameter(node.subject), at: position(node))) }
        return .visitChildren
    }

    /// `.send(let data)`, `let .send(data)`, `Output.send`, `.ready?`
    private static func name(_ pattern: PatternSyntax) -> TokenSyntax? {
        if let binding = pattern.as(ValueBindingPatternSyntax.self) { return name(binding.pattern) }
        guard var value = pattern.as(ExpressionPatternSyntax.self)?.expression else { return nil }
        if let optional = value.as(OptionalChainingExprSyntax.self) { value = optional.expression }
        if let call = value.as(FunctionCallExprSyntax.self) { value = call.calledExpression }
        return value.as(MemberAccessExprSyntax.self)?.declName.baseName
    }

    /// The parameter behind `subject`, also when a loop goes through it: `for output in outputs { switch output { … } }`.
    private static func parameter(_ subject: ExprSyntax) -> String? {
        guard var name = subject.as(DeclReferenceExprSyntax.self)?.baseName.text else { return nil }
        var current = subject.parent
        while let up = current {
            if let loop = up.as(ForStmtSyntax.self), loop.pattern.trimmedDescription == name {
                guard let list = loop.sequence.as(DeclReferenceExprSyntax.self)?.baseName.text else { return nil }
                name = list
            }
            if let function = up.as(FunctionDeclSyntax.self) {
                return function.signature.parameterClause.parameters.contains { ($0.secondName ?? $0.firstName).text == name } && answers(function) ? name : nil
            }
            // `client.onEvent = { event in switch event { … } }`
            if let closure = up.as(ClosureExprSyntax.self), closure.parent?.parent?.as(SequenceExprSyntax.self)?.elements.contains(where: { $0.is(AssignmentExprSyntax.self) }) == true {
                let names: [String] = switch closure.signature?.parameterClause {
                case .simpleInput(let list): list.map(\.name.text)
                case .parameterClause(let clause): clause.parameters.map { ($0.secondName ?? $0.firstName).text }
                case nil: ["$0"]
                }
                if names.contains(name) { return name }
            }
            if up.is(AccessorBlockSyntax.self) || up.is(InitializerDeclSyntax.self) { return nil }
            current = up.parent
        }
        return nil
    }

    /// It does something with the value. One that returns text or a color only translates it.
    private static func answers(_ function: FunctionDeclSyntax) -> Bool {
        function.signature.returnClause.map { ["Void", "()", "Bool"].contains($0.type.trimmedDescription) } ?? true
    }

    private static func isKept(_ value: ExprSyntax) -> Bool {
        var current = value.parent
        while let up = current {
            if up.is(InitializerClauseSyntax.self) { return true }
            if let sequence = up.as(SequenceExprSyntax.self), sequence.elements.contains(where: { $0.is(AssignmentExprSyntax.self) }) { return true }
            guard up.is(SequenceExprSyntax.self) || up.is(ExprListSyntax.self) || up.is(UnresolvedTernaryExprSyntax.self) else { return false }
            current = up.parent
        }
        return false
    }

    // What a `case` asks for is not made there.
    override func visit(_ node: SwitchCaseLabelSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: MatchingPatternConditionSyntax) -> SyntaxVisitorContinueKind {
        walk(node.initializer)
        return .skipChildren
    }
    override func visit(_ node: CatchClauseSyntax) -> SyntaxVisitorContinueKind {
        walk(node.body)
        return .skipChildren
    }

    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        // `state == .ready` only asks.
        node.elements.contains { ["==", "!=", "~="].contains($0.as(BinaryOperatorExprSyntax.self)?.operator.text) } ? .skipChildren : .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        let type = node.base.flatMap { FactCollector.chain($0) }
        guard node.base == nil || type?.last?.first?.isUppercase == true, node.declName.baseName.tokenKind != .keyword(.self), node.declName.baseName.tokenKind != .keyword(.`init`) else { return .visitChildren }
        // `.small.padding()`: a value that is used here, not handed on.
        if node.parent?.is(MemberAccessExprSyntax.self) == true { return .visitChildren }
        var made = ExprSyntax(node)
        if let call = node.parent?.as(FunctionCallExprSyntax.self), call.calledExpression.id == made.id { made = ExprSyntax(call) }
        let callee = made.parent?.as(LabeledExprSyntax.self)?.parent?.parent?.as(FunctionCallExprSyntax.self).flatMap { FactCollector.chain($0.calledExpression) }
        given.append(GivenCase(name: node.declName.baseName.text, type: type, callee: callee, isKept: Self.isKept(made), at: position(node.declName.baseName)))
        return .visitChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let name = node.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
        if let name, ["encode", "decode"].contains(name), let first = node.arguments.first, !node.arguments.contains(where: { $0.label?.text == "forKey" }) {
            let value = first.expression.as(FunctionCallExprSyntax.self)?.calledExpression ?? first.expression
            var type = FactCollector.chain(value)
            if type?.last == "self" { type?.removeLast() }
            coded.append(Coded(isDecoded: name == "decode", type: type, callee: FactCollector.chain(node.calledExpression), at: position(node)))
        }
        return .visitChildren
    }

    override func visit(_ node: StringLiteralExprSyntax) -> SyntaxVisitorContinueKind {
        let text = node.segments.compactMap { $0.as(StringSegmentSyntax.self)?.content.text }.joined()
        for match in text.matches(of: #/[A-Za-z0-9_-]+\.sock\b/#) { sockets.append((String(match.output), text.hasPrefix("#!"), position(node))) }
        return .skipChildren
    }

    private func position(_ node: some SyntaxProtocol) -> Position {
        let found = converter.location(for: node.positionAfterSkippingLeadingTrivia)
        return Position(line: found.line, column: found.column)
    }
    private func lines(_ node: some SyntaxProtocol) -> LineRange {
        LineRange(start: position(node).line, end: converter.location(for: node.endPositionBeforeTrailingTrivia).line)
    }
}
