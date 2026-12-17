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
    /// The file names sections of a document: there "(6.4, K7)" is one too, elsewhere it is a value.
    private let citesSections: Bool
    /// Buttons whose whole action is a name, with their owner.
    private var passes: [(owner: Int, name: String, lines: LineRange)] = []

    private let texts: ProjectTexts
    /// By enum, then case.
    private var rawValues: [String: [String: Value]] = [:]

    private static let stateWrappers: Set<String> = [
        "State", "StateObject", "ObservedObject", "Environment", "EnvironmentObject", "Bindable",
        "Binding", "AppStorage", "SceneStorage", "FocusState", "GestureState",
    ]
    private static let observedWrappers: Set<String> = [
        "State", "Binding", "AppStorage", "SceneStorage", "FocusState", "GestureState", "Published",
    ]
    /// What they do is in the `set:` of their `Binding`, if they have one.
    private static let controls: Set<String> = ["Toggle", "Slider", "Picker", "Stepper", "TextField", "SecureField", "DatePicker", "ColorPicker"]
    private static let gestures: Set<String> = ["onTapGesture", "onLongPressGesture", "onEnded", "onSubmit", "refreshable"]
    private static let mutations: Set<String> = [
        "toggle", "append", "insert", "remove", "removeAll", "removeFirst", "removeLast", "removeValue", "updateValue",
        "formUnion", "subtract", "merge", "sort", "swapAt",
    ]
    private static let presentingModifiers: Set<String> = [
        "sheet", "fullScreenCover", "popover", "navigationDestination",
    ]
    /// Scenes are where the screen flow starts; hosting views put a screen in an AppKit or UIKit window.
    private static let presentingTypes: Set<String> = [
        "NavigationLink", "WindowGroup", "Window", "Settings", "MenuBarExtra", "Tab",
        "NSHostingView", "NSHostingController", "UIHostingController",
    ]

    /// UIKit controls that run a closure.
    private static let closureActions: Set<String> = ["UIAction", "UIAlertAction", "UIContextualAction"]
    /// UIKit and AppKit calls that show the screen given first.
    private static let presentingMethods: Set<String> = [
        "present", "pushViewController", "show", "showDetailViewController", "presentAsSheet", "presentAsModalWindow", "addChild",
    ]

    static func collect(path: String, source: String, texts: ProjectTexts = ProjectTexts()) -> FileFacts {
        // The default limit in debug builds is 20, which silently cuts deep SwiftUI bodies.
        var parser = Parser(source, maximumNestingLevel: 256)
        let tree = SourceFileSyntax.parse(from: &parser)
        let collector = FactCollector(path: path, tree: tree, texts: texts)
        collector.walk(tree)
        collector.findEffects()
        collector.findButtonClosures()
        collector.findEvents(tree)
        collector.findServer(tree)
        collector.findLoose(tree)
        for (type, cases) in collector.rawValues {
            collector.facts.formulas.append(Formula(type: type, name: "rawValue", value: .table(.name("self"), cases, otherwise: nil)))
        }
        return collector.facts
    }

    private init(path: String, tree: SourceFileSyntax, texts: ProjectTexts) {
        self.texts = texts
        converter = SourceLocationConverter(fileName: path, tree: tree)
        facts = FileFacts(path: path)
        facts.hasErrors = tree.hasError
        citesSections = tree.description.contains(/\.md \d/)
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
                         inheritedTexts: inherited.map(\.trimmedDescription),
                         isEntry: node.attributes.contains {
                             ["main", "NSApplicationMain", "UIApplicationMain"].contains($0.as(AttributeSyntax.self)?.attributeName.trimmedDescription)
                         }, doc: doc(node)))
        return .visitChildren
    }

    /// Recorded on the declaration, not as references.
    override func visit(_ node: InheritanceClauseSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        let isAction = !isLocal && node.attributes.contains { $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "IBAction" }
        let isRow = !isLocal && node.body.map { Self.picksRow(node, $0) } == true
        let next = openFunction(node, keyword: "func", base: node.name.text, at: Syntax(node.name),
                                parameters: node.signature.parameterClause,
                                body: node.body, modifiers: node.modifiers)
        if isAction, let owner = stack.last {
            // A name shared by several controls says more than any one of them.
            let titles = texts.actions[node.name.text] ?? [], title = titles.count == 1 ? titles.first : nil
            facts.declarations[owner].controls.append(Control(tap: Tap(title: title, lines: lines(of: node),
                                                                          hint: title == nil ? .init(trigger: "IBAction", icon: nil, action: node.name.text + "()") : nil)))
        }
        if isRow, let owner = stack.last { facts.declarations[owner].controls.append(Control(tap: Tap(title: "A row in the list", lines: lines(of: node)))) }
        return next
    }

    /// UIKit and AppKit tell the list's delegate which row was picked.
    private static func picksRow(_ node: FunctionDeclSyntax, _ body: CodeBlockSyntax) -> Bool {
        let labels = node.signature.parameterClause.parameters.map(\.firstName.text)
        guard labels.contains("didSelectRowAt") || labels.contains("didSelectItemAt") || ["tableViewSelectionDidChange", "outlineViewSelectionDidChange"].contains(node.name.text) else { return false }
        return body.statements.contains { !$0.trimmedDescription.contains("deselectRow(") && !$0.trimmedDescription.hasPrefix("super.") }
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
                         isPrivate: Self.isPrivate(modifiers), doc: doc(node), labels: labels))
        facts.declarations[stack.last!].parameters = parameters.parameters.map { ($0.firstName.text, ($0.secondName ?? $0.firstName).text, $0.defaultValue.flatMap { Value($0.value) }) }
        if let result = node.as(FunctionDeclSyntax.self)?.signature.returnClause?.type { facts.declarations[stack.last!].result = Self.chain(Self.unwrapped(result)) }
        if let body, keyword == "func", let function = node.as(FunctionDeclSyntax.self), let result = function.signature.returnClause?.type, !result.is(SomeOrAnyTypeSyntax.self), let value = Value(body.statements) {
            facts.formulas.append(Formula(type: scope.last, name: base, parameters: facts.declarations[stack.last!].parameters, locals: Self.locals(body.statements), value: value))
        }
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
        recordMembers(node, in: owner)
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
        } == true || node.parent?.parent?.parent?.parent?.as(StructDeclSyntax.self)?.attributes.contains { $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "ObservableState" } == true
        guard node.bindingSpecifier.tokenKind == .keyword(.var),
              wrappers.contains(where: Self.observedWrappers.contains) || observable && !wrappers.contains("ObservationIgnored") else { return }
        for binding in node.bindings {
            if Self.isComputed(binding) { continue }
            if let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier {
                facts.declarations[owner].observed.append((name.text, start(of: name)))
            }
        }
    }

    /// Computed properties store nothing; `didSet` ones do.
    private static func isComputed(_ binding: PatternBindingSyntax) -> Bool {
        switch binding.accessorBlock?.accessors {
        case .getter: true
        case .accessors(let list): list.contains { $0.accessorSpecifier.tokenKind == .keyword(.get) }
        case nil: false
        }
    }

    private func recordMembers(_ node: VariableDeclSyntax, in owner: Int) {
        guard !node.modifiers.contains(where: { ["static", "class"].contains($0.name.text) }) else { return }
        for binding in node.bindings where !Self.isComputed(binding) {
            guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { continue }
            let type = binding.typeAnnotation?.type.trimmedDescription.replacing(/\s+/, with: " ") ?? binding.initializer.flatMap { Self.type(of: $0.value) }
            facts.declarations[owner].members.append(Member(name: name, type: type, isPrivate: Self.isPrivate(node.modifiers) ? true : nil))
        }
    }

    /// The type a first value shows by itself.
    private static func type(of value: ExprSyntax) -> String? {
        if value.is(BooleanLiteralExprSyntax.self) { return "Bool" }
        if value.is(StringLiteralExprSyntax.self) { return "String" }
        if value.is(IntegerLiteralExprSyntax.self) { return "Int" }
        if value.is(FloatLiteralExprSyntax.self) { return "Double" }
        guard let made = value.as(FunctionCallExprSyntax.self)?.calledExpression else { return nil }
        if made.is(ArrayExprSyntax.self) || made.is(DictionaryExprSyntax.self) { return made.trimmedDescription }
        return chain(made).flatMap { $0.last?.first?.isUppercase == true ? $0.joined(separator: ".") : nil }
    }

    override func visit(_ node: EnumCaseDeclSyntax) -> SyntaxVisitorContinueKind {
        if let owner = stack.last, !isLocal {
            facts.declarations[owner].members += node.elements.map { Member(name: $0.name.text, isCase: true) }
            facts.declarations[owner].cases += node.elements.map { ($0.name.text, start(of: $0.name)) }
            if node.elements.contains(where: { $0.parameterClause != nil }) { facts.declarations[owner].carriesValues = true }
            for element in node.elements {
                if let raw = element.rawValue.flatMap({ Value($0.value) }) {
                    rawValues[facts.declarations[owner].baseName, default: [:]][element.name.text] = raw
                }
            }
        }
        return .visitChildren
    }

    override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
        var type = node.typeAnnotation.flatMap { Self.store($0.type) ?? Self.chain(Self.unwrapped($0.type)) }
        if type == nil, var value = node.initializer?.value {
            // `try! NWListener(using: .tcp)`, `try await connect()!`.
            while let inside = value.as(TryExprSyntax.self)?.expression ?? value.as(AwaitExprSyntax.self)?.expression ?? value.as(ForceUnwrapExprSyntax.self)?.expression { value = inside }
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
        let name = node.pattern.trimmedDescription
        record(type, of: name)
        recordFormula(node, name)
        if let owner = stack.last, !isLocal, let type = node.typeAnnotation?.type, Self.isAction(type) {
            facts.declarations[owner].closures[name] = name
        }
        if let owner = stack.last, !isLocal, let type = node.typeAnnotation?.type, Self.isFunction(type) { facts.declarations[owner].closureProperties.insert(name) }
        return .visitChildren
    }

    override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind {
        let name = (node.secondName ?? node.firstName).text
        record(Self.chain(Self.unwrapped(node.type)), of: name)
        if let owner = stack.last, Self.isAction(node.type) { facts.declarations[owner].closures[name] = node.firstName.text }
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
        // `storyboard.instantiateInitialViewController() as! PlacesViewController`
        for (index, part) in parts.enumerated().dropFirst() where part.is(UnresolvedAsExprSyntax.self) && index + 1 < parts.count {
            guard parts[index - 1].trimmedDescription.contains("nstantiate"), let type = parts[index + 1].as(TypeExprSyntax.self).flatMap({ Self.chain($0.type) }) else { continue }
            record(.navigates(via: Self.makes), type, at: node)
        }
        return .visitChildren
    }

    private func recordAssignment(to target: ExprSyntax, at node: some SyntaxProtocol) {
        guard let owner = stack.last, let name = Self.root(target) else { return }
        facts.declarations[owner].assigned.append((name, start(of: node).line))
        // A reducer changes the state that its screen shows.
        if name == "state", let changed = Self.chain(target)?.dropFirst().first, reducerCase(around: Syntax(node)) != nil || isReduce(around: Syntax(node)) {
            facts.declarations[owner].libraryEffects.append(Effect(kind: .state, what: (scope + ["State", changed]).joined(separator: "."), line: start(of: node).line, source: .syntax))
        }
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
            guard case .call(let labels) = use.kind, let method = use.chain.last else { continue }
            let name = "\(method)(\(labels.map { $0 + ":" }.joined()))"
            let effect: Effect?
            if use.chain.count == 1 {
                let makes = SystemCalls.isSystemType(method)
                effect = SystemCalls.effect(type: makes ? method : nil, name: makes ? "init" + name.dropFirst(method.count) : name,
                                            line: use.line, source: .syntax)
            } else if method == "write", ["to", "toFile"].contains(labels.first) {
                effect = Effect(kind: .fileWrite, what: name, line: use.line, source: .syntax)
            } else {
                let first = use.chain[0]
                effect = (SystemCalls.isSystemType(first) ? first : valueTypes[first])
                    .flatMap { SystemCalls.effect(type: $0, name: name, line: use.line, source: .syntax) }
            }
            if let effect { if let owner = use.from { facts.declarations[owner].effects.append(effect) } else { facts.looseEffects.append(effect) } }
        }
    }

    // MARK: The Composable Architecture

    /// `StoreOf<Settings>` holds a `Settings.State`.
    private static func store(_ type: TypeSyntax) -> [String]? {
        guard let written = unwrapped(type).as(IdentifierTypeSyntax.self), ["Store", "StoreOf", "ViewStore", "ViewStoreOf"].contains(written.name.text),
              case .type(let first)? = written.genericArgumentClause?.arguments.first?.argument, let chain = chain(first) else { return nil }
        return written.name.text.hasSuffix("Of") ? chain + ["State"] : chain
    }

    /// Inside `Reduce { state, action in … }` or `func reduce(into:action:)`.
    private func isReduce(around node: Syntax) -> Bool {
        var current = node.parent
        while let up = current, !up.is(MemberBlockSyntax.self) {
            if let call = up.as(FunctionCallExprSyntax.self), call.calledExpression.trimmedDescription.prefix(while: { $0 != "<" }) == "Reduce" { return true }
            if let function = up.as(FunctionDeclSyntax.self) { return function.name.text == "reduce" && function.signature.parameterClause.parameters.first?.firstName.text == "into" }
            current = up.parent
        }
        return false
    }

    private func reducerCase(around node: Syntax) -> SwitchCaseSyntax? {
        var current: Syntax? = node
        while let up = current, !up.is(MemberBlockSyntax.self) {
            if let found = up.as(SwitchCaseSyntax.self), handled.contains(found.id) { return found }
            current = up.parent
        }
        return nil
    }

    /// Each case of a reducer runs by itself when its action is sent: it is a function in all but name.
    override func visit(_ node: SwitchCaseSyntax) -> SyntaxVisitorContinueKind {
        guard case .case(let label) = node.label, let choice = node.parent?.parent?.as(SwitchExprSyntax.self), choice.subject.trimmedDescription == "action",
              isReduce(around: Syntax(node)), reducerCase(around: Syntax(node)) == nil else { return .visitChildren }
        let answers = label.caseItems.compactMap { Self.action($0.pattern) }.filter { !$0.isEmpty }
        guard let first = answers.first else { return .visitChildren }
        shadowed.append([])
        handled.insert(node.id)
        push(Declaration(kind: .function, keyword: "case", name: first.joined(separator: " "), scope: scope, parent: stack.last, lines: lines(of: node),
                         namePosition: start(of: label), start: start(of: node), end: end(of: node), isPrivate: false))
        facts.declarations[stack.last!].answers = answers
        return .visitChildren
    }
    override func visitPost(_ node: SwitchCaseSyntax) { closeFunction(Syntax(node)) }

    /// `case let .alert(.presented(.openTapped))` is `alert`, `presented`, `openTapped`.
    private static func action(_ pattern: PatternSyntax) -> [String]? {
        if let binding = pattern.as(ValueBindingPatternSyntax.self) { return action(binding.pattern) }
        return pattern.as(ExpressionPatternSyntax.self).flatMap { action($0.expression) }
    }
    private static func action(_ value: ExprSyntax) -> [String]? {
        if let member = value.as(MemberAccessExprSyntax.self), member.base == nil { return [member.declName.baseName.text] }
        guard let call = value.as(FunctionCallExprSyntax.self), let member = call.calledExpression.as(MemberAccessExprSyntax.self), member.base == nil else { return nil }
        return [member.declName.baseName.text] + (call.arguments.first.flatMap { action($0.expression) } ?? [])
    }

    private func recordSend(_ call: FunctionCallExprSyntax) {
        let member = call.calledExpression.as(MemberAccessExprSyntax.self), name = member?.declName.baseName.text ?? call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text
        guard name == "send", let action = call.arguments.first.flatMap({ Self.action($0.expression) }) else { return }
        guard let base = member?.base else { return record(.sends(action: action), ["send"], at: call) }
        if let receiver = Self.chain(base) { record(.sends(action: action), receiver, at: call) }
    }

    // MARK: Uses

    /// How a screen opens is not known, only that its controller is made here.
    static let makes = "makes"

    private func recordMade(_ call: FunctionCallExprSyntax, _ name: String) {
        guard ["instantiate", "make", "resolve", "load", "create"].contains(where: name.hasPrefix) else { return }
        for argument in call.arguments {
            // `Storyboard.Settings.instantiate(SettingsViewController.self)`, `instantiateViewController(withIdentifier: "Settings")`
            if let type = Self.chain(argument.expression), type.count > 1, type.last == "self" { record(.navigates(via: Self.makes), Array(type.dropLast()), at: call) } else if let id = argument.expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue, name.hasPrefix("instantiate"), let type = texts.scenes[id] {
                record(.navigates(via: Self.makes), [type], at: call)
            }
        }
    }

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
        if let first = node.arguments.first?.expression, let method = callee.as(MemberAccessExprSyntax.self)?.declName.baseName.text ?? Self.chain(callee)?.last,
           Self.presentingMethods.contains(method) {
            let finder = ConstructorFinder(viewMode: .sourceAccurate)
            finder.walk(first)
            for (chain, made) in finder.found { record(.navigates(via: method), chain, at: made) }
            // `let editor = Editor(); present(editor, animated: true)`
            if let name = Self.chain(first), name.count == 1, let owner = stack.last, let type = facts.declarations[owner].values[name[0]] {
                record(.navigates(via: method), type, at: node)
            }
        }
        recordTap(node)
        recordSend(node)
        recordMade(node, callee.as(MemberAccessExprSyntax.self)?.declName.baseName.text ?? Self.chain(callee)?.last ?? "")
        if let effect = LibraryCalls.effect(node, imports: facts.imports, line: start(of: node).line) {
            if let owner = stack.last { facts.declarations[owner].libraryEffects.append(effect) } else { facts.looseEffects.append(effect) }
        }
        if let name = Self.chain(callee), name.count == 1, let owner = stack.last, !node.arguments.isEmpty {
            facts.helperCalls.append(HelperCall(callee: name[0], arguments: Self.arguments(node), place: place(of: node), from: owner))
        }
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
        let name = Self.chain(call.calledExpression)?.last ?? ""
        if recordSelector(call, name, in: owner) { return }
        let plain = call.calledExpression.is(DeclReferenceExprSyntax.self)
        let written = call.arguments.first { $0.label?.text == "action" }
        let labels = call.additionalTrailingClosures.filter { $0.label.text == "label" }.map { Syntax($0) }
        // Buttons, and the project's own views that take an `action`.
        if plain, name == "Button" || written != nil && name.first?.isUppercase == true && facts.imports.contains("SwiftUI") {
            action = written.map { Syntax($0.expression) } ?? call.trailingClosure.map(Syntax.init)
            label = call.arguments.filter { $0.label?.text != "action" }.map { Syntax($0) } + labels
            if written != nil, let closure = call.trailingClosure {
                // `AppField(action: key.action) { pick($0) }`: a label gets no value, so here `action` is data and the closure runs.
                if name != "Button", closure.signature != nil || closure.statements.tokens(viewMode: .sourceAccurate).contains(where: { $0.text == "$0" }) {
                    action = Syntax(closure)
                } else {
                    label.append(Syntax(closure))
                }
            }
            if let action, let passed = Self.passedClosure(action) { passes.append((owner, passed, lines(of: action))) }
        } else if plain, Self.closureActions.contains(name) {
            action = call.trailingClosure.map(Syntax.init) ?? call.arguments.first { $0.label?.text == "handler" }.map { Syntax($0.expression) }
            label = call.arguments.filter { $0.label?.text != "handler" }.map { Syntax($0) }
        } else if plain, Self.controls.contains(name) {
            let binding = call.arguments.lazy.compactMap { $0.expression.as(FunctionCallExprSyntax.self) }
                .first { Self.chain($0.calledExpression) == ["Binding"] }
            action = binding?.arguments.first { $0.label?.text == "set" }.map { Syntax($0.expression) }
                ?? binding?.additionalTrailingClosures.first { $0.label.text == "set" }.map { Syntax($0.closure) }
            label = call.arguments.filter { $0.label == nil }.map { Syntax($0) } + labels
            // A picker's first closure holds its options.
            if name != "Picker", let closure = call.trailingClosure { label.append(Syntax(closure)) }
        } else if let method = call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text, Self.gestures.contains(method) {
            action = call.trailingClosure.map(Syntax.init) ?? call.arguments.first { $0.label?.text == "perform" }.map { Syntax($0.expression) }
        } else if call.trailingClosure != nil || call.arguments.contains(where: { $0.label != nil }), !name.isEmpty {
            let closures = call.arguments.filter { $0.label != nil }.map { Syntax($0.expression) }
                + call.additionalTrailingClosures.map { Syntax($0.closure) } + [call.trailingClosure.map(Syntax.init)].compactMap { $0 }
            facts.declarations[owner].handlers.append(Handler(
                callee: name, title: title(of: call, in: call.arguments.map { Syntax($0) }),
                arguments: Dictionary(call.arguments.compactMap { argument in argument.label.map { ($0.text, lines(of: argument.expression)) } }
                                      + call.additionalTrailingClosures.map { ($0.label.text, lines(of: $0.closure)) },
                                      uniquingKeysWith: { first, _ in first }),
                trailing: call.trailingClosure.map { lines(of: $0) },
                hints: Dictionary(closures.map { (lines(of: $0), Self.hint(name, icon: call.arguments.map { Syntax($0) }, action: $0)) },
                                  uniquingKeysWith: { _, last in last }),
                look: look(of: call, label: call.arguments.map { Syntax($0) }, action: call.trailingClosure.map { Syntax($0) }),
                passed: Dictionary(call.arguments.compactMap { argument in argument.label.flatMap { label in Self.chain(argument.expression).map { (label.text, $0) } } }, uniquingKeysWith: { first, _ in first })))
        }
        guard let action else { return }
        if let passed = action.as(DeclReferenceExprSyntax.self) { record(.passed, [passed.baseName.text], at: passed) }
        let look = look(of: call, label: label, action: action), title = look.isMisnamed ? nil : title(of: call, in: label)
        // `Text("a").onTapGesture`: the chain is not only names.
        let trigger = call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text ?? name
        facts.declarations[owner].controls.append(Control(tap: Tap(title: title, lines: lines(of: action),
                                                                   hint: title == nil ? Self.hint(trigger, icon: label, action: action) : nil),
                                                          look: look))
    }

    /// `UIBarButtonItem(…, action: #selector(save))`, `saveButton.addTarget(self, action: #selector(save), for: .touchUpInside)`
    private func recordSelector(_ call: FunctionCallExprSyntax, _ name: String, in owner: Int) -> Bool {
        guard let argument = call.arguments.first(where: { $0.label?.text == "action" }),
              let macro = argument.expression.as(MacroExpansionExprSyntax.self), macro.macroName.text == "selector",
              let selected = macro.arguments.first?.expression, let function = Self.chain(selected)?.last else { return false }
        record(.passed, [function], at: macro)
        let label = call.arguments.filter { $0.id != argument.id }.map { Syntax($0) }
        var title = title(of: call, in: label)
        // `barButtonSystemItem: .done`
        if title == nil, let item = call.arguments.first(where: { $0.label?.text == "barButtonSystemItem" })?.expression.as(MemberAccessExprSyntax.self) {
            title = Words.thing(item.declName.baseName.text)
        }
        var look = look(of: call, label: label, action: nil)
        look.runs = function
        facts.declarations[owner].controls.append(Control(tap: Tap(title: title, lines: lines(of: macro),
                                                                   hint: title == nil ? .init(trigger: "selector", icon: Self.hint("", icon: label, action: Syntax(macro)).icon, action: function + "()") : nil), look: look))
        return true
    }

    private static func hint(_ trigger: String, icon label: [Syntax], action: Syntax) -> Tap.Hint {
        let icon = IconFinder(viewMode: .sourceAccurate), first = ActionFinder(viewMode: .sourceAccurate)
        for part in label { icon.walk(part) }
        first.walk(action)
        let passed = action.as(ExprSyntax.self).flatMap { $0.is(ClosureExprSyntax.self) ? nil : chain($0) }
        return Tap.Hint(trigger: trigger, icon: icon.name, action: first.call ?? first.assignment ?? passed.map { $0.joined(separator: ".") + "()" })
    }

    /// `x` in `action: x` and `{ x() }`.
    private static func passedClosure(_ action: Syntax) -> String? {
        if let name = action.as(DeclReferenceExprSyntax.self) { return name.baseName.text }
        guard let body = action.as(ClosureExprSyntax.self)?.statements, body.count == 1,
              let call = body.first?.item.as(FunctionCallExprSyntax.self), call.arguments.isEmpty,
              let chain = chain(call.calledExpression), chain.count == 1 else { return nil }
        return chain[0]
    }

    /// After the walk, as a property can be written below its use. A button that only runs the closure
    /// it was given belongs to whoever gave it.
    private func findButtonClosures() {
        for (owner, name, lines) in passes {
            var place: Int? = owner
            while let current = place, facts.declarations[current].closures[name] == nil { place = facts.declarations[current].parent }
            guard let place, let label = facts.declarations[place].closures[name] else { continue }
            let title = facts.declarations[owner].taps.first { $0.lines == lines }?.title
            if !facts.declarations[place].buttonClosures.contains(where: { $0.label == label }) {
                facts.declarations[place].buttonClosures.append((label, title))
            }
            facts.declarations[owner].controls.removeAll { $0.tap.lines == lines }
        }
    }

    private func findEvents(_ tree: SourceFileSyntax) {
        let finder = EventFinder(converter)
        finder.walk(tree)
        /// Declarations are in source order, so the last one around a place is the innermost.
        func owner(_ at: Position) -> Int? { facts.declarations.lastIndex { $0.start <= at && at < $0.end } }
        for (trigger, at) in finder.triggers { if let owner = owner(at) { facts.declarations[owner].triggers.append(trigger) } }
        for (trigger, name) in finder.selected {
            guard let owner = facts.declarations.firstIndex(where: { $0.kind == .function && $0.baseName == name }) else { continue }
            var trigger = trigger
            trigger.lines = facts.declarations[owner].lines
            facts.declarations[owner].triggers.append(trigger)
        }
        for (branch, at) in finder.branches { if let owner = owner(at) { facts.declarations[owner].branches.append(branch) } }
        for (callback, at) in finder.callbacks { if let owner = owner(at) { facts.declarations[owner].callbacks.append(callback) } }
        let messages = MessageFinder(converter)
        messages.walk(tree)
        facts.given = messages.given.compactMap { found in owner(found.at).map { (found, $0) } }
        facts.answered = messages.answered.compactMap { found in owner(found.at).map { (found, $0) } }
        facts.coded = messages.coded.compactMap { found in owner(found.at).map { (found, $0) } }
        facts.sockets = messages.sockets.compactMap { found in owner(found.at).map { (found.name, found.isScript, $0) } }
        for index in facts.declarations.indices { facts.declarations[index].isDrawing = finder.drawing.contains(facts.declarations[index].start) }
    }

    private func findServer(_ tree: SourceFileSyntax) {
        guard ServerFinder.matters(facts.imports) else { return }
        let finder = ServerFinder(imports: facts.imports) { self.lines(of: $0) }
        finder.walk(tree)
        func owner(_ at: AbsolutePosition) -> Int? {
            let location = converter.location(for: at), at = Position(line: location.line, column: location.column)
            return facts.declarations.lastIndex { $0.start <= at && at < $0.end }
        }
        facts.routes = finder.routes.map { ($0.route, owner($0.at)) }
        facts.mounts = finder.mounts
        facts.commands = finder.commands.compactMap { found in owner(found.at).map { (found.command, $0) } }
        facts.commandNames = finder.names
    }

    /// `main.swift`, and scripts that start with `#!`.
    private func findLoose(_ tree: SourceFileSyntax) {
        guard facts.path == "main.swift" || facts.path.hasSuffix("/main.swift") || tree.shebang != nil else { return }
        let code = tree.statements.filter { !$0.item.is(DeclSyntax.self) || $0.item.is(VariableDeclSyntax.self) }
        // `Tool.main()`: the command is a start of its own.
        guard let first = code.first, let last = code.last, code.contains(where: { !$0.item.is(VariableDeclSyntax.self) }),
              !code.contains(where: { $0.trimmedDescription.contains(/\w\.main\((nil)?\)$/) }) else { return }
        facts.loose = LineRange(start: lines(of: first).start, end: lines(of: last).end)
    }

    private func title(of call: FunctionCallExprSyntax, in label: [Syntax]) -> String? {
        let titles = TitleFinder(texts.strings)
        for part in label { titles.walk(part) }
        return titles.title ?? spokenLabel(call)
    }

    /// `Button { } label: { icon }.accessibilityLabel("Add Page")`
    private func spokenLabel(_ call: FunctionCallExprSyntax) -> String? {
        var view = call
        while let member = view.parent?.as(MemberAccessExprSyntax.self), let modifier = member.parent?.as(FunctionCallExprSyntax.self) {
            if member.declName.baseName.text == "accessibilityLabel" {
                let titles = TitleFinder(texts.strings)
                titles.walk(modifier.arguments)
                return titles.title
            }
            view = modifier
        }
        return nil
    }

    // MARK: What a control looks like

    private static func arguments(_ call: FunctionCallExprSyntax) -> [(label: String, value: Value)] {
        call.arguments.compactMap { argument in Value(argument.expression).map { (argument.label?.text ?? "_", $0) } }
    }

    private static func locals(_ statements: CodeBlockItemListSyntax) -> [String: Value] {
        var found: [String: Value] = [:]
        for statement in statements {
            for binding in statement.item.as(VariableDeclSyntax.self)?.bindings ?? [] { found[binding.pattern.trimmedDescription] = binding.initializer.flatMap { Value($0.value) } }
        }
        return found
    }

    /// `let keys: [Key] = [.play, .stop]`, `var title: String { switch self { ... } }`.
    private func recordFormula(_ node: PatternBindingSyntax, _ name: String) {
        guard node.pattern.is(IdentifierPatternSyntax.self) else { return }
        var value = node.initializer.flatMap { Value($0.value) }, locals: [String: Value] = [:]
        if let body = node.accessorBlock?.accessors, node.typeAnnotation?.type.is(SomeOrAnyTypeSyntax.self) != true {
            switch body {
            case .getter(let statements): (value, locals) = (Value(statements), Self.locals(statements))
            case .accessors(let list):
                if let statements = list.first(where: { $0.accessorSpecifier.tokenKind == .keyword(.get) })?.body?.statements { (value, locals) = (Value(statements), Self.locals(statements)) }
            }
        }
        guard let value else { return }
        if let owner = stack.last, isLocal { facts.declarations[owner].locals[name] = value } else { facts.formulas.append(Formula(type: scope.last, name: name, locals: locals, value: value)) }
    }

    private func look(of call: FunctionCallExprSyntax, label: [Syntax], action: Syntax?) -> Look {
        let finder = LookFinder(), words = TitleFinder(texts.strings)
        if let first = call.arguments.first, first.label == nil, label.contains(where: { $0.id == first.id }) { finder.found(title: Value(first.expression)) }
        for part in label { finder.walk(part); words.walk(part) }
        var look = Look(title: finder.title, spoken: spokenValue(call), icon: finder.icon, place: place(of: call))
        if look.title == nil { look.title = look.spoken == nil ? finder.rareTitle : nil }
        look.isBare = finder.title == nil && finder.rareTitle == nil && words.title == nil && look.icon != nil
        look.isRarelyNamed = finder.title == nil && finder.rareTitle != nil
        look.isMisnamed = finder.title != nil && look.spoken == nil && words.title != nil && !words.isSure
        if let action {
            let first = FirstCall(viewMode: .sourceAccurate)
            first.walk(action)
            look.runs = first.call.flatMap { Self.chain($0.calledExpression)?.last } ?? action.as(ExprSyntax.self).flatMap { Self.chain($0)?.last }
            look.passes = first.call.map { Self.arguments($0).map(\.value) } ?? []
        }
        return look
    }

    private func spokenValue(_ call: FunctionCallExprSyntax) -> Value? {
        var view = call
        while let member = view.parent?.as(MemberAccessExprSyntax.self), let modifier = member.parent?.as(FunctionCallExprSyntax.self) {
            if member.declName.baseName.text == "accessibilityLabel" { return modifier.arguments.first.flatMap { Value($0.expression) } }
            view = modifier
        }
        return nil
    }

    private static let barNames = ["toolbar": "Toolbar", "contextMenu": "Context menu", "swipeActions": "Swipe actions", "confirmationDialog": "Question", "alert": "Alert", "commands": "Menu bar"]
    private static let kindNames = ["UIBarButtonItem": "Bar buttons", "NSMenuItem": "Menu", "UIAction": "Menu", "UIAlertAction": "Alert", "UIContextualAction": "Swipe actions", "NSToolbarItem": "Toolbar"]

    /// Goes up from a control to the function or property it is in.
    private func place(of call: FunctionCallExprSyntax) -> Place {
        let kind = Self.chain(call.calledExpression)?.last.flatMap { Self.kindNames[$0] }
        var place = Place(), current = Syntax(call)
        while let up = current.parent {
            defer { current = up }
            if let function = up.as(FunctionDeclSyntax.self) {
                let isBuilder = function.signature.returnClause?.type.is(SomeOrAnyTypeSyntax.self) == true || ["make", "setup", "setUp", "configure", "create", "build"].contains { function.name.text.hasPrefix($0) && function.name.text.dropFirst($0.count).first?.isUppercase == true }
                place.builder = isBuilder ? function.name.text : nil
                break
            }
            if let variable = up.as(PatternBindingSyntax.self), variable.accessorBlock != nil {
                place.builder = variable.pattern.trimmedDescription == "body" ? nil : variable.pattern.trimmedDescription
                break
            }
            if up.is(MemberBlockSyntax.self) { break }
            if let loop = up.as(ForStmtSyntax.self), let values = Value(loop.sequence), current.id == Syntax(loop.body).id {
                place.loops.insert((loop.pattern.trimmedDescription, values), at: 0)
            }
            guard let around = up.as(FunctionCallExprSyntax.self), current.id != Syntax(around.calledExpression).id else { continue }
            let name = around.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text ?? Self.chain(around.calledExpression)?.last ?? ""
            if let closure = around.trailingClosure, current.id == Syntax(closure).id, ["ForEach", "forEach", "map"].contains(name) {
                let source = name == "ForEach" ? around.arguments.first.flatMap { Value($0.expression) } : around.calledExpression.as(MemberAccessExprSyntax.self)?.base.flatMap { Value($0) }
                let parameters = closure.signature?.parameterClause
                let variable: String? = switch parameters {
                case .simpleInput(let list): list.count == 1 ? list.first!.name.text : nil
                case .parameterClause(let clause): clause.parameters.count == 1 ? clause.parameters.first!.firstName.text : nil
                case nil: "$0"
                }
                if let source, let variable { place.loops.insert((variable, source), at: 0) }
                continue
            }
            // Only what holds other things has a title for them.
            guard place.title == nil, current.is(ClosureExprSyntax.self) || current.is(MultipleTrailingClosureElementListSyntax.self) || current.is(LabeledExprListSyntax.self) && name == "UIMenu",
                  name != "Button" else { continue }
            let titles = TitleFinder(texts.strings)
            if let first = around.arguments.first, [nil, "title"].contains(first.label?.text) { titles.walk(first) }
            for part in around.additionalTrailingClosures where ["header", "label"].contains(part.label.text) && Syntax(part).id != current.id { titles.walk(part.closure) }
            if let header = around.arguments.first(where: { ["header", "label"].contains($0.label?.text) }) { titles.walk(header.expression) }
            // `Button { } label: { }` and lists of data are not parts of a screen.
            if !["NavigationLink", "Tab", "WindowGroup", "Window", "Task", "withAnimation", "sheet"].contains(name) { place.title = [titles.title, spokenLabel(around), Self.barNames[name]].compactMap { $0 }.first { !$0.hasPrefix("…") } }
        }
        if place.title == nil, place.builder == nil { kind.map { place.title = $0 } }
        return place
    }

    private func recordNavigation(_ call: FunctionCallExprSyntax, via: String) {
        let finder = ConstructorFinder(viewMode: .sourceAccurate)
        if let destination = call.arguments.first(where: { $0.label?.text == "destination" }) {
            finder.walk(destination)    // The trailing closure is the label here.
        } else {
            for argument in call.arguments where ["content", "rootView"].contains(argument.label?.text) { finder.walk(argument) }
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

    private func doc(_ node: some SyntaxProtocol) -> String? {
        var lines: [String] = []
        for case .docLineComment(let line) in node.leadingTrivia {
            let text = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
            if text.isEmpty { break }
            lines.append(text)
        }
        guard !lines.isEmpty else { return nil }
        // "(security.md 5.16)" sends the reader to a file that is not shown here.
        var text = lines.joined(separator: " ")
        if text.contains(".md") {
            text = text.replacing(/\s*\((?:[\w ]+: )?[\w\/-]+\.md\b[^()]*\)/, with: "").replacing(/[;,] [\w\/-]+\.md\b[^()]*(?=\))/, with: "")
        }
        if citesSections { text.replace(/\s*\(\d+\.\d+(?:, [A-Z]?\d[\d.]*)*\)/, with: "") }
        guard !text.isEmpty else { return nil }
        return text.range(of: ". ").map { String(text[..<$0.lowerBound]) + "." } ?? text
    }

    private static func isPrivate(_ modifiers: DeclModifierListSyntax) -> Bool {
        modifiers.contains { $0.detail == nil && ["private", "fileprivate"].contains($0.name.text) }
    }

    private static func isFunction(_ type: TypeSyntax) -> Bool {
        if let optional = type.as(OptionalTypeSyntax.self) { return isFunction(optional.wrappedType) }
        if let attributed = type.as(AttributedTypeSyntax.self) { return isFunction(attributed.baseType) }
        if let tuple = type.as(TupleTypeSyntax.self), tuple.elements.count == 1 { return isFunction(tuple.elements.first!.type) }
        return type.is(FunctionTypeSyntax.self)
    }

    /// `() -> Void`, also optional, in parentheses or `@escaping`.
    private static func isAction(_ type: TypeSyntax) -> Bool {
        if let optional = type.as(OptionalTypeSyntax.self) { return isAction(optional.wrappedType) }
        if let attributed = type.as(AttributedTypeSyntax.self) { return isAction(attributed.baseType) }
        if let tuple = type.as(TupleTypeSyntax.self), tuple.elements.count == 1 { return isAction(tuple.elements.first!.type) }
        return type.as(FunctionTypeSyntax.self).map {
            $0.parameters.isEmpty && ["Void", "()"].contains($0.returnClause.type.trimmedDescription)
        } ?? false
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
    /// Not only in some cases.
    private(set) var isSure = false
    private let strings: [String: String]
    private var depth = 0

    override func visit(_ node: IfExprSyntax) -> SyntaxVisitorContinueKind { depth += 1; return .visitChildren }
    override func visitPost(_ node: IfExprSyntax) { depth -= 1 }

    init(_ strings: [String: String]) {
        self.strings = strings
        super.init(viewMode: .sourceAccurate)
    }

    /// `NSLocalizedString("save-button", value: "Save", comment: "")`: the value is what people see.
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if title == nil, let value = node.arguments.first(where: { ["value", "defaultValue"].contains($0.label?.text) }) { title = text(value.expression) }
        return title == nil ? .visitChildren : .skipChildren
    }

    override func visit(_ node: LabeledExprSyntax) -> SyntaxVisitorContinueKind {
        if title == nil, ["title", "label", "text", "localized", nil].contains(node.label?.text) {
            title = text(node.expression)
            isSure = depth == 0
        }
        return title == nil ? .visitChildren : .skipChildren
    }

    /// `"Hide \(name)"` is `Hide …`, `on ? "Stop" : "Start"` is `Stop / Start`.
    private func text(_ expression: ExprSyntax) -> String? {
        if let literal = expression.as(StringLiteralExprSyntax.self) {
            let text = literal.segments.map { $0.as(StringSegmentSyntax.self)?.content.text ?? "…" }.joined()
                .replacing(/…{2,}/, with: "…")
            if let shown = strings[text] { return shown }
            // `plus`, `chevron.up`: an icon, not a text.
            let isText = text.contains { !($0.isLowercase || $0.isNumber || $0 == "." || $0 == "…") }
            return isText && text.contains(where: \.isLetter) ? text : nil
        }
        guard let parts = expression.as(SequenceExprSyntax.self)?.elements, parts.count > 1,
              let choice = parts.dropLast().last?.as(UnresolvedTernaryExprSyntax.self),
              let first = text(choice.thenExpression), let second = parts.last.flatMap({ text($0) }) else { return nil }
        return "\(first) / \(second)"
    }
}

/// The first symbol name in a label: `Image(systemName: "plus")`, `RoundKey(symbol: "play.fill")`.
private final class IconFinder: SyntaxVisitor {
    var name: String?

    // An icon shown only sometimes does not name the button.
    override func visit(_ node: IfExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    override func visit(_ node: LabeledExprSyntax) -> SyntaxVisitorContinueKind {
        if name == nil, ["systemName", "systemImage", "symbol", "icon"].contains(node.label?.text),
           let literal = node.expression.as(StringLiteralExprSyntax.self) { name = literal.representedLiteralValue }
        return .visitChildren
    }
}

/// The first call in an action, and the first assignment. Early exits and clean-up do not say what it is for.
private final class ActionFinder: SyntaxVisitor {
    var call: String?, assignment: String?

    override func visit(_ node: GuardStmtSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: DeferStmtSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    override func visit(_ node: CodeBlockItemSyntax) -> SyntaxVisitorContinueKind {
        guard call == nil, var expression = node.item.as(ExprSyntax.self) ?? node.item.as(ExpressionStmtSyntax.self)?.expression else { return .visitChildren }
        while let inner = expression.as(TryExprSyntax.self)?.expression ?? expression.as(AwaitExprSyntax.self)?.expression { expression = inner }
        if let made = expression.as(FunctionCallExprSyntax.self) {
            let callee = Self.line(made.calledExpression)
            // `withAnimation { }` and `Task { }` only wrap what happens.
            if made.trailingClosure != nil, ["withAnimation", "Task"].contains(callee) { return .visitChildren }
            let text = Self.line(made)
            call = text.count <= 48 && made.trailingClosure == nil ? text : callee + "(…)"
        } else if assignment == nil, let parts = expression.as(SequenceExprSyntax.self)?.elements, parts.dropFirst().first?.is(AssignmentExprSyntax.self) == true {
            let text = Self.line(expression)
            assignment = text.count <= 48 ? text : Self.line(parts.first!) + " = …"
        }
        return .visitChildren
    }

    private static func line(_ node: some SyntaxProtocol) -> String { node.trimmedDescription.replacing(/\s+/, with: " ") }
}

/// The first call in an action, with what it passes on.
private final class FirstCall: SyntaxVisitor {
    var call: FunctionCallExprSyntax?

    override func visit(_ node: GuardStmtSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if call == nil, !["withAnimation", "Task"].contains(node.calledExpression.trimmedDescription) { call = node }
        return call == nil ? .visitChildren : .skipChildren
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
