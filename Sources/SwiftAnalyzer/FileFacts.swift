import ArchLensCore

/// What one file says, before names are resolved against the rest of the project.
struct FileFacts {
    var path: String
    var lineCount = 0
    var hasErrors = false
    var imports: Set<String> = []
    var declarations: [Declaration] = []
    var uses: [Use] = []
    var formulas: [Formula] = []
    var helperCalls: [HelperCall] = []
    var routes: [(route: Route, owner: Int?)] = []
    var mounts: [(type: [String], prefix: String)] = []
    var commands: [(command: CommandFacts, owner: Int)] = []
    var commandNames: [(type: [String], name: String)] = []
    /// Code outside types and functions that runs when the file is started, and what it does.
    var loose: LineRange?
    var looseEffects: [Effect] = []
    /// What is handed to other code without a call, with the innermost declaration around it.
    var given: [(case: GivenCase, owner: Int)] = []
    var answered: [(cases: AnsweredCases, owner: Int)] = []
    var coded: [(value: Coded, owner: Int)] = []
    var sockets: [(name: String, isScript: Bool, owner: Int)] = []
}

/// 1-based, columns in UTF-8 bytes, as in the index.
struct Position: Hashable, Comparable {
    var line: Int
    var column: Int

    static func < (a: Position, b: Position) -> Bool { (a.line, a.column) < (b.line, b.column) }
}

struct Declaration {
    enum Kind { case type, `extension`, function }

    var kind: Kind
    /// struct, class, func, init...
    var keyword: String
    /// `Row`, `Outer.Row` for `extension Outer.Row`, `pair(uri:)` for functions.
    var name: String
    /// Names of the types around it, outermost first.
    var scope: [String]
    /// Index in `FileFacts.declarations`; nil at file level.
    var parent: Int?
    var lines: LineRange
    /// Where the compiler's index places the declaration: its name, or the `init` keyword.
    var namePosition: Position
    var start: Position
    var end: Position
    var isPrivate: Bool
    var inherited: [[String]] = []
    var inheritedTexts: [String] = []
    /// `@main` and its older forms.
    var isEntry = false
    var state: [StateProperty] = []
    var controls: [Control] = []
    var taps: [Tap] { controls.map(\.tap) }
    /// Functions only: what a call can give, and the values set inside.
    var parameters: [(label: String, name: String, fallback: Value?)] = []
    var locals: [String: Value] = [:]
    var members: [Member] = []
    /// Parameters and properties of type `() -> Void`, with the label a caller writes.
    var closures: [String: String] = [:]
    /// The labels of the closures that its own buttons run: whoever passes one makes a button.
    var buttonClosures: [(label: String, title: String?)] = []
    /// Properties that hold a closure of any kind.
    var closureProperties: Set<String> = []
    /// Of an enum: where each case is written.
    var cases: [(name: String, position: Position)] = []
    /// One of its cases has values with it: `play(id)`.
    var carriesValues = false
    /// Functions only: the type of the result.
    var result: [String]?
    /// Calls that pass a closure: buttons when they go to a declaration with `buttonClosures`.
    var handlers: [Handler] = []
    var doc: String?
    /// Properties that update the screen when they change.
    var observed: [(name: String, position: Position)] = []
    /// Names written to, such as `x` in `x = 1`, `self.x.y = 1` and `x.append(1)`.
    var assigned: [(name: String, line: Int)] = []
    var effects: [Effect] = []
    /// Known from the libraries a file imports: the compiler's index does not say these.
    var libraryEffects: [Effect] = []
    /// The actions that a case of a TCA reducer answers: `alert`, `presented`, `openTapped`.
    var answers: [[String]] = []
    var triggers: [Trigger] = []
    var branches: [Branch] = []
    var callbacks: [Callback] = []
    /// A function that returns a part of a screen.
    var isDrawing = false
    /// Types of a type's properties, or of a function's parameters and variables, by name.
    var values: [String: [String]] = [:]
    /// Functions only.
    var labels: [String] = []
    /// Objective-C: `load:count:`, and the names that Swift can call it by.
    var selector: String?
    var otherNames: [(base: String, labels: [String])] = []

    /// The scope its members see.
    var innerScope: [String] { kind == .function ? scope : scope + name.components(separatedBy: ".") }
    var baseName: String { String(name.prefix { $0 != "(" }) }
}

struct Handler {
    var callee: String
    var title: String?
    /// Lines of each labeled argument, and of the trailing closure.
    var arguments: [String: LineRange]
    var trailing: LineRange?
    /// For a button without a title, by the closure's lines.
    var hints: [LineRange: Tap.Hint]
    var look = Look()
    /// Arguments that are only names: `onDown` in `KeyPress(onDown: onDown)`.
    var passed: [String: [String]] = [:]
}

/// A name used somewhere, still unresolved.
struct Use {
    enum Kind {
        case reference
        case call(labels: [String])
        /// `Store().save()`: the type itself is already a call of its own.
        case callOnNew(labels: [String])
        /// `addPoint` in `Button("Add", action: addPoint)`.
        case passed
        case navigates(via: String)
        case ownsState(detail: String)
        /// `store.send(.alert(.dismiss))`; the chain is who it is sent to.
        case sends(action: [String])
        /// `[store load:name count:2]`; the chain is the receiver. `@selector(load)` only passes it on.
        case message(selector: String, isPassed: Bool)
    }

    var kind: Kind
    /// `Foo.Bar.make` split at the dots.
    var chain: [String]
    /// Index of the innermost declaration around it; nil at file level.
    var from: Int?
    var scope: [String]
    var line: Int
}
