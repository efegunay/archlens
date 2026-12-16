/// Something besides a button that starts code: a screen opens, a timer fires, a message arrives.
public struct Trigger: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case screen, app, message, timer, gesture, notification
        /// Python: someone runs a file, opens a web address, or something is put in a queue.
        case script, web, queue
        /// iOS or macOS asks for it: a widget, Siri and Shortcuts, a link to the app, time in the background.
        case system
    }

    /// `Flow` takes it as a start.
    public var id = ""
    public var kind: Kind
    /// What the code calls it: `onAppear`, `receiveMessage`, `DragGesture`.
    public var event: String
    /// A timer's seconds, the name of a notification or queue, a web address, or the command that runs a script.
    public var detail: String?
    /// The code it runs.
    public var lines: LineRange
    /// Files besides the code that also start it: `Dockerfile`, `crontab`.
    public var by: [String]?

    public init(kind: Kind, event: String, detail: String? = nil, lines: LineRange) {
        (self.kind, self.event, self.detail, self.lines) = (kind, event, detail, lines)
    }
}

/// Code that only runs in some cases.
public struct Branch: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case `if`, `else`, `case`, `guard`, `catch` }

    public var kind: Kind
    /// As written. For `guard`, what has to be true to go on.
    public var conditions: [String]
    /// The branches of one statement share it.
    public var choice: Int
    public var lines: LineRange
    /// It only leaves: `return`, `throw`, `break`.
    public var onlyLeaves: Bool
    /// The plain words, from an analyzer that has its own. Python asks other things than Swift: `if rows`.
    public var said: String?

    public init(kind: Kind, conditions: [String], choice: Int, lines: LineRange, onlyLeaves: Bool, said: String? = nil) {
        (self.kind, self.conditions, self.choice, self.lines, self.onlyLeaves, self.said) = (kind, conditions, choice, lines, onlyLeaves, said)
    }

    /// The way taken when something is wrong or missing.
    public var isError: Bool {
        kind == .guard || kind == .catch || said == "If something goes wrong" || conditions.contains { $0.contains(/(^|\.)\w*[eE]rror != nil|^(let|var) \w*[eE]rror(\W|$)|^\.\w*([fF]ail|[eE]rror|[iI]nvalid|[rR]ejected|[dD]enied)/) }
    }

    /// `If the host name is missing`; nil when the condition has no plain words.
    public var plain: String? {
        if let said { return said }
        switch kind {
        case .else: return "Otherwise"
        case .catch: return "If something goes wrong"
        case .case:
            if conditions == ["default"] { return "In any other case" }
            let choices = conditions.compactMap(Self.choice)
            guard choices.count == conditions.count else { return nil }
            return "If it is " + (choices.count <= 3 ? choices.joined(separator: " or ") : choices.prefix(2).joined(separator: ", ") + " or \(choices.count - 2) more")
        case .if, .guard:
            let parts = conditions.compactMap { Self.say($0, kind == .if) }
            guard parts.count == conditions.count, parts.count <= 2 else { return nil }
            return "If " + parts.joined(separator: kind == .if ? " and " : " or ")
        }
    }

    private static func noun(_ code: Substring) -> String { Words.split(String(code)).joined(separator: " ") }

    /// `the devices are`
    private static func named(_ code: Substring) -> String {
        let noun = noun(code)
        return "the \(noun) \(noun.hasSuffix("s") && !noun.hasSuffix("ss") && !noun.hasSuffix("status") ? "are" : "is")"
    }

    /// `.newLayout(let layout)` is `“new layout”`.
    private static func choice(_ code: String) -> String? {
        if code == "nil" { return "nothing" }
        if code == "true" || code == "false" { return code == "true" ? "on" : "off" }
        if code.wholeMatch(of: /"[^"\\]*"|-?\d+/) != nil { return "“\(code.replacing("\"", with: ""))”" }
        return code.wholeMatch(of: /(?:let )?[\w.]*?\.(\w+)\??(?:\([^()]*\))?\??/).map { "“\(noun($0.1))”" }
    }

    private static func say(_ code: String, _ isTrue: Bool) -> String? {
        // `c` and `s` say nothing in words.
        if code.contains(/^(let|var|!)? ?\w\w?( =|$)/), !code.contains(/^(let|var) id/) { return nil }
        let name = /(?:[\w$]+[?!]?\.)*([\w$]+)[?!]?/
        if code.contains(/^(let|var) \w*[eE]rror(\W|$)|^(\w+\.)*\w*[eE]rror != nil$/) { return isTrue ? "something goes wrong" : "nothing goes wrong" }
        if let bound = code.firstMatch(of: /^(?:let|var) (\w+)(?=\s*(:|=|$))/) { return "\(named(bound.1)) \(isTrue ? "there" : "missing")" }
        if let matched = code.wholeMatch(of: /case (\.\w+(?:\([^()]*\))?\??) = (.+)/), let choice = choice(String(matched.1)), let subject = String(matched.2).wholeMatch(of: name) {
            return "the \(noun(subject.1)) is \(isTrue ? "" : "not ")\(choice)"
        }
        if code.hasPrefix("!") { return say(String(code.dropFirst()), !isTrue) }
        if let compared = code.wholeMatch(of: /(\S+) (==|!=) (\S+)/), let subject = String(compared.1).wholeMatch(of: name) {
            let same = (compared.2 == "==") == isTrue
            if compared.3 == "nil" { return "\(named(subject.1)) \(same ? "missing" : "there")" }
            return choice(String(compared.3)).map { "the \(noun(subject.1)) is \(same ? "" : "not ")\($0)" }
        }
        guard let last = code.wholeMatch(of: name)?.1 else { return nil }
        if last == "isEmpty", let owner = String(code.dropLast(8)).wholeMatch(of: name)?.1 {
            return "\(named(owner)) \(isTrue ? "" : "not ")empty"
        }
        let words = Words.split(String(last)), rest = words.dropFirst().joined(separator: " ")
        switch words.first {
        case "is" where !rest.isEmpty: return "it is \(isTrue ? "" : "not ")\(rest)"
        case "has" where !rest.isEmpty: return isTrue ? "it has \(rest)" : "it does not have \(rest)"
        case "can" where !rest.isEmpty: return isTrue ? "it can \(rest)" : "it cannot \(rest)"
        default: return "“\(noun(last))” is \(isTrue ? "on" : "off")"
        }
    }
}

/// A place that reads a property that updates the screen.
public struct Read: Codable, Sendable, Equatable {
    /// `Store.items`, as in `Effect.what`.
    public var what: String
    public var line: Int
    public var source: Edge.Source

    public init(what: String, line: Int, source: Edge.Source) { (self.what, self.line, self.source) = (what, line, source) }
}
