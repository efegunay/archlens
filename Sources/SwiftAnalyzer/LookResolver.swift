import ArchLensCore

/// Finds the text, icon and part of the screen of each control. A control in a helper such as `iconButton(_ key:)`
/// is as many controls as there are calls to it.
/// shortcut: helpers are matched by name in their module or type; use the resolved call if the wrong one shows.
final class LookResolver {
    private enum Atom: Hashable {
        case text(String)
        case member(type: String?, String)
        case record([String: [Atom]])
    }
    private struct Context {
        var values: [String: [Atom]] = [:]
        var title: String?
        var builder: String?
    }
    private struct Key: Hashable { var file: Int, declaration: Int }

    private let files: [(facts: FileFacts, module: String)]
    private var formulas: [String: [Formula]] = [:]
    /// Cases by enum.
    private var cases: [String: [String]] = [:]
    private var calls: [String: [(file: Int, call: HelperCall)]] = [:]
    private var contexts: [Key: [Context]] = [:]
    private var open: Set<Key> = []
    private static let most = 80

    init(_ files: [(facts: FileFacts, module: String)]) {
        self.files = files
        for (file, entry) in files.enumerated() {
            for formula in entry.facts.formulas { formulas[formula.name, default: []].append(formula) }
            for call in entry.facts.helperCalls { calls[call.callee, default: []].append((file, call)) }
            for declaration in entry.facts.declarations where declaration.keyword == "enum" {
                cases[declaration.name.components(separatedBy: ".").last!, default: []] += declaration.members.filter { $0.isCase == true }.map(\.name)
            }
        }
    }

    func taps(_ control: Control, declaration: Int, file: Int) -> [Tap] {
        let look = control.look, type = typeName(declaration, file)
        var found: [Tap] = []
        for context in contexts(declaration, file) {
            for context in spread(context, look.place, declaration, file) {
                func texts(_ value: Value?) -> [Atom] { value.map { resolve($0, context.values, type, locals(declaration, file)) } ?? [] }
                func words(_ value: Value?) -> String? {
                    var parts: [String] = []
                    for case .text(let text) in texts(value) where text.contains(where: { $0.isLetter || $0.isNumber }) && !parts.contains(text) { parts.append(text) }
                    return parts.isEmpty ? nil : parts.prefix(2).joined(separator: " / ")
                }
                var tap = control.tap
                let passed = look.passes.flatMap { texts($0) }.compactMap { if case .member(_, let name) = $0 { name } else { nil } }
                let spoken = words(look.spoken)
                if look.isRarelyNamed, let spoken { tap.title = spoken }
                if tap.title == nil {
                    // Only a choice that comes from outside names a shared button: of a button on its own, the hint already says it.
                    tap.title = words(look.title) ?? spoken ?? (context.values.isEmpty ? nil : passed.last.map { Words.capitalized(Words.thing($0)) })
                }
                for case .text(let name) in texts(look.icon) where !name.contains("…") && !name.isEmpty { tap.icon = name; break }
                if tap.title != nil { tap.hint = nil } else if tap.icon != nil, tap.hint?.icon == nil { tap.hint?.icon = tap.icon }
                tap.isIconOnly = look.isBare && tap.icon != nil ? true : nil
                let builders = [look.place.builder, context.builder].compactMap { $0 }.compactMap(Self.part)
                tap.section = look.place.title ?? context.title ?? builders.first
                let keywords = Set(passed + [look.runs, spoken == tap.title ? nil : spoken].compactMap { $0 }).subtracting(["tap", "press", "action", "perform", "send", "run", "toggle", "handler", "onTap"])
                tap.keywords = keywords.isEmpty ? nil : keywords.sorted()
                if !found.contains(tap) { found.append(tap) }
            }
        }
        // Those that still have no name of their own are one control again.
        let named = found.filter { $0.title != nil }
        if found.count > 1, named.isEmpty {
            var only = found[0]
            if Set(found.map(\.icon)).count > 1 { only.icon = control.tap.hint?.icon; only.hint = control.tap.hint }
            if Set(found.map(\.section)).count > 1 { only.section = nil }
            return [only]
        }
        return named.isEmpty ? found : named
    }

    /// `setUpToolbar` builds the toolbar. A single button or row is not a part of a screen.
    private static func part(_ builder: String) -> String? {
        var words = Words.split(builder)
        if ["make", "setup", "set", "configure", "create", "build"].contains(words.first) { words.removeFirst() }
        if words.first == "up" { words.removeFirst() }
        if words.count > 1, ["section", "group"].contains(words.last) { words.removeLast() }
        guard let last = words.last, !["button", "buttons", "icon", "key", "row", "cell", "item", "command", "link", "toggle", "control", "label", "content", "view", "views", "body", "ui", "gesture", "main", "center", "panel", "wide", "tall", "container", "stack", "sections", "model", "inner", "outer", "base"].contains(last) else { return nil }
        return Words.capitalized(words.joined(separator: " "))
    }

    private func typeName(_ declaration: Int, _ file: Int) -> String? {
        files[file].facts.declarations[declaration].innerScope.last
    }

    private func locals(_ declaration: Int, _ file: Int) -> [String: Value] { files[file].facts.declarations[declaration].locals }

    /// One for each value of the loops around a place.
    private func spread(_ context: Context, _ place: Place, _ declaration: Int, _ file: Int) -> [Context] {
        var found = [context]
        for loop in place.loops {
            found = found.flatMap { context -> [Context] in
                let values = resolve(loop.values, context.values, typeName(declaration, file), locals(declaration, file))
                guard !values.isEmpty, values.count * found.count <= Self.most else { return [context] }
                return values.map { value in
                    var inner = context
                    inner.values[loop.name] = [value]
                    return inner
                }
            }
        }
        return found
    }

    /// What the calls to a helper give it. One empty context when nothing calls it with values.
    private func contexts(_ index: Int, _ file: Int) -> [Context] {
        let key = Key(file: file, declaration: index), declaration = files[file].facts.declarations[index]
        if let known = contexts[key] { return known }
        guard open.count < 6, open.insert(key).inserted else { return [Context()] }
        defer { open.remove(key) }
        let isFunction = declaration.kind == .function
        var found: [Context] = []
        let name = isFunction ? declaration.baseName : declaration.name
        for (from, call) in declaration.kind == .extension ? [] : calls[name] ?? [] where found.count < Self.most {
            let caller = files[from].facts.declarations[call.from]
            if isFunction, let own = declaration.scope.last {
                guard caller.innerScope.contains(own) || own == "View" || own.hasPrefix("UI") || own.hasPrefix("NS"), files[from].module == files[file].module else { continue }
            } else if isFunction, files[from].module != files[file].module { continue }
            let type = typeName(call.from, from)
            for outer in contexts(call.from, from) {
                for outer in spread(outer, call.place, call.from, from) {
                    var context = Context()
                    var rest = call.arguments[...]
                    let parameters = isFunction ? declaration.parameters : declaration.values.keys.map { ($0, $0, nil) } + declaration.members.map { ($0.name, $0.name, nil) }
                    for parameter in parameters {
                        let place = rest.firstIndex { $0.label == parameter.label }
                        guard let value = place.map({ rest[$0].value }) ?? parameter.fallback else { continue }
                        if isFunction, let place { rest = rest[(place + 1)...] }
                        let values = resolve(value, outer.values, type, locals(call.from, from))
                        // The parameter's type says what `.zoomIn` belongs to.
                        let written = declaration.values[parameter.name]?.last
                        if !values.isEmpty { context.values[parameter.name] = values.map { if case .member(nil, let name) = $0 { .member(type: written, name) } else { $0 } } }
                    }
                    if isFunction {
                        context.title = call.place.title ?? outer.title
                        context.builder = [call.place.builder, outer.builder].compactMap { $0 }.first { Self.part($0) != nil }
                    }
                    found.append(context)
                }
            }
        }
        if found.isEmpty || found.count > Self.most { found = [Context()] }
        contexts[key] = found
        return found
    }

    private func resolve(_ value: Value, _ values: [String: [Atom]], _ type: String?, _ locals: [String: Value], depth: Int = 0) -> [Atom] {
        guard depth < 12 else { return [] }
        func next(_ value: Value) -> [Atom] { resolve(value, values, type, locals, depth: depth + 1) }
        func fields(_ arguments: [(label: String, value: Value)]) -> [String: [Atom]] {
            Dictionary(arguments.map { ($0.label, next($0.value)) }, uniquingKeysWith: { first, _ in first })
        }
        switch value {
        case .text(let text): return [.text(text)]
        case .several(let all): return all.flatMap(next)
        case .record(let arguments): return [.record(fields(arguments))]
        case .member(let owner, let name):
            if name == "allCases", let owner { return (cases[owner == "Self" ? type ?? "" : owner] ?? []).map { .member(type: owner, $0) } }
            if let owner, cases[owner]?.contains(name) != true, let formula = formulas[name]?.first(where: { $0.type == owner }) {
                return resolve(formula.value, [:], owner, formula.locals, depth: depth + 1)
            }
            return [.member(type: owner, name)]
        case .name(let name):
            if let known = values[name] { return known }
            if let local = locals[name] { return resolve(local, values, type, locals.filter { $0.key != name }, depth: depth + 1) }
            guard let type, let formula = formulas[name]?.first(where: { $0.type == type && $0.parameters.isEmpty }) else { return [] }
            return resolve(formula.value, values, type, formula.locals, depth: depth + 1)
        case .property(let base, let name):
            return next(base).flatMap { atom -> [Atom] in
                switch atom {
                case .record(let fields): return fields[name] ?? []
                case .text(let text): return name == "capitalized" ? [.text(Words.capitalized(text))] : ["uppercased", "lowercased", "rawValue"].contains(name) ? [atom] : []
                case .member(let owner, let member):
                    let all = (formulas[name] ?? []).filter { formula in formula.type.map { owner == $0 || owner == nil && cases[$0]?.contains(member) == true } ?? false }
                    // Two enums can share a case: a guess would show the wrong words.
                    guard let formula = all.first, Set(all.map(\.type)).count == 1 else { return name == "rawValue" ? [.text(member)] : [] }
                    return resolve(formula.value, ["self": [.member(type: formula.type, member)]], formula.type, formula.locals, depth: depth + 1)
                }
            }
        case .call(let name, let arguments):
            let all = formulas[name] ?? []
            guard let formula = all.first(where: { $0.type == type }) ?? all.first(where: { $0.type == nil }) else { return [] }
            var given: [String: [Atom]] = [:], rest = arguments[...]
            for parameter in formula.parameters {
                if let place = rest.firstIndex(where: { $0.label == parameter.label }) {
                    given[parameter.name] = next(rest[place].value)
                    rest = rest[(place + 1)...]
                } else if let fallback = parameter.fallback { given[parameter.name] = resolve(fallback, [:], formula.type, [:], depth: depth + 1) }
            }
            return resolve(formula.value, given, formula.type, formula.locals, depth: depth + 1)
        case .table(let subject, let table, let otherwise):
            return next(subject).flatMap { atom -> [Atom] in
                let name = switch atom {
                case .member(_, let name): name
                case .text(let text): text
                case .record: ""
                }
                return (table[name] ?? otherwise).map(next) ?? []
            }
        }
    }
}
