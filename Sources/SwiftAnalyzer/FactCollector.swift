import ArchLensCore
import SwiftParser
import SwiftSyntax

/// Reads one file's syntax tree into `FileFacts`.
final class FactCollector: SyntaxVisitor {
    private var facts: FileFacts
    private let converter: SourceLocationConverter
    /// Indexes of the declarations around the current node.
    private var stack: [Int] = []
    /// Per enclosing function: parameters and local functions, which hide methods of the same name.
    private var shadowed: [Set<String>] = []
    /// Nodes already recorded through their parent.
    private var handled: Set<SyntaxIdentifier> = []
    /// System types of variables and parameters, by name.
    private var valueTypes: [String: String] = [:]

    private static let stateWrappers: Set<String> = [
        "State", "StateObject", "ObservedObject", "Environment", "EnvironmentObject", "Bindable",
        "Binding", "AppStorage", "SceneStorage", "FocusState", "GestureState",
    ]
    private static let observedWrappers: Set<String> = [
        "State", "Binding", "AppStorage", "SceneStorage", "FocusState", "GestureState", "Published",
    ]
    private static let gestures: Set<String> = ["onTapGesture", "onLongPressGesture", "onEnded", "onSubmit", "refreshable"]
    private static let mutations: Set<String> = [
        "toggle", "append", "insert", "remove", "removeAll", "removeFirst", "removeLast", "removeValue", "updateValue",
        "formUnion", "subtract", "merge", "sort", "swapAt",
    ]
    private static let presentingModifiers: Set<String> = [
        "sheet", "fullScreenCover", "popover", "navigationDestination",
    ]
    /// Scenes are where the screen flow starts.
    private static let presentingTypes: Set<String> = [
        "NavigationLink", "WindowGroup", "Window", "Settings", "MenuBarExtra",
    ]

    static func collect(path: String, source: String) -> FileFacts {
        // The default limit in debug builds is 20, which silently cuts deep SwiftUI bodies.
        var parser = Parser(source, maximumNestingLevel: 256)
        let tree = SourceFileSyntax.parse(from: &parser)
        let collector = FactCollector(path: path, tree: tree)
        collector.walk(tree)
        collector.findEffects()
        return collector.facts
    }

    private init(path: String, tree: SourceFileSyntax) {
        converter = SourceLocationConverter(fileName: path, tree: tree)
        facts = FileFacts(path: path)
        facts.hasErrors = tree.hasError
        facts.lineCount = converter.location(for: tree.endPosition).line
        super.init(viewMode: .sourceAccurate)
    }

    // MARK: Declarations

    override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
        if let module = node.path.first?.name.text { facts.imports.insert(module) }
        return .skipChildren
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { open(node, "struct") }
    override func visitPost(_ node: StructDeclSyntax) { stack.removeLast() }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { open(node, "class") }
    override func visitPost(_ node: ClassDeclSyntax) { stack.removeLast() }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { open(node, "enum") }
    override func visitPost(_ node: EnumDeclSyntax) { stack.removeLast() }
    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind { open(node, "actor") }
    override func visitPost(_ node: ActorDeclSyntax) { stack.removeLast() }
    override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind { open(node, "protocol") }
    override func visitPost(_ node: ProtocolDeclSyntax) { stack.removeLast() }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        handled.insert(node.extendedType.id)
        let name = Self.chain(node.extendedType)?.joined(separator: ".") ?? node.extendedType.trimmedDescription
        let last = node.extendedType.as(MemberTypeSyntax.self).map { Syntax($0.name) } ?? Syntax(node.extendedType)
        return openType(node, kind: .extension, keyword: "extension", name: name, at: last)
    }
    override func visitPost(_ node: ExtensionDeclSyntax) { stack.removeLast() }

    private func open(_ node: some DeclGroupSyntax & NamedDeclSyntax, _ keyword: String) -> SyntaxVisitorContinueKind {
        openType(node, kind: .type, keyword: keyword, name: node.name.text, at: Syntax(node.name))
    }

    private func openType(_ node: some DeclGroupSyntax, kind: Declaration.Kind, keyword: String,
                          name: String, at nameNode: Syntax) -> SyntaxVisitorContinueKind {
        let inherited = node.inheritanceClause?.inheritedTypes.map(\.type) ?? []
        push(Declaration(kind: kind, keyword: keyword, name: name, scope: scope, parent: stack.last,
                         lines: lines(of: node), namePosition: start(of: nameNode), start: start(of: node),
                         end: end(of: node), isPrivate: Self.isPrivate(node.modifiers),
                         inherited: inherited.compactMap { Self.chain($0) },
                         inheritedTexts: inherited.map(\.trimmedDescription), doc: Self.doc(node)))
        return .visitChildren
    }

    /// Recorded on the declaration, not as references.
    override func visit(_ node: InheritanceClauseSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        openFunction(node, keyword: "func", base: node.name.text, at: Syntax(node.name),
                     parameters: node.signature.parameterClause,
                     body: node.body, modifiers: node.modifiers)
    }
    override func visitPost(_ node: FunctionDeclSyntax) { closeFunction(Syntax(node)) }

    override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        openFunction(node, keyword: "init", base: "init", at: Syntax(node.initKeyword),
                     parameters: node.signature.parameterClause,
                     body: node.body, modifiers: node.modifiers)
    }
    override func visitPost(_ node: InitializerDeclSyntax) { closeFunction(Syntax(node)) }

    private func openFunction(_ node: some SyntaxProtocol, keyword: String, base: String, at nameNode: Syntax,
                              parameters: FunctionParameterClauseSyntax, body: CodeBlockSyntax?,
                              modifiers: DeclModifierListSyntax) -> SyntaxVisitorContinueKind {
        // A function inside a function is part of it, not a node.
        guard !isLocal else { return .visitChildren }
        let labels = parameters.parameters.map(\.firstName.text)
        let locals = LocalCallables(viewMode: .sourceAccurate)
        if let body { locals.walk(body) }
        shadowed.append(locals.names.union(parameters.parameters.map { ($0.secondName ?? $0.firstName).text }))
        handled.insert(node.id)
        push(Declaration(kind: .function, keyword: keyword, name: "\(base)(\(labels.map { $0 + ":" }.joined()))",
                         scope: scope, parent: stack.last, lines: lines(of: node),
                         namePosition: start(of: nameNode), start: start(of: node), end: end(of: node),
                         isPrivate: Self.isPrivate(modifiers), doc: Self.doc(node), labels: labels))
        return .visitChildren
    }

    private func closeFunction(_ node: Syntax) {
        guard handled.contains(node.id) else { return }
        stack.removeLast()
        shadowed.removeLast()
    }

    private var isLocal: Bool { stack.last.map { facts.declarations[$0].kind == .function } ?? false }

    private func push(_ declaration: Declaration) {
        facts.declarations.append(declaration)
        stack.append(facts.declarations.count - 1)
    }

    // MARK: State

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        guard let owner = stack.last, !isLocal else { return .visitChildren }
        recordObserved(node, in: owner)
        for case .attribute(let attribute) in node.attributes {
            guard let wrapper = Self.chain(attribute.attributeName)?.last,
                  Self.stateWrappers.contains(wrapper) else { continue }
            for binding in node.bindings {
                let name = binding.pattern.trimmedDescription
                var written = binding.typeAnnotation?.type.trimmedDescription
                var chain = binding.typeAnnotation.flatMap { Self.chain(Self.unwrapped($0.type)) }
                if written == nil {
                    // `= Model()`, or `@Environment(Model.self)`.
                    if let call = binding.initializer?.value.as(FunctionCallExprSyntax.self) {
                        chain = Self.chain(call.calledExpression)
                    } else if case .argumentList(let arguments)? = attribute.arguments,
                              let access = arguments.first?.expression.as(MemberAccessExprSyntax.self),
                              access.declName.baseName.tokenKind == .keyword(.self) {
                        chain = access.base.flatMap { Self.chain($0) }
                    }
                    if chain?.last?.first?.isUppercase != true { chain = nil }
                    written = chain?.joined(separator: ".")
                }
                facts.declarations[owner].state.append(StateProperty(name: name, wrapper: wrapper, type: written))
                if let chain { record(.ownsState(detail: "@\(wrapper) \(name)"), chain, at: binding) }
            }
        }
        return .visitChildren
    }

    private func recordObserved(_ node: VariableDeclSyntax, in owner: Int) {
        let wrappers = node.attributes.compactMap { $0.as(AttributeSyntax.self).flatMap { Self.chain($0.attributeName)?.last } }
        let observable = node.parent?.parent?.parent?.parent?.as(ClassDeclSyntax.self)?.attributes.contains {
            $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "Observable"
        } == true
        guard node.bindingSpecifier.tokenKind == .keyword(.var),
              wrappers.contains(where: Self.observedWrappers.contains) || observable && !wrappers.contains("ObservationIgnored") else { return }
        for binding in node.bindings {
            // Computed properties store nothing; `didSet` ones do.
            if case .getter? = binding.accessorBlock?.accessors { continue }
            if case .accessors(let list)? = binding.accessorBlock?.accessors,
               list.contains(where: { $0.accessorSpecifier.tokenKind == .keyword(.get) }) { continue }
            if let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier {
                facts.declarations[owner].observed.append((name.text, start(of: name)))
            }
        }
    }

    override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
        var type = node.typeAnnotation.flatMap { Self.chain(Self.unwrapped($0.type)) }
        if type == nil, let value = node.initializer?.value {
            // `Process()`, `URLSession.shared`.
            type = value.as(FunctionCallExprSyntax.self).flatMap { Self.chain($0.calledExpression) } ?? Self.chain(value)?.prefix(1).map { $0 }
        }
        if type == nil, let variable = node.parent?.parent?.as(VariableDeclSyntax.self) {
            // `@Environment(Model.self) var model`.
            for case .attribute(let attribute) in variable.attributes {
                guard case .argumentList(let arguments)? = attribute.arguments,
                      let access = arguments.first?.expression.as(MemberAccessExprSyntax.self),
                      access.declName.baseName.tokenKind == .keyword(.self) else { continue }
                type = access.base.flatMap { Self.chain($0) }
            }
        }
        record(type, of: node.pattern.trimmedDescription)
        return .visitChildren
    }

    override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind {
        record(Self.chain(Self.unwrapped(node.type)), of: (node.secondName ?? node.firstName).text)
        return .visitChildren
    }

    private func record(_ type: [String]?, of name: String) {
        guard let type, type.last?.first?.isUppercase == true else { return }
        if let owner = stack.last { facts.declarations[owner].values[name] = type }
        if let last = type.last, SystemCalls.isSystemType(last) { valueTypes[name] = last }
    }

    // MARK: Effects

    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let parts = Array(node.elements)
        for (index, part) in parts.enumerated().dropFirst() {
            let operation = part.as(BinaryOperatorExprSyntax.self)?.operator.text
            guard part.is(AssignmentExprSyntax.self) || ["+=", "-=", "*=", "/="].contains(operation) else { continue }
            recordAssignment(to: parts[index - 1], at: node)
        }
        return .visitChildren
    }

    private func recordAssignment(to target: ExprSyntax, at node: some SyntaxProtocol) {
        guard let owner = stack.last, let name = Self.root(target) else { return }
        facts.declarations[owner].assigned.append((name, start(of: node).line))
    }

    /// `x` in `x`, `self.x`, `x.y[0]` and `x?.y`.
    private static func root(_ expression: ExprSyntax) -> String? {
        if let name = expression.as(DeclReferenceExprSyntax.self) { return name.baseName.text }
        if let member = expression.as(MemberAccessExprSyntax.self), let base = member.base {
            return root(base).map { $0 == "self" ? member.declName.baseName.text : $0 }
        }
        if let item = expression.as(SubscriptCallExprSyntax.self) { return root(item.calledExpression) }
        if let optional = expression.as(OptionalChainingExprSyntax.self) { return root(optional.expression) }
        if let forced = expression.as(ForceUnwrapExprSyntax.self) { return root(forced.expression) }
        return nil
    }

    /// After the walk: a variable's type can be written below its use.
    private func findEffects() {
        for use in facts.uses {
            guard case .call(let labels) = use.kind, let owner = use.from, let method = use.chain.last else { continue }
            let name = "\(method)(\(labels.map { $0 + ":" }.joined()))"
            let effect: Effect?
            if use.chain.count == 1 {
                let reads = ["Data", "String"].contains(method)
                effect = SystemCalls.effect(type: reads ? method : nil, name: reads ? "init" + name.dropFirst(method.count) : name,
                                            line: use.line, source: .syntax)
            } else if method == "write", ["to", "toFile"].contains(labels.first) {
                effect = Effect(kind: .fileWrite, what: name, line: use.line, source: .syntax)
            } else {
                let first = use.chain[0]
                effect = (SystemCalls.isSystemType(first) ? first : valueTypes[first])
                    .flatMap { SystemCalls.effect(type: $0, name: name, line: use.line, source: .syntax) }
            }
            if let effect { facts.declarations[owner].effects.append(effect) }
        }
    }

    // MARK: Uses

    override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
        if !handled.contains(node.id) { record(.reference, [node.name.text], at: node) }
        return .visitChildren
    }

    override func visit(_ node: MemberTypeSyntax) -> SyntaxVisitorContinueKind {
        guard let chain = Self.chain(node) else { return .visitChildren }
        if !handled.contains(node.id) { record(.reference, chain, at: node) }
        if let generics = node.genericArgumentClause { walk(generics) }
        return .skipChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let callee = node.calledExpression
        if let member = callee.as(MemberAccessExprSyntax.self), let base = member.base,
           Self.mutations.contains(member.declName.baseName.text) { recordAssignment(to: base, at: node) }
        if let chain = Self.chain(callee) {
            let isShadowed = chain.count == 1 && callee.is(DeclReferenceExprSyntax.self)
                && shadowed.contains { $0.contains(chain[0]) }
            if !isShadowed { record(.call(labels: node.arguments.map { $0.label?.text ?? "_" }), chain, at: node) }
            // The generic arguments of `Foo<Bar>()` are still visited.
            handled.insert((callee.as(GenericSpecializationExprSyntax.self)?.expression ?? callee).id)
            if chain.count == 1, Self.presentingTypes.contains(chain[0]) { recordNavigation(node, via: chain[0]) }
        } else if let member = callee.as(MemberAccessExprSyntax.self), let made = member.base?.as(FunctionCallExprSyntax.self),
                  let type = Self.chain(made.calledExpression), type.last?.first?.isUppercase == true {
            // `Store().save()`
            record(.callOnNew(labels: node.arguments.map { $0.label?.text ?? "_" }), type + [member.declName.baseName.text], at: node)
        }
        if let member = callee.as(MemberAccessExprSyntax.self),
           Self.presentingModifiers.contains(member.declName.baseName.text) {
            recordNavigation(node, via: member.declName.baseName.text)
        }
        recordTap(node)
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        if handled.contains(node.id) { return .skipChildren }
        guard let chain = Self.chain(node) else {
            handled.insert(node.declName.id)
            return .visitChildren
        }
        record(.reference, chain, at: node)
        return .skipChildren
    }

    override func visit(_ node: KeyPathPropertyComponentSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        if !handled.contains(node.id) { record(.reference, [node.baseName.text], at: node) }
        return .skipChildren
    }

    private func recordTap(_ call: FunctionCallExprSyntax) {
        guard let owner = stack.last else { return }
        var action: Syntax?, label: [Syntax] = []
        let name = call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text ?? ""
        let written = call.arguments.first { $0.label?.text == "action" }
        // Buttons, and the project's own views that take an `action`.
        if name == "Button" || written != nil && name.first?.isUppercase == true && facts.imports.contains("SwiftUI") {
            action = written.map { Syntax($0.expression) } ?? call.trailingClosure.map(Syntax.init)
            label = call.arguments.filter { $0.label?.text != "action" }.map { Syntax($0) }
                + call.additionalTrailingClosures.filter { $0.label.text == "label" }.map { Syntax($0) }
            if written != nil, let closure = call.trailingClosure { label.append(Syntax(closure)) }
        } else if let method = call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text, Self.gestures.contains(method) {
            action = call.trailingClosure.map(Syntax.init) ?? call.arguments.first { $0.label?.text == "perform" }.map { Syntax($0.expression) }
        }
        guard let action else { return }
        let titles = TitleFinder(viewMode: .sourceAccurate)
        for part in label { titles.walk(part) }
        facts.declarations[owner].taps.append(Tap(title: titles.title ?? Self.spokenLabel(call), lines: lines(of: action)))
    }

    /// `Button { } label: { icon }.accessibilityLabel("Add Page")`
    private static func spokenLabel(_ call: FunctionCallExprSyntax) -> String? {
        var view = call
        while let member = view.parent?.as(MemberAccessExprSyntax.self), let modifier = member.parent?.as(FunctionCallExprSyntax.self) {
            if member.declName.baseName.text == "accessibilityLabel" {
                let titles = TitleFinder(viewMode: .sourceAccurate)
                titles.walk(modifier.arguments)
                return titles.title
            }
            view = modifier
        }
        return nil
    }

    private func recordNavigation(_ call: FunctionCallExprSyntax, via: String) {
        let finder = ConstructorFinder(viewMode: .sourceAccurate)
        if let destination = call.arguments.first(where: { $0.label?.text == "destination" }) {
            finder.walk(destination)    // The trailing closure is the label here.
        } else {
            for argument in call.arguments where argument.label?.text == "content" { finder.walk(argument) }
            if let closure = call.trailingClosure { finder.walk(closure) }
            for closure in call.additionalTrailingClosures where closure.label.text != "label" { finder.walk(closure) }
        }
        for (chain, node) in finder.found { record(.navigates(via: via), chain, at: node) }
    }

    private func record(_ kind: Use.Kind, _ chain: [String], at node: some SyntaxProtocol) {
        facts.uses.append(Use(kind: kind, chain: chain, from: stack.last, scope: scope,
                              line: converter.location(for: node.positionAfterSkippingLeadingTrivia).line))
    }

    // MARK: Helpers

    private var scope: [String] { stack.last.map { facts.declarations[$0].innerScope } ?? [] }

    private func lines(of node: some SyntaxProtocol) -> LineRange {
        LineRange(start: start(of: node).line, end: end(of: node).line)
    }

    private func start(of node: some SyntaxProtocol) -> Position {
        let location = converter.location(for: node.positionAfterSkippingLeadingTrivia)
        return Position(line: location.line, column: location.column)
    }

    private func end(of node: some SyntaxProtocol) -> Position {
        let location = converter.location(for: node.endPositionBeforeTrailingTrivia)
        return Position(line: location.line, column: location.column)
    }

    private static func doc(_ node: some SyntaxProtocol) -> String? {
        var lines: [String] = []
        for case .docLineComment(let line) in node.leadingTrivia {
            let text = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
            if text.isEmpty { break }
            lines.append(text)
        }
        let text = lines.joined(separator: " ")
        guard !text.isEmpty else { return nil }
        return text.range(of: ". ").map { String(text[..<$0.lowerBound]) + "." } ?? text
    }

    private static func isPrivate(_ modifiers: DeclModifierListSyntax) -> Bool {
        modifiers.contains { $0.detail == nil && ["private", "fileprivate"].contains($0.name.text) }
    }

    private static func unwrapped(_ type: TypeSyntax) -> TypeSyntax {
        if let optional = type.as(OptionalTypeSyntax.self) { return unwrapped(optional.wrappedType) }
        if let array = type.as(ArrayTypeSyntax.self) { return unwrapped(array.element) }
        return type
    }

    private static func chain(_ type: some TypeSyntaxProtocol) -> [String]? {
        if let name = type.as(IdentifierTypeSyntax.self) { return [name.name.text] }
        if let member = type.as(MemberTypeSyntax.self) { return chain(member.baseType).map { $0 + [member.name.text] } }
        if let attributed = type.as(AttributedTypeSyntax.self) { return chain(attributed.baseType) }
        return nil
    }

    /// `a.b.c` and `a?.b!.c` as names; nil when the expression is anything else. `self.` is dropped.
    static func chain(_ expression: some ExprSyntaxProtocol) -> [String]? {
        if let name = expression.as(DeclReferenceExprSyntax.self) { return [name.baseName.text] }
        if let generic = expression.as(GenericSpecializationExprSyntax.self) { return chain(generic.expression) }
        if let optional = expression.as(OptionalChainingExprSyntax.self) { return chain(optional.expression) }
        if let forced = expression.as(ForceUnwrapExprSyntax.self) { return chain(forced.expression) }
        if let member = expression.as(MemberAccessExprSyntax.self), let base = member.base {
            return chain(base).map { ($0 == ["self"] ? [] : $0) + [member.declName.baseName.text] }
        }
        return nil
    }
}

/// Names in a function body that can be called and are not methods: local functions and closures.
private final class LocalCallables: SyntaxVisitor {
    var names: Set<String> = []

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        names.insert(node.name.text)
        return .visitChildren
    }

    override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
        if node.initializer?.value.is(ClosureExprSyntax.self) == true { names.insert(node.pattern.trimmedDescription) }
        return .visitChildren
    }
}

/// The first text in a button's label. Symbol names (`systemImage: "gear"`) are not text.
private final class TitleFinder: SyntaxVisitor {
    var title: String?

    override func visit(_ node: LabeledExprSyntax) -> SyntaxVisitorContinueKind {
        if title == nil, node.label == nil, let text = node.expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue,
           // `plus`, `chevron.up`: an icon, not a text.
           text.contains(where: { !($0.isLowercase || $0.isNumber || $0 == ".") }) {
            title = text
        }
        return title == nil ? .visitChildren : .skipChildren
    }
}

/// Every `Name(...)` call that can be a type, at any depth: the linker keeps the ones that are screens.
private final class ConstructorFinder: SyntaxVisitor {
    var found: [(chain: [String], node: FunctionCallExprSyntax)] = []

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let chain = FactCollector.chain(node.calledExpression), chain.last?.first?.isUppercase == true {
            found.append((chain, node))
        }
        return .visitChildren
    }
}
