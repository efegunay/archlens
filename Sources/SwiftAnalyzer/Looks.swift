import ArchLensCore
import SwiftSyntax

/// What a piece of code can be worth, as far as the text tells: enough to follow `.zoomIn` from a call to the title and icon it gets.
indirect enum Value {
    case text(String)
    /// `.zoomIn`, `Key.zoomIn`
    case member(type: String?, String)
    case name(String)
    /// `key.title`
    case property(Value, String)
    /// `symbol(key)`
    case call(String, [(label: String, value: Value)])
    /// `Item(title: "Add", icon: "plus")`
    case record([(label: String, value: Value)])
    /// The elements of a list, or the branches of a choice.
    case several([Value])
    /// A `switch`, by the names of its cases.
    case table(Value, [String: Value], otherwise: Value?)
}

/// A function or property with a value: `func symbol(_ key: Key) -> String { switch key { ... } }`.
struct Formula {
    /// The type it is in; nil for a free function.
    var type: String?
    var name: String
    var parameters: [(label: String, name: String, fallback: Value?)] = []
    var locals: [String: Value] = [:]
    var value: Value
}

/// Where a control is written and what can be seen on it.
struct Look {
    /// Only when the text is not written out.
    var title: Value?
    /// What VoiceOver says.
    var spoken: Value?
    var icon: Value?
    /// What its action passes on, such as `key` in `tap(key)`.
    var passes: [Value] = []
    /// The first function it runs.
    var runs: String?
    /// It has no words at all.
    var isBare = false
    /// Its words only show in some cases.
    var isRarelyNamed = false
    /// The text that is written out, such as "Selected" on a check mark, is not its name.
    var isMisnamed = false
    var place = Place()
}

struct Place {
    /// The title around it: of a `Section`, a menu or a group with a spoken name.
    var title: String?
    /// The function or property that builds this part of the screen.
    var builder: String?
    /// `ForEach(keys) { key in`, outermost first.
    var loops: [(name: String, values: Value)] = []
}

struct Control {
    var tap: Tap
    var look = Look()
}

/// `compactIconButton(.zoomIn)`, `KeyView(key: .stop)`.
struct HelperCall {
    var callee: String
    var arguments: [(label: String, value: Value)]
    var place: Place
    /// The declaration around it.
    var from: Int
}

extension Value {
    init?(_ expression: some ExprSyntaxProtocol) {
        let node = ExprSyntax(expression)
        if let text = node.as(StringLiteralExprSyntax.self) {
            self = .text(text.segments.map { $0.as(StringSegmentSyntax.self)?.content.text ?? "…" }.joined())
        } else if let name = node.as(DeclReferenceExprSyntax.self) {
            self = .name(name.baseName.text)
        } else if let member = node.as(MemberAccessExprSyntax.self) {
            let name = member.declName.baseName.text
            guard let base = member.base else { self = .member(type: nil, name); return }
            if let chain = FactCollector.chain(base), let last = chain.last, last.first?.isUppercase == true {
                self = .member(type: last, name)
            } else if base.trimmedDescription == "self" {
                self = .name(name)
            } else if let base = Value(base) {
                self = .property(base, name)
            } else { return nil }
        } else if let call = node.as(FunctionCallExprSyntax.self) {
            guard let value = Self.made(by: call) else { return nil }
            self = value
        } else if let list = node.as(ArrayExprSyntax.self) {
            self = .several(list.elements.compactMap { Value($0.expression) })
        } else if let parts = node.as(SequenceExprSyntax.self).map({ Array($0.elements) }) {
            let choices = parts.compactMap { $0.as(UnresolvedTernaryExprSyntax.self)?.thenExpression }
            let operators = parts.compactMap { $0.as(BinaryOperatorExprSyntax.self)?.operator.text }
            if !choices.isEmpty, let last = parts.last {
                self = .several((choices + [last]).compactMap { Value($0) })
            } else if !operators.isEmpty, operators.allSatisfy({ $0 == "??" || $0 == "+" }) {
                self = .several(parts.compactMap { Value($0) })
            } else { return nil }
        } else if let tuple = node.as(TupleExprSyntax.self), tuple.elements.count == 1, let only = Value(tuple.elements.first!.expression) {
            self = only
        } else if let inner = node.as(ForceUnwrapExprSyntax.self)?.expression ?? node.as(OptionalChainingExprSyntax.self)?.expression, let value = Value(inner) {
            self = value
        } else if let choice = node.as(IfExprSyntax.self) {
            var values = [Value(choice.body.statements)]
            switch choice.elseBody {
            case .codeBlock(let block): values.append(Value(block.statements))
            case .ifExpr(let next): values.append(Value(next))
            case nil: break
            }
            self = .several(values.compactMap { $0 })
        } else if let choice = node.as(SwitchExprSyntax.self), let subject = Value(choice.subject) {
            var cases: [String: Value] = [:], otherwise: Value?
            for case .switchCase(let entry) in choice.cases {
                let value = Value(entry.statements)
                switch entry.label {
                case .default: otherwise = value
                case .case(let label):
                    for item in label.caseItems { if let name = Self.caseName(item.pattern), let value { cases[name] = value } }
                }
            }
            self = .table(subject, cases, otherwise: otherwise)
        } else { return nil }
    }

    /// The value of a body: its last expression.
    init?(_ statements: CodeBlockItemListSyntax) {
        guard let last = statements.last?.item,
              let expression = last.as(ReturnStmtSyntax.self)?.expression ?? last.as(ExpressionStmtSyntax.self)?.expression ?? last.as(ExprSyntax.self),
              let value = Value(expression) else { return nil }
        self = value
    }

    private static func made(by call: FunctionCallExprSyntax) -> Value? {
        let arguments = call.arguments.compactMap { argument in Value(argument.expression).map { (label: argument.label?.text ?? "_", value: $0) } }
        if let member = call.calledExpression.as(MemberAccessExprSyntax.self), member.base?.trimmedDescription != "self" {
            let name = member.declName.baseName.text
            guard let base = member.base else { return name == "init" ? .record(arguments) : .member(type: nil, name) }
            if FactCollector.chain(base)?.last?.first?.isUppercase == true { return .record(arguments) }
            guard let value = Value(base) else { return nil }
            return ["filter", "sorted", "reversed", "prefix", "suffix", "dropFirst", "dropLast"].contains(name) ? value : .property(value, name)
        }
        guard let name = FactCollector.chain(call.calledExpression)?.last else { return nil }
        if ["String", "LocalizedStringKey", "LocalizedStringResource", "NSLocalizedString", "Text", "Array", "Image"].contains(name) {
            return (arguments.first { ["value", "defaultValue"].contains($0.label) } ?? arguments.first)?.value
        }
        return name.first?.isUppercase == true ? .record(arguments) : .call(name, arguments)
    }

    private static func caseName(_ pattern: PatternSyntax) -> String? {
        guard let expression = pattern.as(ExpressionPatternSyntax.self)?.expression ?? pattern.as(ValueBindingPatternSyntax.self)?.pattern.as(ExpressionPatternSyntax.self)?.expression else { return nil }
        let name = expression.as(FunctionCallExprSyntax.self)?.calledExpression ?? expression
        if let text = name.as(StringLiteralExprSyntax.self)?.representedLiteralValue { return text }
        return name.as(MemberAccessExprSyntax.self)?.declName.baseName.text
    }
}

/// The first text and the first icon of a label that have to be worked out.
final class LookFinder: SyntaxVisitor {
    var title: Value?, icon: Value?
    /// Shown only sometimes.
    private(set) var rareTitle: Value?
    private var depth = 0, missing = 0

    init() { super.init(viewMode: .sourceAccurate) }

    // An icon without another one for the other case, such as a check mark, does not stand for the button.
    override func visit(_ node: IfExprSyntax) -> SyntaxVisitorContinueKind { depth += 1; missing += node.elseBody == nil ? 1 : 0; return .visitChildren }
    override func visitPost(_ node: IfExprSyntax) { depth -= 1; missing -= node.elseBody == nil ? 1 : 0 }
    override func visit(_ node: SwitchExprSyntax) -> SyntaxVisitorContinueKind { depth += 1; return .visitChildren }
    override func visitPost(_ node: SwitchExprSyntax) { depth -= 1 }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let name = FactCollector.chain(node.calledExpression)?.last, ["Text", "Label"].contains(name), let first = node.arguments.first { found(title: Value(first.expression)) }
        return .visitChildren
    }

    override func visit(_ node: LabeledExprSyntax) -> SyntaxVisitorContinueKind {
        guard let label = node.label?.text else { return .visitChildren }
        if ["systemName", "systemImage", "systemSymbolName", "symbol", "icon"].contains(label), let value = Value(node.expression) {
            if missing == 0 { icon = icon ?? value }
        } else if ["title", "label", "text"].contains(label) { found(title: Value(node.expression)) }
        return .visitChildren
    }

    func found(title value: Value?) {
        guard let value else { return }
        if depth == 0 { title = title ?? value } else { rareTitle = rareTitle ?? value }
    }
}
