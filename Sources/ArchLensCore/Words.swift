import Foundation

/// Plain English made from names in code. The same name always gives the same words, and nothing is added that the name does not say.
package enum Words {
    /// `OBSClientState` as `OBS`, `client`, `state`.
    package static func split(_ name: String) -> [String] {
        if let known = lock.withLock({ known[name] }) { return known }
        let words = cut(name)
        lock.withLock { known[name] = words }
        return words
    }
    /// The same few thousand names come back many times, and at every reload.
    nonisolated(unsafe) private static var known: [String: [String]] = [:]
    private static let lock = NSLock()

    private static func cut(_ name: String) -> [String] {
        let bare = name.prefix { $0 != "(" }.split(separator: ".").last.map(String.init) ?? name
        let words = bare.replacing(/([a-z0-9])([A-Z])/) { "\($0.1) \($0.2)" }.replacing(/([A-Z])((?!.s(?![a-z]))[A-Z][a-z])/) { "\($0.1) \($0.2)" }
            .split { " _-+`$".contains($0) }.map(String.init)
        var found: [String] = []
        for word in words {
            // `i` + `Pad`, `mac` + `OS`, `FL` + `Studio`.
            if let last = found.last, let joined = names["\(last)\(word)".lowercased()] { found[found.count - 1] = joined; continue }
            // `IDs` too.
            let letters = word.count > 2 && word.hasSuffix("s") ? word.dropLast() : word[...], isAcronym = word.count > 1 && letters.allSatisfy { $0.isUppercase || $0.isNumber }
            found.append(names[word.lowercased()] ?? (isAcronym ? word : swaps[word.lowercased()] ?? word.lowercased()))
        }
        return found
    }

    /// Written with their own capitals.
    private static let names: [String: String] = Dictionary(uniqueKeysWithValues: [
        "iPad", "iPhone", "iOS", "macOS", "Mac", "FL Studio", "Claude", "Codex", "Ableton", "Antigravity", "AirPods", "Xcode", "Apple", "Bluetooth",
        "GitHub", "Google", "Safari", "Siri", "Spotify", "YouTube", "Slack", "Zoom", "MIDI", "OBS", "QR", "VPN", "URL", "PDF", "ID",
    ].map { ($0.lowercased().replacing(" ", with: ""), $0) })
    private static let swaps = ["config": "settings", "configuration": "settings", "prefs": "settings", "preferences": "settings", "info": "details",
                                "auth": "sign-in", "img": "picture", "btn": "button", "nav": "navigation", "msg": "message"]

    package static func capitalized(_ text: String) -> String {
        // "iPad" keeps its small i.
        guard let first = text.split(separator: " ").first, first.dropFirst().allSatisfy({ !$0.isUppercase }) || first.first!.isUppercase else { return text }
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    private static let viewWords: Set<String> = ["view", "screen", "sheet", "overlay"]

    /// `PageEditorView` is `Page editor`.
    package static func thing(_ name: String, isScreen: Bool = false) -> String {
        var words = split(name)
        // `ArticleViewController` is the article.
        if isScreen, words.count > 2, words.last == "controller", ["view", "window"].contains(words[words.count - 2]) { words.removeLast() }
        if isScreen, words.count > 1, viewWords.contains(words.last!) || words.last == "window" && name.hasSuffix("Controller") { words.removeLast() }
        if isScreen, words == ["content"] { return "Main screen" }
        return capitalized(words.joined(separator: " "))
    }

    // MARK: Actions

    /// Verbs that take an object, with the plain word to use.
    private static let verbs: [String: String] = {
        var found = Dictionary(uniqueKeysWithValues: """
            add allow apply ask answer build calibrate cancel change check choose clean clear close commit connect copy count create cut decode delete deny disable disconnect download draw drop \
            edit enable encode end enter find finish follow forget get hide import install join keep launch leave listen load lock log make mark measure merge migrate move \
            mute notify open pair paste pause pick place play post press print publish quit read recenter receive record refresh release reload remember remove rename renew repair \
            replace reply request reset resize resolve restart restore resume retry return run save scan schedule scroll search select send set share show sign skip \
            sleep sort start stop store switch sync take tap test toggle track turn undo unlock unpair update upload use validate verify wait watch write zoom
            """.split(separator: " ").map { (String($0), String($0)) })
        found.merge(["fetch": "get", "dismiss": "close", "persist": "save", "render": "draw", "parse": "read", "handle": "respond to", "prune": "clean up",
                     "process": "work through", "perform": "carry out", "execute": "run", "present": "show", "enqueue": "queue", "append": "add", "insert": "add",
                     "terminate": "stop", "invalidate": "cancel", "revoke": "withdraw", "register": "sign up", "fail": "report a problem with"]) { $1 }
        return found
    }()
    private static let notObjects: Set<String> = ["for", "from", "to", "in", "on", "off", "at", "by", "with", "if", "when", "all", "every", "again", "now", "up", "down",
                                                  "out", "back", "next", "first", "last", "as", "new", "after", "before", "until", "needed"]

    /// `connectionLost` tells about something, it does not do it.
    private static let happened: Set<String> = ["lost", "changed", "ended", "started", "finished", "failed", "received", "completed", "closed", "opened", "connected", "disconnected", "appeared"]

    /// What a function does, to follow a subject (`renews the token`) or to stand alone (`Renew the token`).
    /// A name without a known verb only says what it is about.
    static func action(_ name: String, thirdPerson: Bool) -> String {
        func say(_ verb: String, _ rest: String) -> String {
            var words = verb.split(separator: " ").map(String.init)
            if thirdPerson { words[0] = inflected(words[0]) }
            return (words + (rest.isEmpty ? [] : [rest])).joined(separator: " ")
        }
        var words = split(name)
        guard let first = words.first else { return say("run", "this step") }
        if first == "init" { return say("set up", "this part") }
        if ["did", "will", "on"].contains(first), words.count > 1 { return say("respond to", "“\(words.dropFirst().joined(separator: " "))”") }
        if ["is", "has", "can", "should", "needs"].contains(first) { return say("check", "“\(words.joined(separator: " "))”") }
        if verbs[first] == nil, words.count > 1, happened.contains(words.last!) { return say("respond to", "“\(words.joined(separator: " "))”") }
        guard let verb = verbs[first] else { return words.count == 1 ? say("run", "“\(first)”") : say("work on", "the " + words.joined(separator: " ")) }
        words.removeFirst()
        guard let object = words.first else { return say(verb, "") }
        if object == "new", words.count > 1, words.last?.hasSuffix("s") == false { return say(verb, "a " + words.joined(separator: " ")) }
        // `pressDown`, `sendAll` and `openNew` need no "the".
        let isName = words.count == 1 && object.first!.isUppercase && object != "ID" && object != "URL"
        return say(verb, (notObjects.contains(object) || isName ? "" : "the ") + words.joined(separator: " "))
    }

    private static func inflected(_ verb: String) -> String {
        if verb.hasSuffix("y"), let before = verb.dropLast().last, !"aeiou".contains(before) { return verb.dropLast() + "ies" }
        return verb + (["s", "x", "z", "ch", "sh", "o"].contains { verb.hasSuffix($0) } ? "es" : "s")
    }

    private static let standard: Set<String> = ["Button", "Toggle", "Slider", "Picker", "Stepper", "TextField", "SecureField", "DatePicker", "ColorPicker"]

    /// A control without a text, from the first thing it does: `press(.transport(.tempoUp))` is `Tempo up`.
    /// When that says too little, from its icon or the function that makes it: `place`.
    static func tap(_ tap: Tap, in place: Node) -> String {
        let trigger = tap.hint?.trigger ?? "Button"
        let gesture = ["onTapGesture": "Tap", "onLongPressGesture": "Long press", "onSubmit": "Return key", "refreshable": "Pull to refresh", "onEnded": "Drag"][trigger]
        func with(_ text: String) -> String { gesture.map { "\($0): \(text.prefix(1).lowercased() + text.dropFirst())" } ?? capitalized(text) }
        // `didTapSaveButton(_:)` is what the save button runs.
        if ["IBAction", "selector"].contains(trigger), let name = tap.hint?.action {
            let words = split(name), about = words.filter { !["did", "handle", "on", "tap", "tapped", "press", "pressed", "click", "clicked", "touch", "touched", "button", "action"].contains($0) }
            if !about.isEmpty { return capitalized(about.joined(separator: " ")) }
            return capitalized(words.joined(separator: " "))
        }
        if var action = tap.hint?.action {
            // The most exact choice passed on says what the button is for.
            if action.contains("(."), !action.contains(":"), let choice = action.matches(of: /\.([a-z]\w{2,})(?=\)|,)/).last, choice.1 != "end" { return with(thing(String(choice.1))) }
            if let target = action.firstRange(of: " = ") { return with("change “\(split(String(action[..<target.lowerBound])).joined(separator: " "))”") }
            // `onSelect(tab)` is how a view says "select".
            let called = action.prefix { $0 != "(" }.split(separator: ".").last.map(String.init) ?? action
            action = called.firstMatch(of: /^on([A-Z].*)/).map { $0.1.prefix(1).lowercased() + $0.1.dropFirst() } ?? called
            if split(action).count > 1 { return with(Self.action(action, thirdPerson: false)) }
            if !["press", "tap", "set", "action", "ended", "end", "change", "drag", "apply", "part"].contains(action), verbs[action] != nil { return with(Self.action(action, thirdPerson: false)) }
        }
        if let icon = tap.hint?.icon { return with(split(icon.replacing(/\.(fill|circle|square)/, with: "")).joined(separator: " ") + " button") }
        if place.kind == .function, !["body", "drag"].contains(where: { place.name.hasPrefix($0 + "(") }) { return with(thing(place.name)) }
        if gesture == nil, !standard.contains(trigger) { return thing(trigger, isScreen: true) }
        return "\(gesture ?? trigger) on line \(tap.lines.start)"
    }

    // MARK: Text written by people

    /// A comment that a reader without coding knowledge can follow, or nil.
    static func plain(_ doc: String?) -> String? {
        guard let doc, (12...140).contains(doc.count), doc.first?.isUppercase == true, !doc.contains(/^[^()]*\([^()]*$|[`_{}\[\]<>=‖]|\(\)|\w\(|https?:|\d\.\d|e\.g\.$|:$/) else { return nil }
        for word in doc.split(whereSeparator: { !$0.isLetter }).map(String.init) {
            let isCamel = word.contains(/[a-z][A-Z]/) && names[word.lowercased()] == nil && !word.hasSuffix("OS")
            if isCamel || jargon.contains(word.lowercased()) { return nil }
        }
        return doc.hasSuffix(".") ? doc : doc + "."
    }
    private static let jargon: Set<String> = Set("""
        api json struct class enum actor thread callback closure async await nil null init utf tcp udp tls http https hash byte bytes buffer socket payload protocol \
        parser regex boolean string strings array index pointer sysex ascii hex schema parameter parameters instance subclass delegate singleton mutex queue stdin stdout \
        sha ecdsa frame header cgevent swiftui appkit uikit bundle enclave binary decoder encoder runtime compiler main idempotent dto wcag websocket token tokens host \
        repo cli daemon osc cpu argument arguments property properties config
        """.split(separator: " ").map(String.init))

    /// The first two sentences of a readme, without its markup.
    static func summary(_ readme: String) -> String? {
        var isCode = false, paragraph: [Substring] = []
        for line in readme.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("```") { isCode.toggle(); continue }
            if isCode { continue }
            let isText = line.first.map { $0.isLetter || "*_[\"`".contains($0) } ?? false
            if isText && !line.hasPrefix("[!") || !paragraph.isEmpty && !line.isEmpty && !line.hasPrefix("#") { paragraph.append(line) } else if !paragraph.isEmpty { break }
        }
        let text = paragraph.joined(separator: " ").replacing(/!?\[([^\]]*)\]\([^)]*\)/) { String($0.1) }.replacing(/\*\*|__|`/, with: "")
        guard text.count > 20 else { return nil }
        var sentences: [String] = [], rest = text[...]
        while sentences.count < 2, let end = rest.firstMatch(of: /[.!?](?=\s+[A-ZÇĞİÖŞÜ])/) {
            sentences.append(String(rest[..<end.range.upperBound]))
            rest = rest[end.range.upperBound...].drop { $0 == " " }
        }
        if sentences.count < 2, !rest.isEmpty { sentences.append(String(rest)) }
        return sentences.joined(separator: " ")
    }
}
