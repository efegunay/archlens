import ArchLensCore

/// `if not proxy` in plain words: there is no proxy.
struct Conditions {
    /// Names that are somewhere set to True or False: these are on or off, the others are there or not.
    var flags: Set<String>

    /// Nil when the words would say less than the code.
    func say(_ condition: Syntax) -> String? {
        if condition.type == "false" || condition.text == "0" { return "Never, it is switched off in the code" }
        var parts = 0
        guard let said = say(condition, true, &parts), parts <= 2 else { return nil }
        return "If " + said
    }

    private func say(_ node: Syntax, _ isTrue: Bool, _ parts: inout Int) -> String? {
        switch node.type {
        case "parenthesized_expression", "await": return node.children.first.flatMap { say($0, isTrue, &parts) }
        case "not_operator": return node["argument"].flatMap { say($0, !isTrue, &parts) }
        case "boolean_operator":
            guard let left = node["left"], let right = node["right"], let first = say(left, isTrue, &parts), let second = say(right, isTrue, &parts) else { return nil }
            return first == second ? first : first + ((node["operator"]?.text == "and") == isTrue ? " and " : " or ") + second
        default:
            parts += 1
            return switch node.type {
            case "identifier", "attribute": state(of: node, isTrue)
            case "comparison_operator": compare(node, isTrue)
            case "call": ask(node, isTrue)
            default: nil
            }
        }
    }

    /// The last name, when it says something in words.
    private func name(_ node: Syntax) -> String? {
        let name = node.type == "attribute" ? node["attribute"]?.text : node.type == "identifier" ? node.text : nil
        return name.flatMap { $0.count > 2 && Words.split($0).last?.count ?? 0 > 1 ? $0 : nil }
    }

    private func words(_ name: String) -> String { Words.split(name).joined(separator: " ") }

    private func isFlag(_ name: String) -> Bool {
        flags.contains(name) || name.contains(/^_?(use|should|enable|enabled|force|skip|stop|debug|verbose|dry|allow|ignore|no|with|only|out)(_|$)/)
            // `uploaded`, `cache_used`, not `feed`.
            || name.contains(/[a-z]{2}ed$/) && !name.contains(/(^|_)(\w?(feed|seed|need|deed|weed)|speed|embed|shed|sled|bed)$/)
    }

    private static let masses: Set<String> = ["data", "text", "html", "json", "xml", "content", "output", "input", "stock", "access", "money", "time", "details", "settings", "metadata", "source", "args", "kwargs"]

    private func exists(_ name: String, _ isTrue: Bool) -> String {
        let noun = words(name), last = noun.split(separator: " ").last.map(String.init) ?? noun
        let isMany = last.hasSuffix("s") && !["ss", "us", "is"].contains(where: last.hasSuffix)
        if isMany { return isTrue ? "there are \(noun)" : "there are no \(noun)" }
        if !isTrue { return "there is no \(noun)" }
        return Self.masses.contains(last) ? "there is \(noun)" : "there is \("aeio".contains(noun.lowercased().first ?? "x") ? "an" : "a") \(noun)"
    }

    /// `is_open`, `has_rows`: the name is a question already.
    private func answer(_ name: String, _ isTrue: Bool) -> String? {
        let all = Words.split(name), rest = all.dropFirst().joined(separator: " ")
        guard !rest.isEmpty else { return nil }
        return switch all[0] {
        case "is": "it is \(isTrue ? "" : "not ")\(rest)"
        case "has": isTrue ? "it has \(rest)" : "it does not have \(rest)"
        case "can": isTrue ? "it can \(rest)" : "it cannot \(rest)"
        default: nil
        }
    }

    private func state(of node: Syntax, _ isTrue: Bool) -> String? {
        guard let name = name(node) else { return nil }
        if name.contains(/(?i)(^|_)(error|exception)$/) { return isTrue ? "something goes wrong" : "nothing goes wrong" }
        return answer(name, isTrue) ?? (isFlag(name) ? "“\(words(name))” is \(isTrue ? "on" : "off")" : exists(name, isTrue))
    }

    private func ask(_ node: Syntax, _ isTrue: Bool) -> String? {
        guard let function = node["function"], let asked = name(function) else { return nil }
        let arguments = node["arguments"]?.children ?? [], holder = function["object"]
        switch asked {
        case "exists", "isfile", "isdir", "is_file", "is_dir":
            guard let subject = (arguments.first ?? holder).flatMap(name), !function.text.contains("objects") else { return nil }
            return "the \(words(subject)) \(isTrue ? "exists" : "does not exist")"
        case "startswith", "endswith":
            guard let subject = holder.flatMap(name), let text = arguments.first.flatMap(value) else { return nil }
            let verb = asked == "startswith" ? "start" : "end"
            return "the \(words(subject)) \(isTrue ? verb + "s" : "does not \(verb)") with \(text)"
        default: return answer(asked, isTrue)
        }
    }

    /// A value that is written there: `“1”`, `LOCAL`.
    private func value(_ node: Syntax) -> String? {
        switch node.type {
        case "string":
            let parts = node.children.filter { $0.type != "string_start" && $0.type != "string_end" }
            guard parts.allSatisfy({ $0.type == "string_content" }) else { return nil }
            let text = parts.map(\.text).joined()
            return text.isEmpty ? "empty" : text.contains("\\") || text.count > 40 ? nil : "“\(text)”"
        case "integer", "float": return node.text
        case "none": return "empty"
        // A constant.
        case "identifier", "attribute": return (node["attribute"] ?? node).text.wholeMatch(of: /[A-Z][A-Z0-9_]+/).map { String($0.output) }
        default: return nil
        }
    }

    private static let systems = ["“Linux”": "Linux", "“linux”": "Linux", "“linux2”": "Linux", "“Darwin”": "a Mac", "“darwin”": "a Mac", "“Windows”": "Windows", "“win32”": "Windows", "“nt”": "Windows"]

    private func compare(_ node: Syntax, _ isTrue: Bool) -> String? {
        let sides = node.children
        guard sides.count == 2 else { return nil }
        let (left, right) = (sides[0], sides[1]), sign = node.all.filter { $0.start >= left.end && $0.end <= right.start }.map(\.text).joined(separator: " ")
        let isSame = ["==", "is", "in"].contains(sign) == isTrue
        if ["==", "!=", "is", "is not"].contains(sign) {
            if right.type == "true" || right.type == "false" { return state(of: left, isSame == (right.type == "true")) }
            if right.type == "none" { return name(left).map { isFlag($0) || answer($0, true) != nil ? "“\(words($0))” is \(isSame ? "not set" : "set")" : exists($0, !isSame) } }
        }
        if ["platform.system()", "sys.platform", "os.name", "platform"].contains(left.text) {
            let found = (right.type == "string" ? [right] : right.children).map { value($0).flatMap { Self.systems[$0] } }
            guard ["==", "!=", "in", "not in"].contains(sign), !found.isEmpty, !found.contains(nil) else { return nil }
            return "it \(isSame ? "runs" : "does not run") on \(found.compactMap { $0 }.joined(separator: " or "))"
        }
        // `len(rows) > 0`
        if left.type == "call", left["function"]?.text == "len", let list = left["arguments"]?.children.first.flatMap(name), right.type == "integer" {
            let noun = words(list), count = right.text
            guard noun.hasSuffix("s") else { return nil }
            switch (sign, count, isTrue) {
            case ("==", "0", _), ("<", "1", _): return exists(list, !isTrue)
            case (">", "0", _), (">=", "1", _), ("!=", "0", _): return exists(list, isTrue)
            case ("==", _, _), ("!=", _, _): return "the number of \(noun) is \(isSame ? "" : "not ")\(count)"
            default: return Self.limits(sign, isTrue).map { "there are \($0 == "less than" ? "fewer than" : $0) \(count) \(noun)" }
            }
        }
        guard let asked = name(left) else { return nil }
        let subject = isFlag(asked) ? "“\(words(asked))”" : "the " + words(asked)
        switch sign {
        case "==", "!=": return value(right).map { "\(subject) is \(isSame ? "" : "not ")\($0)" }
        case "in", "not in":
            guard ["list", "tuple", "set"].contains(right.type) else { return nil }
            let all = right.children.map(value), known = all.compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            return all.contains(nil) || known.isEmpty || known.count > 3 ? nil : "\(subject) is \(isSame ? "" : "not ")\(known.joined(separator: " or "))"
        case ">", "<", ">=", "<=":
            guard let limit = value(right), right.type != "string", right.type != "none" else { return nil }
            return Self.limits(sign, isTrue).map { "\(subject) is \($0) \(limit)" }
        default: return nil
        }
    }

    private static func limits(_ sign: String, _ isTrue: Bool) -> String? {
        switch (sign, isTrue) {
        case (">", true), ("<=", false): "more than"
        case (">=", true), ("<", false): "at least"
        case ("<", true), (">=", false): "less than"
        case ("<=", true), (">", false): "at most"
        default: nil
        }
    }
}
