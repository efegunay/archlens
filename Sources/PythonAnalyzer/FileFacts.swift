import ArchLensCore
import Foundation

/// What one file says by itself. Names are not resolved yet.
struct FileFacts {
    struct Declaration {
        var isClass: Bool
        var name: String
        var lines: LineRange
        var bytes: Range<UInt32>
        /// The names around it, the outermost first.
        var scope: [String]
        var parent: Int?
        var doc: String?
        /// Base classes as written, and those that are plain names.
        var baseTexts: [String] = []
        var bases: [[String]] = []
        var members: [Member] = []
        /// Functions: parameters and what it assigns. These hide the names of the file.
        var locals: Set<String> = []
        /// The class of a local variable, or for a class of `self.name`, as far as the source says. `nil`: not always the same.
        var instances: [String: [String]?] = [:]

        var shownName: String { isClass ? name : name + "()" }
    }

    struct Import {
        /// How the file calls it; nil for `from x import *`.
        var name: String?
        /// What the name stands for, or for `from x import y` where y comes from.
        var module: [String]
        /// `import a.b` gives the name a, and loads a.b.
        var loads: [String]?
        /// The dots of `from ..x import y`.
        var level = 0
        /// `y` in `from x import y`.
        var member: String?
        var line: Int
    }

    struct Use {
        /// `a.b().c` is a, b, (), c.
        var chain: [String]
        var isCall: Bool
        var line: Int
        /// The declaration it is in.
        var from: Int?
    }

    var path: String
    var lineCount = 0
    var hasErrors = false
    var doc: String?
    /// It has an `if __name__ == "__main__"`.
    var isEntry = false
    var declarations: [Declaration] = []
    var imports: [Import] = []
    var uses: [Use] = []
    /// Names that the file itself assigns, outside functions and classes.
    var globals: Set<String> = []
    var instances: [String: [String]?] = [:]
}

/// Walks one file.
struct FactCollector {
    private(set) var facts: FileFacts
    /// Names that a function takes from the file with `global`.
    private var shared: [Int: Set<String>] = [:]

    static func collect(path: String, tree: PythonTree) -> FileFacts {
        var collector = FactCollector(facts: FileFacts(path: path))
        let root = tree.root
        collector.facts.hasErrors = tree.hasErrors
        collector.facts.lineCount = max(1, root.endLine)
        collector.facts.doc = collector.doc(of: root)
        collector.visit(root, in: nil)
        return collector.facts
    }

    private mutating func visit(_ node: Syntax?, in from: Int?) {
        guard let node else { return }
        switch node.type {
        case "comment": return
        case "decorated_definition":
            guard let definition = node["definition"] else { return }
            declare(definition, around: node, in: from)
        case "function_definition", "class_definition": declare(node, around: node, in: from)
        case "import_statement", "import_from_statement": read(node)
        case "future_import_statement": return
        case "global_statement", "nonlocal_statement":
            if let from { shared[from, default: []].formUnion(node.children.map(\.text)) }
        case "if_statement":
            if from == nil, let condition = node["condition"]?.text, condition.contains("__name__"), condition.contains("__main__") { facts.isEntry = true }
            node.children.forEach { visit($0, in: from) }
        case "assignment":
            if let left = node["left"] {
                let made = node["type"].flatMap { chain($0.children.first ?? $0) } ?? node["right"].flatMap(madeBy)
                bind(left, to: made, value: node["right"], in: from)
            }
            visit(node["type"], in: from)
            visit(node["right"], in: from)
        case "augmented_assignment":
            visit(node["left"], in: from)
            visit(node["right"], in: from)
        case "named_expression":
            if let name = node["name"] { bind(name, to: node["value"].flatMap(madeBy), in: from) }
            visit(node["value"], in: from)
        case "for_statement", "for_in_clause":
            if let left = node["left"] { bind(left, to: nil, in: from) }
            node.children.filter { $0.start != node["left"]?.start }.forEach { visit($0, in: from) }
        case "as_pattern":
            // `with open(path) as file`, `except Failure as error`
            let parts = node.children
            for target in parts where target.type == "as_pattern_target" {
                target.children.forEach { bind($0, to: parts.first.flatMap(madeBy), in: from) }
            }
            parts.filter { $0.type != "as_pattern_target" }.forEach { visit($0, in: from) }
        case "lambda":
            parameters(node["parameters"], in: from)
            visit(node["body"], in: from)
        case "case_clause":
            // shortcut: the names that a pattern gives are not followed.
            visit(node["consequence"], in: from)
            visit(node["guard"], in: from)
        case "call":
            guard let function = node["function"] else { return }
            use(function, isCall: true, in: from)
            visit(node["arguments"], in: from)
        case "identifier", "attribute": use(node, isCall: false, in: from)
        case "keyword_argument": visit(node["value"], in: from)
        default: node.children.forEach { visit($0, in: from) }
        }
    }

    // MARK: Declarations

    private mutating func declare(_ node: Syntax, around whole: Syntax, in parent: Int?) {
        guard let name = node["name"]?.text else { return }
        let isClass = node.type == "class_definition", index = facts.declarations.count
        let scope = parent.map { facts.declarations[$0].scope + [facts.declarations[$0].shownName] } ?? []
        facts.declarations.append(.init(isClass: isClass, name: name, lines: LineRange(start: whole.line, end: whole.endLine), bytes: whole.start..<whole.end,
                                        scope: scope, parent: parent, doc: node["body"].flatMap(doc)))
        // A function in a function is a name of that function only.
        if let parent, !facts.declarations[parent].isClass { facts.declarations[parent].locals.insert(name) }
        for decorator in whole.children where decorator.type == "decorator" { visit(decorator, in: index) }
        if isClass {
            for base in node["superclasses"]?.children ?? [] where base.type != "comment" {
                if base.type != "keyword_argument" {
                    facts.declarations[index].baseTexts.append(base.text)
                    // `Generic[Item]`
                    if let chain = chain(base.type == "subscript" ? base["value"] ?? base : base) { facts.declarations[index].bases.append(chain) }
                }
                if chain(base) == nil { visit(base, in: index) }
            }
        } else {
            parameters(node["parameters"], in: index)
            visit(node["return_type"], in: index)
        }
        visit(node["body"], in: index)
    }

    private mutating func parameters(_ list: Syntax?, in from: Int?) {
        for parameter in list?.children ?? [] {
            let type = parameter["type"], name = parameter["name"] ?? (parameter.type == "typed_parameter" ? parameter.children.first : parameter)
            if let name { bind(name, to: type.flatMap { chain($0.children.first ?? $0) }, in: from) }
            visit(type, in: from)
            visit(parameter["value"], in: from)
        }
    }

    private func doc(of body: Syntax) -> String? {
        guard let first = body.children.first(where: { $0.type != "comment" }), isDoc(first), let text = first.children.first else { return nil }
        let words = text.children.filter { $0.type == "string_content" }.map(\.text).joined().split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }.drop(while: \.isEmpty).prefix { !$0.isEmpty }.joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.range(of: ". ").map { String(words[..<$0.lowerBound]) + "." } ?? words
    }

    // MARK: Names

    /// `a.b().c` as a, b, (), c. Nil for anything that does not start with a name.
    private func chain(_ node: Syntax) -> [String]? {
        switch node.type {
        case "identifier": return [node.text]
        case "attribute":
            guard let object = node["object"], let name = node["attribute"]?.text else { return nil }
            return chain(object).map { $0 + [name] }
        case "call": return node["function"].flatMap(chain).map { $0 + ["()"] }
        case "parenthesized_expression": return node.children.count == 1 ? chain(node.children[0]) : nil
        default: return nil
        }
    }

    /// `Store` for `Store()`, and for `Store(...) or None`.
    private func madeBy(_ value: Syntax) -> [String]? {
        guard value.type == "call", let chain = chain(value), chain.last == "()" else { return nil }
        return chain.dropLast()
    }

    private mutating func use(_ node: Syntax, isCall: Bool, in from: Int?) {
        guard let chain = chain(node) else {
            // `rows[0].save()`: what is inside still counts.
            if node.type == "attribute" { visit(node["object"], in: from) } else { visit(node, in: from) }
            return
        }
        facts.uses.append(.init(chain: chain, isCall: isCall, line: node["attribute"]?.line ?? node.line, from: from))
        // `Store(path).save()` also calls `Store`.
        var inner: Syntax? = node
        while let part = inner {
            if part.type == "call" { return visit(part, in: from) }
            inner = part.type == "attribute" ? part["object"] : part.type == "parenthesized_expression" ? part.children.first : nil
        }
    }

    private mutating func bind(_ target: Syntax, to made: [String]?, value: Syntax? = nil, in from: Int?) {
        switch target.type {
        case "identifier":
            let name = target.text
            guard let from, shared[from]?.contains(name) != true else {
                facts.globals.insert(name)
                return Self.remember(name, made, in: &facts.instances)
            }
            if facts.declarations[from].isClass {
                add(Member(name: name, type: made.map(Self.written)), to: from, value: value)
            } else {
                facts.declarations[from].locals.insert(name)
            }
            Self.remember(name, made, in: &facts.declarations[from].instances)
        case "attribute":
            guard let chain = chain(target), chain.count == 2, chain[0] == "self", let from, let owner = facts.owner(of: from) else { return visit(target["object"], in: from) }
            add(Member(name: chain[1], type: made.map(Self.written)), to: owner, value: nil)
            Self.remember(chain[1], made, in: &facts.declarations[owner].instances)
        case "subscript": visit(target, in: from)
        // `a, b = ...`, `*rest`
        default: target.children.forEach { bind($0, to: nil, in: from) }
        }
    }

    /// Two assignments of different classes: not known. A later `None` or a value that says nothing leaves what is known.
    private static func remember(_ name: String, _ made: [String]?, in instances: inout [String: [String]?]) {
        guard let made else { return }
        if let known = instances[name], known != made { instances[name] = .some(nil) } else { instances[name] = .some(made) }
    }

    private static func written(_ chain: [String]) -> String { chain.filter { $0 != "()" }.joined(separator: ".") }

    private mutating func add(_ member: Member, to type: Int, value: Syntax?) {
        var member = member
        if facts.declarations[type].isEnum, value != nil { (member.isCase, member.type) = (true, nil) }
        if member.name.hasPrefix("_") { member.isPrivate = true }
        if let known = facts.declarations[type].members.firstIndex(where: { $0.name == member.name }) {
            if facts.declarations[type].members[known].type == nil, member.isCase != true { facts.declarations[type].members[known].type = member.type }
        } else {
            facts.declarations[type].members.append(member)
        }
    }

    private mutating func read(_ node: Syntax) {
        func parts(_ name: Syntax) -> [String] { name.text.split(separator: ".").map { $0.trimmingCharacters(in: .whitespaces) } }
        let from = node.type == "import_from_statement" ? node["module_name"] : nil
        var module: [String] = [], level = 0
        if let from {
            let name = from.type == "relative_import" ? from.children.first { $0.type == "dotted_name" } : from
            module = name.map(parts) ?? []
            level = from.type == "relative_import" ? from.text.prefix { $0 == "." || $0 == " " }.count { $0 == "." } : 0
        }
        for child in node.children where child.start != from?.start {
            if child.type == "wildcard_import" {
                facts.imports.append(.init(name: nil, module: module, level: level, line: node.line))
                continue
            }
            guard let name = child.type == "aliased_import" ? child["name"] : child.type == "dotted_name" ? child : nil else { continue }
            let alias = child["alias"]?.text, named = parts(name)
            if from != nil {
                facts.imports.append(.init(name: alias ?? named[0], module: module, level: level, member: named[0], line: child.line))
            } else {
                facts.imports.append(.init(name: alias ?? named[0], module: alias == nil ? [named[0]] : named, loads: named, line: child.line))
            }
        }
    }
}

extension FileFacts.Declaration {
    var isEnum: Bool { bases.contains { ["Enum", "IntEnum", "StrEnum", "Flag", "TextChoices", "IntegerChoices"].contains($0.last) } }
}

extension FileFacts {
    /// The class whose method `index` is, or is inside of.
    func owner(of index: Int) -> Int? {
        var current = declarations[index].isClass ? index : declarations[index].parent
        while let found = current, !declarations[found].isClass { current = declarations[found].parent }
        return current
    }
}

/// A text alone as a statement: documentation.
func isDoc(_ statement: Syntax) -> Bool {
    statement.type == "expression_statement" && statement.children.count == 1 && statement.children[0].type == "string"
}
