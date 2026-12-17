import ArchLensCore
import SwiftSyntax

/// `connection.onEvent = { self.handle($0) }`: whoever calls `onEvent` runs this.
struct Callback {
    var receiver: [String]
    var property: String
    var lines: LineRange
    /// Where the property is named.
    var line: Int
    /// Set without a closure: the name of the function.
    var function: String?
}

/// What starts code besides buttons, and which code only runs in some cases.
/// shortcut: knows the usual calls of Apple's frameworks by name; add a name here when a project's trigger is missing.
final class EventFinder: SyntaxVisitor {
    private(set) var triggers: [(trigger: Trigger, at: Position)] = []
    /// `selector: #selector(refresh)`: the trigger belongs to that function.
    private(set) var selected: [(trigger: Trigger, function: String)] = []
    private(set) var branches: [(branch: Branch, at: Position)] = []
    private(set) var callbacks: [(callback: Callback, at: Position)] = []
    /// Functions that return a part of a screen.
    private(set) var drawing: Set<Position> = []
    private let converter: SourceLocationConverter
    private var choices = 0

    init(_ converter: SourceLocationConverter) {
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    // MARK: Triggers

    private static let gestures: Set<String> = ["DragGesture", "MagnifyGesture", "MagnificationGesture", "RotateGesture", "RotationGesture"]
    private static let recognizers: Set<String> = ["UIPanGestureRecognizer", "UISwipeGestureRecognizer", "UIPinchGestureRecognizer", "UIRotationGestureRecognizer", "UIScreenEdgePanGestureRecognizer",
                                                   "NSPanGestureRecognizer", "NSMagnificationGestureRecognizer", "NSRotationGestureRecognizer"]
    private static let gestureSteps: Set<String> = ["onChanged", "onEnded", "updating"]

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        // `func receive() -> MIDIReceiveBlock { return { list, _ in … } }`
        if let body = node.body, ["MIDIReceiveBlock", "MIDIReadBlock"].contains(node.signature.returnClause?.type.trimmedDescription) {
            triggers.append((Trigger(kind: .message, event: "midi", lines: lines(body.statements)), position(node.positionAfterSkippingLeadingTrivia)))
        }
        if node.signature.returnClause?.type.is(SomeOrAnyTypeSyntax.self) == true { drawing.insert(position(node.positionAfterSkippingLeadingTrivia)) }
        guard let body = node.body, !body.statements.isEmpty, node.parent?.is(MemberBlockItemSyntax.self) == true else { return .visitChildren }
        let labels = node.signature.parameterClause.parameters.map(\.firstName.text), name = node.name.text
        let owner = node.parent?.parent?.parent?.parent?.asProtocol(DeclGroupSyntax.self)
        if name == "main", labels.isEmpty, owner.map(Self.isApp) == true {
            triggers.append((Trigger(kind: .app, event: "launch", lines: lines(node)), position(body.positionAfterSkippingLeadingTrivia)))
        } else if let (event, detail) = Self.system(name, labels, owner) {
            triggers.append((Trigger(kind: .system, event: event, detail: detail, lines: lines(node)), position(body.positionAfterSkippingLeadingTrivia)))
        } else if let (kind, event) = Self.job(name, labels, owner) ?? Self.function(name, labels, overrides: node.modifiers.contains { $0.name.text == "override" }) {
            triggers.append((Trigger(kind: kind, event: event, lines: lines(node)), position(body.positionAfterSkippingLeadingTrivia)))
        }
        return .visitChildren
    }

    /// `@main`, or an `App` that another file starts.
    private static func isApp(_ type: any DeclGroupSyntax) -> Bool {
        type.attributes.contains { $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "main" } || type.inheritanceClause?.inheritedTypes.contains { $0.type.trimmedDescription == "App" } == true
    }

    private static func inherits(_ type: (any DeclGroupSyntax)?, _ endings: String...) -> Bool {
        type?.inheritanceClause?.inheritedTypes.contains { item in endings.contains { item.type.trimmedDescription.hasSuffix($0) } } == true
    }

    /// What iOS or macOS asks for while the app may not even be open.
    static func system(_ name: String, _ labels: [String], _ owner: (any DeclGroupSyntax)?) -> (String, String?)? {
        let isApp = ["application", "scene"].contains(name)
        if name == "getTimeline" && labels.contains("completion") || name == "timeline" && labels == ["for", "in"] { return ("widget", nil) }
        if name == "perform", labels.isEmpty, inherits(owner, "Intent") {
            // `static var title: LocalizedStringResource = "Post status"`
            let title = owner?.memberBlock.members.lazy.compactMap { $0.decl.as(VariableDeclSyntax.self)?.bindings.first }.first { $0.pattern.trimmedDescription == "title" }
            return ("intent", title?.initializer?.value.trimmedDescription.firstMatch(of: /"([^"\\]+)"/).map { String($0.1) })
        }
        if isApp, labels.contains("openURLContexts") || labels.dropFirst().first == "open" { return ("url", nil) }
        if isApp, labels.contains("continue") { return ("activity", nil) }
        if isApp, labels.contains("performFetchWithCompletionHandler") || name == "application" && labels.contains("handleEventsForBackgroundURLSession") { return ("background", nil) }
        return name == "handle" && labels == ["_"] && inherits(owner, "WKApplicationDelegate", "WKExtensionDelegate") ? ("background", nil) : nil
    }

    /// Work of a server that a queue, a clock or a cloud service starts.
    private static func job(_ name: String, _ labels: [String], _ owner: (any DeclGroupSyntax)?) -> (Trigger.Kind, String)? {
        if name == "dequeue", inherits(owner, "Job") { return (.queue, "task") }
        if name == "run", labels == ["context"], inherits(owner, "ScheduledJob") { return (.timer, "schedule") }
        return name == "handle" && inherits(owner, "LambdaHandler") ? (.message, "lambda") : nil
    }

    /// The functions that the system calls.
    static func function(_ name: String, _ labels: [String], overrides: Bool) -> (Trigger.Kind, String)? {
        if overrides {
            if ["viewDidLoad", "viewWillAppear", "viewDidAppear", "windowDidLoad"].contains(name) { return (.screen, name) }
            if ["touchesMoved", "mouseDragged", "scrollWheel", "magnify"].contains(name) { return (.gesture, name) }
        }
        let isApp = ["application", "scene"].contains(name), last = labels.last ?? ""
        if isApp, ["didFinishLaunchingWithOptions", "willConnectTo"].contains(where: labels.contains) { return (.app, "launch") }
        if isApp, last == "didReceiveRemoteNotification" || labels.contains("didReceiveRemoteNotification") { return (.notification, "remote") }
        if name == "didReceive", labels.last == "withContentHandler" { return (.notification, "remote") }
        if name == "userNotificationCenter" { return labels.contains("didReceive") ? (.notification, "opened") : labels.contains("willPresent") ? (.notification, "arrives") : nil }
        if let event = appEvent(name) { return (.app, event) }
        if ["session", "peripheral", "urlSession", "webSocket", "connection"].contains(name),
           labels.contains(where: { ["didReceive", "didReceiveMessage", "didReceiveMessageData", "didReceiveApplicationContext", "didUpdateValueFor"].contains($0) }),
           !labels.contains("completionHandler"), name != "urlSession" || labels.contains("webSocketTask") { return (.message, last == "didUpdateValueFor" || labels.contains("didUpdateValueFor") ? "bluetooth" : "message") }
        return nil
    }

    /// `applicationDidEnterBackground`, `UIApplication.willResignActiveNotification`
    private static func appEvent(_ name: String) -> String? {
        // Every function comes by here, and a regular expression is slow.
        guard ["FinishLaunching", "EnterBackground", "EnterForeground", "BecomeActive", "ResignActive", "Terminate"].contains(where: name.contains),
              name.contains(/^(application|scene|sceneWill|sceneDid)[A-Z]|(UI|NS)(Application|Scene)\..*Notification|^\.?(did|will)(FinishLaunching|EnterBackground|EnterForeground|BecomeActive|ResignActive|Terminate)/) else { return nil }
        if name.contains("FinishLaunching") { return "launch" }
        if name.contains("EnterBackground") || name.contains("ResignActive") { return "background" }
        if name.contains("EnterForeground") || name.contains("BecomeActive") { return "foreground" }
        return name.contains("WillTerminate") || name.contains("willTerminate") ? "quit" : nil
    }

    override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        // The app itself is made when it starts.
        if node.signature.parameterClause.parameters.isEmpty, let body = node.body, !body.statements.isEmpty,
           let app = node.parent?.parent?.parent?.parent?.asProtocol(DeclGroupSyntax.self), Self.isApp(app) {
            triggers.append((Trigger(kind: .app, event: "launch", lines: lines(node)), position(body.positionAfterSkippingLeadingTrivia)))
        }
        return .visitChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let member = node.calledExpression.as(MemberAccessExprSyntax.self), name = member?.declName.baseName.text ?? node.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text ?? ""
        func argument(_ label: String) -> ExprSyntax? { node.arguments.first { $0.label?.text == label }?.expression }
        /// The closure it runs, or the function whose name it passes on.
        func runs(_ label: String? = nil) -> LineRange? {
            (node.trailingClosure ?? label.flatMap { argument($0)?.as(ClosureExprSyntax.self) }).map { lines($0.statements.isEmpty ? Syntax($0) : Syntax($0.statements)) }
                ?? label.flatMap(argument).map { lines($0) }
        }
        func add(_ kind: Trigger.Kind, _ event: String, _ lines: LineRange?, _ detail: String? = nil) {
            guard let lines else { return }
            triggers.append((Trigger(kind: kind, event: event, detail: detail, lines: lines), position(node.calledExpression.endPositionBeforeTrailingTrivia)))
        }
        let selector = argument("selector").flatMap(Self.selected) ?? argument("action").flatMap(Self.selected)

        switch name {
        case "onAppear" where member != nil: add(.screen, name, runs("perform"))
        // `Task { }` is a call of its own name; `.task { }` is on a view.
        case "task" where member?.base != nil && node.trailingClosure != nil || name == "task" && member != nil && node.trailingClosure != nil: add(.screen, name, runs())
        case "onChange" where argument("of").flatMap { FactCollector.chain($0)?.last } == "scenePhase": add(.app, "phase", runs("perform"))
        case "onOpenURL" where member != nil: add(.system, "url", runs("perform"))
        case "onContinueUserActivity" where member != nil: add(.system, "activity", runs("perform"))
        case "backgroundTask" where member != nil: add(.system, "background", runs("action"))
        case "register" where argument("forTaskWithIdentifier") != nil: add(.system, "background", runs("launchHandler"))
        case "onReceive" where member != nil:
            guard let source = node.arguments.first?.expression.trimmedDescription else { break }
            if source.contains("Timer.publish") { add(.timer, "Timer", runs("perform"), source.firstMatch(of: /every: ([^,)]+)/).map { String($0.1) }) } else if source.contains("publisher(for:") {
                let notification = Self.notification(source.firstMatch(of: /publisher\(for: ([^,)]+)/).map { String($0.1) } ?? "")
                add(notification.kind, notification.event, runs("perform"), notification.detail)
            }
        case "addObserver":
            guard let written = argument("forName") ?? argument("name") else { break }
            let notification = Self.notification(written.trimmedDescription)
            if let selector { selected.append((Trigger(kind: notification.kind, event: notification.event, detail: notification.detail, lines: lines(node)), selector)) } else { add(notification.kind, notification.event, runs("using"), notification.detail) }
        case "scheduledTimer" where argument("repeats")?.trimmedDescription != "false":
            let every = (argument("withTimeInterval") ?? argument("timeInterval"))?.trimmedDescription
            if let selector { selected.append((Trigger(kind: .timer, event: "Timer", detail: every, lines: lines(node)), selector)) } else { add(.timer, "Timer", runs("block"), every) }
        // `Timer(timeInterval: 10, repeats: true) { … }`, which a run loop gets later.
        case "Timer" where (argument("timeInterval") ?? argument("fire")) != nil && argument("repeats")?.trimmedDescription != "false":
            let every = (argument("timeInterval") ?? argument("interval"))?.trimmedDescription
            if let selector { selected.append((Trigger(kind: .timer, event: "Timer", detail: every, lines: lines(node)), selector)) } else { add(.timer, "Timer", runs("block"), every) }
        case "MIDIInputPortCreateWithProtocol", "MIDIInputPortCreateWithBlock", "MIDIDestinationCreateWithProtocol", "MIDIDestinationCreateWithBlock":
            if node.trailingClosure != nil { add(.message, "midi", runs()) }
        case "setEventHandler":
            // A signal or a file can be behind it too: the function around it says which, and how often.
            var around = node.parent
            while let up = around, !up.is(MemberBlockItemSyntax.self) { around = up.parent }
            // `source.setEventHandler { … }` after `let source = DispatchSource.makeReadSource(…)`: something can be read from a socket.
            if let source = member?.base.flatMap({ FactCollector.chain($0)?.last }), around?.trimmedDescription.contains(try! Regex("\\b\(source) = DispatchSource\\.makeReadSource")) == true {
                add(.message, "socket", runs("handler"))
                break
            }
            guard let code = around?.trimmedDescription, code.contains("makeTimerSource"), let every = code.firstMatch(of: /repeating: ([^,)]+\)?)/)?.1, every != ".never" else { break }
            add(.timer, "Timer", runs("handler"), Self.seconds(String(every)) ?? String(every))
        case "receiveMessage" where member != nil: add(.message, name, runs("completion"))
        case "receive" where argument("minimumIncompleteLength") != nil: add(.message, name, runs("completion"))
        // `task.receive { result in }` of a web socket; Combine's takes `on:`.
        case "receive" where member != nil && node.arguments.isEmpty && node.trailingClosure != nil: add(.message, "webSocket", runs())
        case "dropDestination", "onDrop", "onMove": if member != nil { add(.gesture, name, runs(name == "dropDestination" ? "action" : "perform")) }
        case _ where Self.recognizers.contains(name): if let selector { selected.append((Trigger(kind: .gesture, event: name, lines: lines(node)), selector)) }
        case _ where Self.gestureSteps.contains(name):
            // One gesture, however many steps of it have code. Its first call is the innermost.
            if let up = member?.parent?.as(FunctionCallExprSyntax.self)?.parent?.as(MemberAccessExprSyntax.self), Self.gestureSteps.contains(up.declName.baseName.text) { break }
            var inside: ExprSyntax? = ExprSyntax(node), first = lines(node)
            while let call = inside?.as(FunctionCallExprSyntax.self) {
                if let made = call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text {
                    if Self.gestures.contains(made) { add(.gesture, made, first) }
                    break
                }
                if let closure = call.trailingClosure { first.start = lines(closure).start }
                inside = call.calledExpression.as(MemberAccessExprSyntax.self)?.base
            }
        default: break
        }
        return .visitChildren
    }

    private static func selected(_ value: ExprSyntax) -> String? {
        guard let macro = value.as(MacroExpansionExprSyntax.self), macro.macroName.text == "selector" else { return nil }
        return macro.arguments.first.flatMap { FactCollector.chain($0.expression)?.last }
    }

    static func notification(_ written: String) -> (kind: Trigger.Kind, event: String, detail: String?) {
        appEvent(written).map { (.app, $0, nil) } ?? (.notification, "posted", written)
    }

    /// `while !Task.isCancelled { check(); try? await Task.sleep(for: .seconds(2)) }`
    override func visit(_ node: WhileStmtSyntax) -> SyntaxVisitorContinueKind {
        if let sleep = Self.sleep(in: node.body.statements) {
            let written = sleep.arguments.first, value = written?.expression.trimmedDescription ?? ""
            let every = Self.seconds(value) ?? (written?.label?.text == "for" ? nil : Double(value.replacing("_", with: "")).map { String($0 / 1e9) })
            triggers.append((Trigger(kind: .timer, event: "sleep", detail: every, lines: lines(node.body.statements)), position(node.positionAfterSkippingLeadingTrivia)))
        }
        return .visitChildren
    }

    /// `.seconds(2)`, `.milliseconds(500)`
    private static func seconds(_ written: String) -> String? {
        written.wholeMatch(of: /\w*\.seconds\((.+)\)/).map { String($0.1) } ?? written.wholeMatch(of: /\w*\.milliseconds\((\d+)\)/).flatMap { Double($0.1) }.map { String($0 / 1000) }
    }

    /// Only a wait of the loop itself, not one of a loop or closure inside it.
    private static func sleep(in statements: CodeBlockItemListSyntax) -> FunctionCallExprSyntax? {
        for statement in statements {
            guard var value = statement.item.as(ExprSyntax.self) ?? statement.item.as(ExpressionStmtSyntax.self)?.expression else { continue }
            while let inside = value.as(TryExprSyntax.self)?.expression ?? value.as(AwaitExprSyntax.self)?.expression { value = inside }
            if let call = value.as(FunctionCallExprSyntax.self), FactCollector.chain(call.calledExpression) == ["Task", "sleep"] { return call }
        }
        return nil
    }

    /// `for await note in center.notifications(named: .saved)`
    override func visit(_ node: ForStmtSyntax) -> SyntaxVisitorContinueKind {
        let source = node.sequence.trimmedDescription
        if node.awaitKeyword != nil, let named = source.firstMatch(of: /notifications\(named: ([^,)]+)/), !node.body.statements.isEmpty {
            let notification = Self.notification(String(named.1))
            triggers.append((Trigger(kind: notification.kind, event: notification.event, detail: notification.detail, lines: lines(node.body.statements)), position(node.positionAfterSkippingLeadingTrivia)))
        }
        return .visitChildren
    }

    /// `listener.newConnectionHandler = { … }` is the system's; with another name it is the project's own.
    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let parts = Array(node.elements)
        if parts.count == 3, parts[1].is(AssignmentExprSyntax.self), let chain = FactCollector.chain(parts[0]), let property = chain.last {
            let at = position(node.positionAfterSkippingLeadingTrivia), closure = parts[2].as(ClosureExprSyntax.self)
            // `client.onEvent = handle` passes the function itself.
            guard closure?.statements.isEmpty != true, closure != nil || FactCollector.chain(parts[2]) != nil else { return .visitChildren }
            let lines = closure.map { lines($0.statements) } ?? lines(parts[2])
            if property == "newConnectionHandler" { if closure != nil { triggers.append((Trigger(kind: .message, event: property, lines: lines), at)) } } else {
                callbacks.append((Callback(receiver: Array(chain.dropLast()), property: property, lines: lines, line: at.line, function: closure == nil ? FactCollector.chain(parts[2]).flatMap { $0.count == 1 ? $0[0] : nil } : nil), at))
            }
        }
        return .visitChildren
    }

    // MARK: Branches

    override func visit(_ node: IfExprSyntax) -> SyntaxVisitorContinueKind {
        // `else if` was read with the first one.
        if node.parent?.is(IfExprSyntax.self) == true { return .visitChildren }
        choices += 1
        var current: IfExprSyntax? = node
        while let each = current {
            add(.if, conditions(each.conditions), each.body.statements, Syntax(each.body))
            current = nil
            switch each.elseBody {
            case .ifExpr(let next): current = next
            case .codeBlock(let block): add(.else, [], block.statements, Syntax(block))
            case nil: break
            }
        }
        return .visitChildren
    }

    override func visit(_ node: GuardStmtSyntax) -> SyntaxVisitorContinueKind {
        choices += 1
        add(.guard, conditions(node.conditions), node.body.statements, Syntax(node.body))
        return .visitChildren
    }

    override func visit(_ node: SwitchExprSyntax) -> SyntaxVisitorContinueKind {
        choices += 1
        for case .switchCase(let each) in node.cases {
            let written: [String] = switch each.label {
            case .case(let label): label.caseItems.map { Self.line($0.pattern) + ($0.whereClause.map { " " + Self.line($0) } ?? "") }
            case .default: ["default"]
            }
            add(.case, written, each.statements, Syntax(each))
        }
        return .visitChildren
    }

    override func visit(_ node: DoStmtSyntax) -> SyntaxVisitorContinueKind {
        if !node.catchClauses.isEmpty { choices += 1 }
        for clause in node.catchClauses { add(.catch, clause.catchItems.compactMap { $0.pattern.map { Self.line($0) } }, clause.body.statements, Syntax(clause.body)) }
        return .visitChildren
    }

    /// `guard let self` only asks whether this is still there, and `#available` which system it is.
    private func conditions(_ list: ConditionElementListSyntax) -> [String]? {
        let written = list.filter { !$0.condition.is(AvailabilityConditionSyntax.self) }.map { Self.line($0.condition) }
            .filter { !["let self", "let self = self", "!Task.isCancelled", "Task.isCancelled"].contains($0) }
        return written.isEmpty ? nil : written
    }

    private func add(_ kind: Branch.Kind, _ conditions: [String]?, _ statements: CodeBlockItemListSyntax, _ whole: Syntax) {
        guard let conditions else { return }
        let leaves = statements.count <= 1 && statements.allSatisfy {
            $0.item.is(BreakStmtSyntax.self) || $0.item.is(ContinueStmtSyntax.self) || $0.item.is(ThrowStmtSyntax.self)
                || $0.item.as(ReturnStmtSyntax.self).map { $0.expression?.is(FunctionCallExprSyntax.self) != true } == true
        }
        branches.append((Branch(kind: kind, conditions: conditions, choice: choices, lines: statements.isEmpty ? lines(whole) : lines(statements), onlyLeaves: leaves),
                         position(whole.positionAfterSkippingLeadingTrivia)))
    }

    private static func line(_ node: some SyntaxProtocol) -> String { node.trimmedDescription.replacing(/\s+/, with: " ") }

    private func position(_ place: AbsolutePosition) -> Position {
        let found = converter.location(for: place)
        return Position(line: found.line, column: found.column)
    }
    private func lines(_ node: some SyntaxProtocol) -> LineRange {
        LineRange(start: position(node.positionAfterSkippingLeadingTrivia).line, end: position(node.endPositionBeforeTrailingTrivia).line)
    }
}
