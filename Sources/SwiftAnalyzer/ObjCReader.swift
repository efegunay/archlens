import ArchLensCore
import Foundation

/// The words and marks of an Objective-C file, without comments and preprocessor lines.
struct ObjCTokens {
    enum Kind { case word, string, number, mark }
    struct Token {
        var kind: Kind, text: String, start: Position, end: Position
    }

    private(set) var tokens: [Token] = []
    /// What `#import` and `@import` name: `UIKit`, `WMF`.
    private(set) var imports: Set<String> = []
    /// `///` and `/** */` comments, by the line after them.
    private(set) var docs: [Int: String] = [:]
    private(set) var lineCount = 1

    init(_ source: String) {
        let bytes = Array(source.utf8)
        var at = 0, line = 1, lineStart = 0, isLineEmpty = true
        func text(_ from: Int, _ to: Int) -> String { String(decoding: bytes[from..<to], as: UTF8.self) }
        func isWord(_ byte: UInt8) -> Bool { byte == 95 || byte == 36 || byte >= 128 || (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) }
        while at < bytes.count {
            let byte = bytes[at], next = at + 1 < bytes.count ? bytes[at + 1] : 0
            if byte == 10 { at += 1; line += 1; lineStart = at; isLineEmpty = true; continue }
            if byte == 32 || byte == 9 || byte == 13 { at += 1; continue }
            if byte == 47, next == 47 {     // //
                let from = at
                while at < bytes.count, bytes[at] != 10 { at += 1 }
                let comment = text(from, at)
                if comment.hasPrefix("///") { addDoc(comment, from: line, to: line) }
                continue
            }
            if byte == 47, next == 42 {     // /*
                let from = at, first = line
                at += 2
                while at < bytes.count, !(bytes[at] == 42 && at + 1 < bytes.count && bytes[at + 1] == 47) {
                    if bytes[at] == 10 { line += 1; lineStart = at + 1 }
                    at += 1
                }
                at = min(at + 2, bytes.count)
                let comment = text(from, at)
                if comment.hasPrefix("/**") { addDoc(comment, from: first, to: line) }
                continue
            }
            if byte == 35, isLineEmpty {    // #import, #define …: to the end of the line, and on after a backslash.
                let from = at
                while at < bytes.count, bytes[at] != 10 || bytes[at - 1] == 92 {
                    if bytes[at] == 10 { line += 1; lineStart = at + 1 }
                    at += 1
                }
                if let found = text(from, at).firstMatch(of: /^#\s*(?:import|include)\s*[<"]([^>"]+)/) {
                    let path = String(found.1)
                    // `"App-Swift.h"` is the Swift half of the same module.
                    imports.insert(path.contains("/") ? String(path.prefix { $0 != "/" }) : path.replacing(/(-Swift)?\.h$/, with: ""))
                }
                continue
            }
            isLineEmpty = false
            let start = Position(line: line, column: at - lineStart + 1), from = at
            var kind = Kind.mark
            if byte == 34 || byte == 39 {
                at += 1
                while at < bytes.count, bytes[at] != byte, bytes[at] != 10 { at += bytes[at] == 92 ? 2 : 1 }
                at = min(at + 1, bytes.count)
                kind = byte == 34 ? .string : .number
            } else if (48...57).contains(byte) {
                while at < bytes.count, isWord(bytes[at]) || bytes[at] == 46 { at += 1 }
                kind = .number
            } else if isWord(byte) || byte == 64 && isWord(next) && !(48...57).contains(next) {
                at += 1
                while at < bytes.count, isWord(bytes[at]) { at += 1 }
                kind = .word
            } else {
                at += 1
            }
            let written = kind == .string ? text(from + 1, max(from + 1, at - 1)) : text(from, at)
            tokens.append(Token(kind: kind, text: written, start: start, end: Position(line: line, column: at - lineStart + 1)))
        }
        lineCount = max(1, bytes.last == 10 ? line - 1 : line)
        for (index, token) in tokens.enumerated() where token.text == "@import" && index + 1 < tokens.count { imports.insert(tokens[index + 1].text) }
    }

    private mutating func addDoc(_ comment: String, from first: Int, to last: Int) {
        let lines = comment.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/* \t\r")) }
        // `@param` and what follows is not what it is for.
        var said: [String] = docs.removeValue(forKey: first).map { [$0] } ?? []
        said += lines.drop { $0.isEmpty }.prefix { !$0.isEmpty && !$0.hasPrefix("@param") && !$0.hasPrefix("@return") }.map { $0.replacing(/^@brief\s*/, with: "") }
        if !said.isEmpty { docs[last + 1] = said.joined(separator: " ") }
    }
}

/// What the headers say of a class: the code is in another file.
struct ObjCInterface: Equatable {
    var inherited: [String] = []
    /// Types of properties and variables.
    var properties: [String: String] = [:]
}

/// Reads Objective-C well enough to say who calls whom: classes, categories, methods, messages, buttons and what starts code.
/// shortcut: no `if`s, macros or types of results, so fewer steps have a condition than in Swift; use libclang if that shows.
struct ObjCReader {
    private let source: ObjCTokens
    private let tokens: [ObjCTokens.Token]
    private let texts: ProjectTexts
    private var facts: FileFacts
    private var interfaces: [String: ObjCInterface]
    /// `selector:@selector(refresh)`: the trigger belongs to that method.
    private var selected: [(trigger: Trigger, selector: String)] = []

    static func isSource(_ path: String) -> Bool { path.hasSuffix(".m") || path.hasSuffix(".mm") }

    static func collect(path: String, source: String, texts: ProjectTexts = ProjectTexts()) -> FileFacts {
        var reader = ObjCReader(path: path, source: source, texts: texts)
        reader.read()
        return reader.facts
    }

    private init(path: String, source: String, texts: ProjectTexts) {
        self.source = ObjCTokens(source)
        (tokens, self.texts, interfaces) = (self.source.tokens, texts, texts.interfaces)
        facts = FileFacts(path: path, lineCount: self.source.lineCount, imports: self.source.imports)
    }

    // MARK: Interfaces

    static func interfaces(in source: String) -> [String: ObjCInterface] {
        source.contains("@interface") ? interfaces(ObjCTokens(source).tokens) : [:]
    }

    private static func interfaces(_ tokens: [ObjCTokens.Token]) -> [String: ObjCInterface] {
        var found: [String: ObjCInterface] = [:], at = 0
        while at < tokens.count {
            guard tokens[at].text == "@interface", at + 1 < tokens.count else { at += 1; continue }
            let name = tokens[at + 1].text
            var interface = found[name] ?? ObjCInterface()
            at += 2
            if at < tokens.count, tokens[at].text == "<" { at = skip(tokens, from: at, "<", ">") }
            if at < tokens.count, tokens[at].text == "(" { at = skip(tokens, from: at, "(", ")") }
            if at + 1 < tokens.count, tokens[at].text == ":" { interface.inherited.insert(tokens[at + 1].text, at: 0); at += 2 }
            if at < tokens.count, tokens[at].text == "<" {
                let end = skip(tokens, from: at, "<", ">")
                interface.inherited += tokens[at..<end].filter { $0.kind == .word }.map(\.text)
                at = end
            }
            if at < tokens.count, tokens[at].text == "{" {
                let end = skip(tokens, from: at, "{", "}")
                interface.properties.merge(variables(tokens[at..<end])) { first, _ in first }
                at = end
            }
            while at < tokens.count, tokens[at].text != "@end" {
                if tokens[at].text == "@property" {
                    let end = tokens[at...].firstIndex { $0.text == ";" } ?? tokens.count
                    interface.properties.merge(variables(tokens[at..<end])) { first, _ in first }
                    at = end
                } else { at += 1 }
            }
            found[name] = interface
        }
        return found
    }

    /// `Store *store`, `NSArray<Item *> *items`, `id<Store> store`
    private static func variables(_ tokens: ArraySlice<ObjCTokens.Token>) -> [String: String] {
        var found: [String: String] = [:]
        for at in tokens.indices where tokens[at].text == "*" {
            var name = at + 1
            while name < tokens.endIndex, ["_Nullable", "_Nonnull", "nullable", "nonnull", "const", "__strong", "__weak", "__block"].contains(tokens[name].text) { name += 1 }
            guard name < tokens.endIndex, tokens[name].kind == .word else { continue }
            var type = at - 1
            if type >= tokens.startIndex, tokens[type].text == ">" {
                var depth = 0
                while type >= tokens.startIndex {
                    if tokens[type].text == ">" { depth += 1 } else if tokens[type].text == "<" { depth -= 1 }
                    type -= 1
                    if depth == 0 { break }
                }
            }
            if type >= tokens.startIndex, tokens[type].kind == .word, tokens[type].text.first?.isUppercase == true { found[tokens[name].text] = tokens[type].text }
        }
        return found
    }

    /// The index after the mark that closes the one at `from`.
    private static func skip(_ tokens: [ObjCTokens.Token], from: Int, _ open: String, _ close: String) -> Int {
        var depth = 0, at = from
        while at < tokens.count {
            if tokens[at].kind == .mark { if tokens[at].text == open { depth += 1 } else if tokens[at].text == close { depth -= 1 } }
            at += 1
            if depth == 0 { break }
        }
        return at
    }

    // MARK: Declarations

    private mutating func read() {
        for (name, own) in Self.interfaces(tokens) {
            interfaces[name, default: ObjCInterface()].properties.merge(own.properties) { first, _ in first }
            let known = interfaces[name]!.inherited
            interfaces[name]!.inherited += own.inherited.filter { !known.contains($0) }
        }
        var at = 0, type: Int?
        while at < tokens.count {
            let token = tokens[at]
            switch token.text {
            case "@interface", "@protocol":
                // `@protocol A, B;` only names them.
                if token.text == "@protocol", at + 2 < tokens.count, [";", ","].contains(tokens[at + 2].text) { at += 2 } else { at = tokens[at...].firstIndex { $0.text == "@end" } ?? tokens.count }
            case "@implementation" where at + 1 < tokens.count:
                let name = tokens[at + 1], isCategory = at + 2 < tokens.count && tokens[at + 2].text == "(", end = tokens[at...].firstIndex { $0.text == "@end" } ?? tokens.count - 1
                let interface = interfaces[name.text]
                var made = Declaration(kind: isCategory ? .extension : .type, keyword: isCategory ? "extension" : "class", name: name.text, scope: [], parent: nil,
                                       lines: LineRange(start: token.start.line, end: tokens[end].end.line), namePosition: name.start, start: token.start, end: tokens[end].end, isPrivate: false)
                if !isCategory {
                    made.inherited = interface?.inherited.map { [$0] } ?? []
                    made.inheritedTexts = interface?.inherited ?? []
                    made.values = interface?.properties.mapValues { [$0] } ?? [:]
                    made.doc = source.docs[token.start.line].map(Self.short)
                }
                facts.declarations.append(made)
                type = facts.declarations.count - 1
                at += 2
                if isCategory { at = Self.skip(tokens, from: at, "(", ")") }
                if at < tokens.count, tokens[at].text == "{" { at = Self.skip(tokens, from: at, "{", "}") }
            case "@end": type = nil; at += 1
            case "-" where type != nil, "+" where type != nil: at = method(at, in: type!)
            case "{": at = Self.skip(tokens, from: at, "{", "}")
            case "(" where at > 0 && tokens[at - 1].kind == .word: at = function(at, in: type)
            default: at += 1
            }
        }
        for (trigger, selector) in selected {
            if let index = facts.declarations.firstIndex(where: { $0.selector == selector }) {
                // Written twice, it still starts in one way.
                if !facts.declarations[index].triggers.contains(where: { $0.kind == trigger.kind && $0.detail == trigger.detail }) {
                    var trigger = trigger
                    trigger.lines = facts.declarations[index].lines
                    facts.declarations[index].triggers.append(trigger)
                }
            }
        }
    }

    private static func short(_ doc: String) -> String { doc.range(of: ". ").map { String(doc[..<$0.lowerBound]) + "." } ?? doc }

    /// `- (void)load:(NSString *)name count:(int)count { … }`
    private mutating func method(_ start: Int, in type: Int) -> Int {
        var at = start + 1, isAction = false
        if at < tokens.count, tokens[at].text == "(" {
            let end = Self.skip(tokens, from: at, "(", ")")
            isAction = tokens[at..<end].contains { $0.text == "IBAction" }
            at = end
        }
        guard at < tokens.count, tokens[at].kind == .word else { return start + 1 }
        let name = tokens[at]
        var pieces: [String] = [], types: [String?] = [], values: [String: [String]] = [:]
        while at < tokens.count, tokens[at].text != "{", tokens[at].text != ";" {
            if at + 1 < tokens.count, tokens[at].kind == .word, tokens[at + 1].text == ":" || pieces.isEmpty && types.isEmpty {
                pieces.append(tokens[at].text)
                at += 1
                guard at < tokens.count, tokens[at].text == ":" else { continue }
                at += 1
                var given: String?
                if at < tokens.count, tokens[at].text == "(" {
                    let end = Self.skip(tokens, from: at, "(", ")")
                    given = tokens[at..<end].first { $0.kind == .word && $0.text.first?.isUppercase == true }?.text
                    at = end
                }
                while at < tokens.count, ["__unused", "nullable", "nonnull"].contains(tokens[at].text) { at += 1 }
                if at < tokens.count, tokens[at].kind == .word { if let given { values[tokens[at].text] = [given] }; at += 1 }
                types.append(given)
            } else { at += 1 }
        }
        guard at < tokens.count, tokens[at].text == "{" else { return at + 1 }
        let end = Self.skip(tokens, from: at, "{", "}"), selector = types.isEmpty ? pieces[0] : pieces.map { $0 + ":" }.joined()
        let names = Self.swiftNames(pieces, types), isInit = names.last?.base == "init"
        let labels = isInit ? names.last!.labels : types.indices.map { $0 == 0 ? "_" : pieces[$0] }, base = isInit ? "init" : pieces[0]
        var made = Declaration(kind: .function, keyword: isInit ? "init" : "func", name: "\(base)(\(labels.map { $0 + ":" }.joined()))", scope: facts.declarations[type].innerScope, parent: type,
                               lines: LineRange(start: tokens[start].start.line, end: tokens[end - 1].end.line), namePosition: name.start, start: tokens[start].start, end: tokens[end - 1].end,
                               isPrivate: false, doc: source.docs[tokens[start].start.line].map(Self.short), values: values, labels: labels)
        made.selector = selector
        made.otherNames = names
        let lines = made.lines
        if end - at > 2 {
            let seen = pieces.map { ["didReceiveNotificationResponse": "didReceive", "willPresentNotification": "willPresent", "openURL": "open", "continueUserActivity": "continue", "openURLContexts": "openURLContexts"][$0] ?? $0 }
            let called = types.isEmpty ? [] : ["_"] + seen.dropFirst()
            if let event = EventFinder.system(pieces[0], called, nil) { made.triggers = [Trigger(kind: .system, event: event.0, detail: event.1, lines: lines)] }
            else if let event = EventFinder.function(pieces[0], called, overrides: true) { made.triggers = [Trigger(kind: event.0, event: event.1, lines: lines)] }
        }
        if isAction {
            let titles = texts.actions[pieces[0]] ?? [], title = titles.count == 1 ? titles.first : nil
            made.controls.append(Control(tap: Tap(title: title, lines: lines, hint: title == nil ? .init(trigger: "IBAction", icon: nil, action: pieces[0] + "()") : nil)))
        }
        if ["didSelectRowAtIndexPath", "didSelectItemAtIndexPath"].contains(pieces.last) { made.controls.append(Control(tap: Tap(title: "A row in the list", lines: lines))) }
        facts.declarations.append(made)
        body(at..<end, of: facts.declarations.count - 1)
        return end
    }

    /// `static void draw(CGRect rect) { … }`, outside and inside classes. Not `foo(x);` and `typedef void (^Block)(int)`.
    private mutating func function(_ open: Int, in type: Int?) -> Int {
        let end = Self.skip(tokens, from: open, "(", ")"), name = tokens[open - 1]
        guard end < tokens.count, tokens[end].text == "{", open > 1, tokens[open - 2].kind == .word || tokens[open - 2].text == "*" else { return end }
        let close = Self.skip(tokens, from: end, "{", "}")
        var first = open - 1
        while first > 0, tokens[first - 1].kind == .word || ["*", "<", ">"].contains(tokens[first - 1].text), tokens[first - 1].text != "@end" { first -= 1 }
        let parameters = tokens[open..<end].count { $0.text == "," } + (end - open > 2 && tokens[open + 1].text != "void" ? 1 : 0)
        let labels = Array(repeating: "_", count: parameters), lines = LineRange(start: tokens[first].start.line, end: tokens[close - 1].end.line)
        var made = Declaration(kind: .function, keyword: "func", name: "\(name.text)(\(labels.map { $0 + ":" }.joined()))", scope: [], parent: type, lines: lines, namePosition: name.start,
                               start: tokens[first].start, end: tokens[close - 1].end, isPrivate: tokens[first..<open].contains { $0.text == "static" },
                               doc: source.docs[lines.start].map(Self.short), values: Self.variables(tokens[open..<end]).mapValues { [$0] }, labels: labels)
        // An app starts its delegate; any other `main` is the program.
        if name.text == "main", !tokens[end..<close].contains(where: { ["UIApplicationMain", "NSApplicationMain"].contains($0.text) }) {
            made.triggers = [Trigger(kind: .script, event: "main", detail: facts.path, lines: lines)]
        }
        facts.declarations.append(made)
        body(end..<close, of: facts.declarations.count - 1)
        return close
    }

    // MARK: Names

    /// How Swift sees a method: `initWithName:count:` is `init(name:count:)`, `loadItemsForUser:` is `loadItems(for:)` or `loadItems(forUser:)`.
    /// Which of them depends on rules of the compiler, so all that can be are given; the most likely is last.
    static func swiftNames(_ pieces: [String], _ types: [String?]) -> [(base: String, labels: [String])] {
        let first = pieces[0], rest = Array(pieces.dropFirst())
        guard !types.isEmpty else { return [(first, [])] }
        if let label = first.firstMatch(of: /^init(?:With)?([A-Z]\w*)$/)?.1 { return [("init", [lowered(String(label))] + rest)] }
        var found = [(base: first, labels: ["_"] + rest)]
        func pruned(_ name: String) -> String? {
            guard let type = types[0] else { return nil }
            // `addArticle:(WMFArticle *)` is `add(_:)`.
            let words = type.matches(of: /[A-Z]+(?![a-z])|[A-Z][a-z0-9]*/).map { String($0.output) }
            return words.indices.lazy.map { words[$0...].joined() }.first { name.hasSuffix($0) && name.count > $0.count }.map { String(name.dropLast($0.count)) }
        }
        if let base = pruned(first) { found.append((base, ["_"] + rest)) }
        if let split = first.matches(of: /(?:With|For|From|In|To|At|By|On|Of|Using|As|Into)(?=[A-Z]|$)/).last, split.range.lowerBound > first.startIndex {
            let base = String(first[..<split.range.lowerBound]), word = String(first[split.range]).lowercased(), end = String(first[split.range.upperBound...])
            found.append((base, [word + end] + rest))
            found.append((base, [word] + rest))
            if word == "with" { found.append((base, [lowered(end)] + rest)) }
        }
        return found
    }

    /// `URL` is `url`, `Name` is `name`, `URLString` is `urlString`.
    private static func lowered(_ name: String) -> String {
        let capitals = name.prefix { $0.isUppercase }
        return capitals.count == name.count || capitals.count <= 1 ? capitals.lowercased() + name.dropFirst(capitals.count) : capitals.dropLast().lowercased() + name.dropFirst(capitals.count - 1)
    }

    // MARK: What a method does

    private struct Message {
        /// The names before the method, or the class that `[[Store alloc] init]` and `[Store shared]` give.
        var receiver: [String] = []
        var pieces: [String] = []
        /// Tokens of each argument.
        var arguments: [Range<Int>] = []
        var isMade = false

        var selector: String { arguments.isEmpty ? pieces.first ?? "" : pieces.map { $0 + ":" }.joined() }
        func argument(_ names: String...) -> Range<Int>? { zip(pieces, arguments).first { piece, _ in names.contains(piece) }?.1 }
    }

    private static let keywords: Set<String> = ["if", "for", "while", "switch", "return", "sizeof", "typeof", "__typeof__", "@selector", "@encode", "@available", "@synchronized", "@catch", "@autoreleasepool", "else", "case", "do"]

    private mutating func body(_ range: Range<Int>, of owner: Int) {
        facts.declarations[owner].values.merge(Self.variables(tokens[range]).mapValues { [$0] }) { own, _ in own }
        for at in range {
            let token = tokens[at], next = at + 1 < range.upperBound ? tokens[at + 1].text : ""
            if token.text == "[", token.kind == .mark, let message = message(at, range.upperBound, owner) {
                record(message, at, owner)
            } else if token.kind == .word, next == "(", !Self.keywords.contains(token.text), token.text.first != "@", tokens[at - 1].text != "." {
                facts.uses.append(Use(kind: .call(labels: []), chain: [token.text], from: owner, scope: [], line: token.start.line))
                if let effect = SystemCalls.effect(type: nil, name: token.text, line: token.start.line, source: .syntax) { facts.declarations[owner].effects.append(effect) }
            } else if token.text == "@selector", next == "(" {
                facts.uses.append(Use(kind: .message(selector: tokens[(at + 2)..<max(at + 2, Self.skip(tokens, from: at + 1, "(", ")") - 1)].map(\.text).joined(), isPassed: true), chain: ["self"], from: owner,
                                      scope: facts.declarations[owner].scope, line: token.start.line))
            } else if token.kind == .word, token.text.first?.isUppercase == true {
                facts.uses.append(Use(kind: .reference, chain: [token.text], from: owner, scope: [], line: token.start.line))
            }
        }
    }

    /// `[receiver piece:argument piece:argument]`; nil for `items[0]` and `@[a, b]`.
    private func message(_ open: Int, _ limit: Int, _ owner: Int) -> Message? {
        if open > 0, tokens[open - 1].text == "@" || tokens[open - 1].text == "]" || tokens[open - 1].kind == .word && !Self.keywords.contains(tokens[open - 1].text) { return nil }
        let end = Self.skip(tokens, from: open, "[", "]") - 1
        guard end < limit, open + 2 <= end else { return nil }
        var found = Message(), at = open + 1
        // `(Store *)object` says the type; the name after it says who.
        while at < end, tokens[at].text == "(" {
            let close = Self.skip(tokens, from: at, "(", ")")
            if close >= end || tokens[close].kind == .word && close + 1 == end || close + 1 < end && tokens[close].kind == .word && tokens[close + 1].text == ":" {
                // `[(Store *)object load]`: the type is inside.
                found.receiver = Self.variables(tokens[at..<close]).values.first.map { [$0] } ?? tokens[at..<close].first { $0.kind == .word && $0.text.first?.isUppercase == true }.map { [$0.text] } ?? []
                at = close
                break
            }
            at = close
        }
        if at < end, tokens[at].text == "[" {
            if let inner = message(at, limit, owner) {
                (found.receiver, found.isMade) = given(by: inner)
            }
            at = Self.skip(tokens, from: at, "[", "]")
        } else if at < end, tokens[at].kind == .word, found.receiver.isEmpty {
            found.receiver = [tokens[at].text]
            at += 1
        } else if at < end, tokens[at].text == "@" || tokens[at].kind == .string {
            at += tokens[at].text == "@" ? 2 : 1
        }
        while at + 1 < end, tokens[at].text == ".", tokens[at + 1].kind == .word { found.receiver.append(tokens[at + 1].text); at += 2 }
        if at < end, tokens[at].text == "[" { found.receiver = []; at = Self.skip(tokens, from: at, "[", "]") }
        guard at < end, tokens[at].kind == .word else { return nil }
        if at + 1 == end { found.pieces = [tokens[at].text]; return found }
        while at + 1 < end, tokens[at].kind == .word, tokens[at + 1].text == ":" {
            found.pieces.append(tokens[at].text)
            let from = at + 2
            at = from
            var questions = 0
            while at < end {
                switch tokens[at].text {
                case "[" where tokens[at].kind == .mark: at = Self.skip(tokens, from: at, "[", "]"); continue
                case "(" where tokens[at].kind == .mark: at = Self.skip(tokens, from: at, "(", ")"); continue
                case "{" where tokens[at].kind == .mark: at = Self.skip(tokens, from: at, "{", "}"); continue
                case "?": questions += 1
                case ":": questions -= 1
                default: break
                }
                if at > from, tokens[at].kind == .word, at + 1 < end, tokens[at + 1].text == ":", questions == 0, tokens[at - 1].text != "?" { break }
                at += 1
            }
            found.arguments.append(from..<at)
        }
        return found.pieces.isEmpty ? nil : found
    }

    /// The class of what a message gives, as far as its name says.
    private func given(by message: Message) -> (receiver: [String], isMade: Bool) {
        guard let first = message.receiver.first, let name = message.pieces.first else { return ([], false) }
        if name == "alloc" || name == "new" { return ([first], name == "alloc") }
        if name.hasPrefix("init") { return (message.receiver, false) }
        // `[Store shared]`, `[NSUserDefaults standardUserDefaults]`
        if first.first?.isUppercase == true, message.receiver.count == 1, name.contains(/^(shared|default|standard|main|current|general)/) { return ([first], false) }
        // `[self store]` is `self.store`.
        return message.arguments.isEmpty ? (message.receiver + [name], false) : ([], false)
    }

    private mutating func record(_ message: Message, _ open: Int, _ owner: Int) {
        let token = tokens[open], line = token.start.line, scope = facts.declarations[owner].scope, name = message.pieces[0]
        func use(_ kind: Use.Kind, _ chain: [String]) { facts.uses.append(Use(kind: kind, chain: chain, from: owner, scope: scope, line: line)) }
        let isType = message.receiver.count == 1 && message.receiver[0].first?.isUppercase == true

        if name == "new" && isType || message.isMade && name.hasPrefix("init") {
            let types = message.arguments.map { _ in String?.none }
            use(.call(labels: Self.swiftNames(message.pieces, types).last?.labels ?? []), message.receiver)
        } else if !message.receiver.isEmpty, name != "alloc" {
            use(.message(selector: message.selector, isPassed: false), message.receiver)
        }

        // What it does outside the code.
        if let type = typeName(message.receiver, owner), let effect = Self.effect(type, message.pieces, line) { facts.declarations[owner].effects.append(effect) }

        // Which screen it opens.
        for (piece, argument) in zip(message.pieces, message.arguments) {
            let via = ["pushViewController": "push", "presentViewController": "present", "showViewController": "show", "showDetailViewController": "show", "initWithRootViewController": "root", "setRootViewController": "root"][piece]
            if let via, let type = typeName(argument, owner) { use(.navigates(via: via), [type]) }
        }

        let selector = message.argument("selector", "action").flatMap(selector)
        let at = LineRange(start: line, end: tokens[Self.skip(tokens, from: open, "[", "]") - 1].end.line)
        func block(_ range: Range<Int>?) -> LineRange? {
            guard let range, let brace = range.first(where: { tokens[$0].text == "{" }) else { return nil }
            let end = Self.skip(tokens, from: brace, "{", "}")
            return end - brace > 2 ? LineRange(start: tokens[brace + 1].start.line, end: tokens[end - 2].end.line) : nil
        }

        switch name {
        case "addObserver":
            guard let selector = message.argument("selector").flatMap(self.selector), let written = message.argument("name") else { break }
            let notification = notification(written)
            selected.append((Trigger(kind: notification.kind, event: notification.event, detail: notification.detail, lines: at), selector))
        case "addObserverForName":
            guard let lines = block(message.argument("usingBlock")) else { break }
            let notification = notification(message.arguments[0])
            facts.declarations[owner].triggers.append(Trigger(kind: notification.kind, event: notification.event, detail: notification.detail, lines: lines))
        case "scheduledTimerWithTimeInterval":
            guard let repeats = message.argument("repeats"), !tokens[repeats].contains(where: { ["NO", "false"].contains($0.text) }) else { break }
            let every = tokens[message.arguments[0]].map(\.text).joined()
            if let selector { selected.append((Trigger(kind: .timer, event: "Timer", detail: every, lines: at), selector)) } else if let lines = block(message.argument("block")) {
                facts.declarations[owner].triggers.append(Trigger(kind: .timer, event: "Timer", detail: every, lines: lines))
            }
        case "actionWithTitle":
            guard let lines = block(message.argument("handler")) else { break }
            facts.declarations[owner].controls.append(Control(tap: Tap(title: title(message.arguments[0]), lines: lines)))
        default:
            // `[button addTarget:self action:@selector(save) forControlEvents:…]`, `[[UIBarButtonItem alloc] initWithTitle:… target:self action:@selector(save)]`
            guard let selector = message.argument("action").flatMap(self.selector) else { break }
            let function = String(selector.prefix { $0 != ":" })
            if let made = message.receiver.first, made.contains(/^(UI|NS)(Pan|Swipe|Pinch|Rotation|ScreenEdgePan|Magnification)GestureRecognizer$/) { selected.append((Trigger(kind: .gesture, event: made, lines: at), selector)); break }
            let written = zip(message.pieces, message.arguments).first { $0.0.hasSuffix("Title") }?.1
            let item = message.argument("initWithBarButtonSystemItem").flatMap { tokens[$0].last?.text.replacing("UIBarButtonSystemItem", with: "") }
            let title = written.flatMap(title) ?? item, action = tokens[message.argument("action")!.lowerBound].start.line
            facts.declarations[owner].controls.append(Control(tap: Tap(title: title, lines: LineRange(start: action, end: action), hint: title == nil ? .init(trigger: "selector", icon: nil, action: function + "()") : nil)))
        }
    }

    /// `@selector(save:)`
    private func selector(_ range: Range<Int>) -> String? {
        guard range.count >= 4, tokens[range.lowerBound].text == "@selector" else { return nil }
        return tokens[(range.lowerBound + 2)..<(Self.skip(tokens, from: range.lowerBound + 1, "(", ")") - 1)].map(\.text).joined()
    }

    /// `@"Save"`, `NSLocalizedString(@"save", nil)`, `WMFLocalizedStringWithDefaultValue(@"save-key", nil, nil, @"Save", @"a comment")`
    private func title(_ range: Range<Int>) -> String? {
        let written = tokens[range].filter { $0.kind == .string }.map(\.text)
        guard let first = written.first else { return nil }
        return texts.strings[first] ?? (tokens[range].contains { $0.text.contains("DefaultValue") } && written.count > 1 ? written[1] : first)
    }

    private func notification(_ range: Range<Int>) -> (kind: Trigger.Kind, event: String, detail: String?) {
        // `UIApplicationDidEnterBackgroundNotification` is `UIApplication.didEnterBackgroundNotification`.
        EventFinder.notification(tokens[range].map(\.text).joined().replacing(/^((?:UI|NS)(?:Application|Scene))([A-Z])/) { "\($0.1).\($0.2.lowercased())" })
    }

    /// The class of an expression or of a chain of names, when the file or a header says it.
    private func typeName(_ range: Range<Int>, _ owner: Int) -> String? {
        if tokens[range.lowerBound].text == "[" { return message(range.lowerBound, range.upperBound, owner).map { given(by: $0).receiver }.flatMap { typeName($0, owner) } }
        return range.contains { tokens[$0].kind == .mark && tokens[$0].text != "." } ? nil : typeName(tokens[range].filter { $0.kind == .word }.map(\.text), owner)
    }

    private func typeName(_ chain: [String], _ owner: Int) -> String? {
        guard let first = chain.first else { return nil }
        let own = facts.declarations[owner].scope.last
        func property(_ type: String?, _ name: String) -> String? {
            let known = type.flatMap { interfaces[$0]?.properties }
            return known?[name] ?? (name.hasPrefix("_") ? known?[String(name.dropFirst())] : known?["_" + name])
        }
        var type = first == "self" ? own : facts.declarations[owner].values[first]?.first ?? property(own, first) ?? (first.first?.isUppercase == true ? first : nil)
        for name in chain.dropFirst() { type = name.contains(/^(shared|default|standard|main|current|general)/) && first.first?.isUppercase == true ? type : property(type, name) }
        return type
    }

    private static func effect(_ type: String, _ pieces: [String], _ line: Int) -> Effect? {
        let name = pieces[0]
        if type == "NSManagedObjectContext" {
            let reads = ["executeFetchRequest", "countForFetchRequest", "existingObjectWithID", "objectWithID"], writes = ["save", "deleteObject", "insertObject", "executeRequest"]
            return reads.contains(name) ? Effect(kind: .database, what: "read \(name)", line: line, source: .syntax) : writes.contains(name) ? Effect(kind: .database, what: "write \(name)", line: line, source: .syntax) : nil
        }
        return SystemCalls.effect(type: type, selector: name, line: line, source: .syntax)
    }
}
