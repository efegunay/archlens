import ArchLensCore
import Foundation
import SwiftParser
import SwiftSyntax

/// Code that makes one view with made-up values, to put at the end of the view's own file: private types are reachable there.
public struct Sample: Sendable {
    public var node: String
    public var path: String
    public var module: String
    /// An expression, such as `Row(title: "Title", isOn: .constant(true))`.
    public var code: String
    /// `@available(iOS 26, *)` and such.
    public var attributes: String
    /// The project's types it gets, also the ones inside those.
    public var types: Set<String>
    public var isGeneric: Bool
    public var name: String
    /// `@Observable`, or the older `ObservableObject`.
    public var isObservable: Bool
}

/// Makes values for the stored properties and initializers it reads, without running or compiling anything.
/// What it cannot know, such as a type of another package, gives no sample; a wrong guess does not compile and is left out then.
public struct SampleMaker {
    public private(set) var samples: [Sample] = []
    /// Objects that views read from their environment.
    public private(set) var environment: [Sample] = []
    /// By node: why there is no sample.
    public private(set) var missing: [String: String] = [:]
    /// The files that start a program, with the `@main` in it or `main.swift`.
    public private(set) var entries: [(path: String, module: String, main: Range<Int>?, inherited: [String])] = []

    private var types: [String: Blueprint] = [:]
    private var short: [String: [String]] = [:]

    public init(_ graph: Graph, root: URL) {
        let modules = Dictionary(graph.nodes.filter { $0.kind == .file }.map { ($0.path, $0.parent.map { String($0.dropFirst("module:".count)) } ?? "") }) { a, _ in a }
        var wanted: [String: Set<String>] = [:]
        // The parser recurses deeply, as in `SwiftSyntaxAnalyzer.link`.
        nonisolated(unsafe) var read: [BlueprintReader] = []
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            for (path, module) in modules.sorted(by: { $0.key < $1.key }) where !module.hasSuffix("Tests") {
                guard let source = try? String(contentsOf: root.appending(path: path), encoding: .utf8) else { continue }
                let reader = BlueprintReader(path: path, module: module)
                reader.walk(Parser.parse(source: source))
                read.append(reader)
            }
            done.signal()
        }
        thread.stackSize = 256 << 20
        thread.start()
        done.wait()
        for reader in read {
            for type in reader.types { types["\(type.module)/\(type.name)"] = type }
            if let main = reader.main { entries.append((reader.path, reader.module, main.range, main.inherited)) }
            else if reader.path.hasSuffix("/main.swift") || reader.path == "main.swift" { entries.append((reader.path, reader.module, nil, [])) }
        }
        for reader in read { for (name, initializer) in reader.added { types["\(reader.module)/\(name)"]?.initializers.append(initializer) } }
        for key in types.keys.sorted() { short[types[key]!.lastName, default: []].append(key) }

        for node in graph.nodes where node.kind == .screen {
            guard let module = modules[node.path], let type = types.values.first(where: { $0.path == node.path && $0.line == node.lineRange?.start }) else { continue }
            for name in type.environment { wanted[module, default: []].insert(name) }
            do { samples.append(try sample(type, node: node.id)) } catch { missing[node.id] = (error as? Unknown)?.reason ?? "\(error)" }
        }
        for (module, names) in wanted.sorted(by: { $0.key < $1.key }) {
            for name in names.sorted() {
                guard let type = find(name, from: module, context: ""), !environment.contains(where: { $0.name == type.name && $0.module == type.module }),
                      let made = try? sample(type, node: "type:\(type.module)/\(type.name)") else { continue }
                environment.append(made)
            }
        }
    }

    private func sample(_ type: Blueprint, node: String) throws -> Sample {
        var used: Set<String> = []
        let code = try make(type, from: type.module, seen: [], used: &used)
        return Sample(node: node, path: type.path, module: type.module, code: code, attributes: type.availability, types: used, isGeneric: !type.generics.isEmpty, name: type.name, isObservable: type.isObservable)
    }

    struct Unknown: Error { var reason: String }

    private func find(_ name: String, from module: String, context: String) -> Blueprint? {
        var around = context.components(separatedBy: ".").filter { !$0.isEmpty }
        while true {
            if let type = types["\(module)/\((around + [name]).joined(separator: "."))"] { return type }
            if around.popLast() == nil { break }
        }
        // `Module.Type`.
        let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
        if parts.count == 2, let type = types["\(parts[0])/\(parts[1])"], type.module == module || type.isPublic { return type }
        return (short[name.components(separatedBy: ".").last!] ?? []).map { types[$0]! }.first { $0.name.hasSuffix(name) && ($0.module == module || $0.isPublic) }
    }

    private static let plain: [String: String] = [
        "Bool": "true", "Int": "2", "Double": "0.6", "Float": "0.6", "CGFloat": "44", "Date": "Date()", "URL": "URL(string: \"https://example.com\")!", "UUID": "UUID()",
        "Data": "Data()", "Color": ".blue", "Font": ".body", "Text": "Text(\"Sample\")", "Image": "Image(systemName: \"star\")", "CGSize": "CGSize(width: 360, height: 240)", "CGPoint": ".zero",
        "CGRect": "CGRect(x: 0, y: 0, width: 300, height: 200)", "TimeInterval": "1", "AnyView": "AnyView(Text(\"Sample\"))", "Void": "()", "UIImage": "UIImage(systemName: \"star\")!",
        "NSImage": "NSImage(systemSymbolName: \"star\", accessibilityDescription: nil)!", "UIColor": ".systemBlue", "NSColor": ".systemBlue", "AttributedString": "AttributedString(\"Sample\")",
        "LocalizedStringKey": "\"Sample\"", "LocalizedStringResource": "\"Sample\"", "Character": "\"a\"", "EdgeInsets": "EdgeInsets()", "Edge.Set": ".all", "Alignment": ".center",
        "HorizontalAlignment": ".center", "Axis": ".vertical", "IndexPath": "IndexPath(row: 0, section: 0)", "NamespaceID": "Namespace().wrappedValue", "Decimal": "2", "NSRange": "NSRange(location: 0, length: 0)",
    ].merging((["", "U"].flatMap { sign in ["8", "16", "32", "64"].map { "\(sign)Int\($0)" } } + ["UInt"]).map { ($0, "2") }) { a, _ in a }

    /// `isPlaying` is true, a `title` is "Title": the picture says what stands where.
    private func value(_ type: TypeSyntax, _ name: String, from module: String, in owner: Blueprint, seen: [String], used: inout Set<String>) throws -> String {
        func next(_ type: TypeSyntax) throws -> String { try value(type, name, from: module, in: owner, seen: seen, used: &used) }
        if let type = type.as(AttributedTypeSyntax.self) { return try next(type.baseType) }
        if let type = type.as(SomeOrAnyTypeSyntax.self) { return try next(type.constraint) }
        if type.is(OptionalTypeSyntax.self) || type.is(ImplicitlyUnwrappedOptionalTypeSyntax.self) { return "nil" }
        if type.is(DictionaryTypeSyntax.self) { return "[:]" }
        if let type = type.as(ArrayTypeSyntax.self) { return (try? next(type.element)).map { "[\($0)]" } ?? "[]" }
        if let type = type.as(TupleTypeSyntax.self) {
            if type.elements.count == 1 { return try next(type.elements.first!.type) }
            return "(" + (try type.elements.map { ($0.firstName.map { "\($0.text): " } ?? "") + (try next($0.type)) }).joined(separator: ", ") + ")"
        }
        if let type = type.as(FunctionTypeSyntax.self) {
            let given = type.parameters.isEmpty ? "" : type.parameters.map { _ in "_" }.joined(separator: ", ") + " in "
            let result = type.returnClause.type.trimmedDescription
            return "{ \(given)\(["Void", "()"].contains(result) ? "" : try next(type.returnClause.type)) }"
        }
        let written = type.trimmedDescription, plain = written.prefix { $0 != "<" }.replacingOccurrences(of: "Swift.", with: "").replacingOccurrences(of: "Foundation.", with: "")
        let arguments = type.as(IdentifierTypeSyntax.self)?.genericArgumentClause?.arguments.compactMap { $0.argument.as(TypeSyntax.self) } ?? []
        if let first = arguments.first {
            switch plain {
            case "Binding": return ".constant(\(try next(first)))"
            case "Array": return (try? next(first)).map { "[\($0)]" } ?? "[]"
            case "Set": return "[]"
            case "Dictionary": return "[:]"
            case "Optional": return "nil"
            default: break
            }
        }
        if owner.generics[plain] != nil || plain == "View" { return "Text(\"Sample\")" }
        if ["String", "Substring", "StringProtocol"].contains(plain) { return "\"\(Words.capitalized(Words.split(name.isEmpty ? "sample" : name).joined(separator: " ")))\"" }
        if let type = find(plain, from: module, context: owner.name) {
            guard !seen.contains(type.name), seen.count < 8 else { throw Unknown(reason: "It needs a \(type.name), which needs itself.") }
            return try make(type, from: module, seen: seen + [type.name], used: &used)
        }
        guard let value = Self.plain[plain] else { throw Unknown(reason: "It needs a \(plain), and ArchLens cannot make one up.") }
        return value
    }

    private func make(_ type: Blueprint, from module: String, seen: [String], used: inout Set<String>) throws -> String {
        let seen = seen.isEmpty ? [type.name] : seen, isOutside = type.module != module
        used.insert("type:\(type.module)/\(type.name)")
        var problem = Unknown(reason: "ArchLens found no way to make a \(type.name).")
        func arguments(_ parameters: [Blueprint.Parameter]) throws -> String {
            try parameters.filter { !$0.hasDefault }.map {
                let made = try value($0.type, $0.name, from: module, in: type, seen: seen, used: &used)
                let given = $0.wrapper == "Binding" ? ".constant(\(made))" : $0.wrapper == "ViewBuilder" && !$0.type.is(FunctionTypeSyntax.self) ? "{ \(made) }" : made
                return ($0.label.map { "\($0): " } ?? "") + given
            }.joined(separator: ", ")
        }
        switch type.keyword {
        case "enum":
            // A case without values first.
            for each in type.cases.sorted(by: { $0.values.count < $1.values.count }) {
                do { return "\(type.name).\(each.name)" + (each.values.isEmpty ? "" : "(\(try arguments(each.values)))") } catch let error as Unknown { problem = error }
            }
            throw problem
        case "protocol":
            let name = type.name
            for key in types.keys.sorted() where types[key]!.keyword != "protocol" && types[key]!.inherited.contains(name) && !seen.contains(types[key]!.name) {
                if let made = try? make(types[key]!, from: module, seen: seen + [types[key]!.name], used: &used) { return made }
            }
            throw Unknown(reason: "It needs something that is a \(name).")
        default: break
        }
        let usable = type.initializers.filter { !$0.isPrivate && !$0.names.contains("coder") && !$0.names.contains("from") && (!isOutside || $0.isPublic) }
        for each in usable.sorted(by: { ($0.isFailable ? 1 : 0, $0.throwsErrors ? 1 : 0, $0.parameters.count) < ($1.isFailable ? 1 : 0, $1.throwsErrors ? 1 : 0, $1.parameters.count) }) {
            do {
                let made = "\(type.name)(\(try arguments(each.parameters)))\(each.isFailable ? "!" : "")"
                return each.throwsErrors ? "(try! \(made))" : made
            } catch let error as Unknown { problem = error }
        }
        guard usable.isEmpty else { throw problem }
        if type.keyword != "struct" {
            guard type.initializers.allSatisfy({ $0.names.contains("coder") }) else { throw problem }
            return "\(type.name)()"
        }
        guard type.initializers.isEmpty, !isOutside else { throw problem }
        return "\(type.name)(\(try arguments(type.stored)))"
    }
}

/// What has to be known about a type to make one.
private struct Blueprint {
    struct Parameter {
        var label: String?, name: String, type: TypeSyntax, hasDefault: Bool
        /// `Binding` and `ViewBuilder` change what has to be given.
        var wrapper: String? = nil
    }
    struct Initializer { var parameters: [Parameter]; var isFailable: Bool; var throwsErrors: Bool; var isPrivate: Bool; var isPublic: Bool; var names: Set<String> }

    var name: String
    var module: String
    var path: String
    var line: Int
    var keyword: String
    var isPublic: Bool
    var isObservable: Bool
    var availability: String
    var inherited: Set<String>
    /// Name and what it must be.
    var generics: [String: String]
    var stored: [Parameter] = []
    var initializers: [Initializer] = []
    var cases: [(name: String, values: [Parameter])] = []
    var environment: [String] = []
    var lastName: String { name.components(separatedBy: ".").last! }
}

private final class BlueprintReader: SyntaxVisitor {
    let path: String, module: String
    var types: [Blueprint] = []
    /// Initializers in extensions.
    var added: [(String, Blueprint.Initializer)] = []
    var main: (range: Range<Int>, inherited: [String])?
    private var open: [(name: String, index: Int?)] = []
    private lazy var lines = SourceLocationConverter(fileName: path, tree: root)
    private var root: SourceFileSyntax!

    init(path: String, module: String) {
        (self.path, self.module) = (path, module)
        super.init(viewMode: .sourceAccurate)
    }
    func walk(_ file: SourceFileSyntax) { root = file; super.walk(file) }

    private func start(_ node: some DeclGroupSyntax, _ name: String, _ keyword: String, _ generics: GenericParameterClauseSyntax?) -> SyntaxVisitorContinueKind {
        let modifiers = node.modifiers.map(\.name.text), inherited = node.inheritanceClause?.inheritedTypes.map { $0.type.trimmedDescription } ?? []
        let attributes = node.attributes.compactMap { $0.as(AttributeSyntax.self) }
        if let attribute = attributes.first(where: { ["main", "UIApplicationMain", "NSApplicationMain"].contains($0.attributeName.trimmedDescription) }) {
            main = (attribute.positionAfterSkippingLeadingTrivia.utf8Offset..<attribute.endPositionBeforeTrailingTrivia.utf8Offset, inherited)
        }
        let full = (open.map(\.name) + [name]).joined(separator: ".")
        open.append((name, types.count))
        types.append(Blueprint(name: full, module: module, path: path, line: lines.location(for: node.positionAfterSkippingLeadingTrivia).line, keyword: keyword,
            isPublic: modifiers.contains("public") || modifiers.contains("open"),
            isObservable: attributes.contains { $0.attributeName.trimmedDescription == "Observable" },
            availability: attributes.filter { $0.attributeName.trimmedDescription == "available" }.map(\.trimmedDescription).joined(separator: " "),
            inherited: Set(inherited), generics: Dictionary((generics?.parameters.map { ($0.name.text, $0.inheritedType?.trimmedDescription ?? "") }) ?? []) { a, _ in a }))
        return .visitChildren
    }
    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { start(node, node.name.text, "struct", node.genericParameterClause) }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { start(node, node.name.text, "class", node.genericParameterClause) }
    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind { start(node, node.name.text, "actor", node.genericParameterClause) }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { start(node, node.name.text, "enum", node.genericParameterClause) }
    override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind { start(node, node.name.text, "protocol", nil) }
    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind { open.append((node.extendedType.trimmedDescription, nil)); return .visitChildren }
    override func visitPost(_ node: StructDeclSyntax) { open.removeLast() }
    override func visitPost(_ node: ClassDeclSyntax) { open.removeLast() }
    override func visitPost(_ node: ActorDeclSyntax) { open.removeLast() }
    override func visitPost(_ node: EnumDeclSyntax) { open.removeLast() }
    override func visitPost(_ node: ProtocolDeclSyntax) { open.removeLast() }
    override func visitPost(_ node: ExtensionDeclSyntax) { open.removeLast() }
    // What is inside a function is out of reach.
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        let modifiers = node.modifiers.map(\.name.text), parameters = node.signature.parameterClause.parameters.map { parameter in
            Blueprint.Parameter(label: parameter.firstName.text == "_" ? nil : parameter.firstName.text, name: (parameter.secondName ?? parameter.firstName).text, type: parameter.type,
                                hasDefault: parameter.defaultValue != nil || parameter.ellipsis != nil)
        }
        let isOpen = open.last?.index.map { types[$0].keyword == "protocol" } ?? false
        guard !isOpen else { return .skipChildren }
        let found = Blueprint.Initializer(parameters: parameters, isFailable: node.optionalMark != nil, throwsErrors: node.signature.effectSpecifiers?.throwsClause != nil,
            isPrivate: modifiers.contains("private") || modifiers.contains("fileprivate"), isPublic: modifiers.contains("public"), names: Set(node.signature.parameterClause.parameters.map(\.firstName.text)))
        if let index = open.last?.index { types[index].initializers.append(found) } else if !open.isEmpty { added.append((open.map(\.name).joined(separator: "."), found)) }
        return .skipChildren
    }

    override func visit(_ node: EnumCaseDeclSyntax) -> SyntaxVisitorContinueKind {
        guard let index = open.last?.index else { return .skipChildren }
        for element in node.elements {
            types[index].cases.append((element.name.text, element.parameterClause?.parameters.map {
                Blueprint.Parameter(label: $0.firstName.flatMap { $0.text == "_" ? nil : $0.text }, name: ($0.secondName ?? $0.firstName)?.text ?? element.name.text, type: $0.type, hasDefault: $0.defaultValue != nil)
            } ?? []))
        }
        return .skipChildren
    }

    /// Filled by SwiftUI, not by who makes the view.
    private static let given: Set<String> = ["Environment", "EnvironmentObject", "AppStorage", "SceneStorage", "FocusState", "GestureState", "Namespace", "ScaledMetric", "FetchRequest", "Query",
                                             "FocusedValue", "FocusedBinding", "AccessibilityFocusState", "UIApplicationDelegateAdaptor", "NSApplicationDelegateAdaptor"]

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        guard let index = open.last?.index, !node.modifiers.contains(where: { ["static", "class", "lazy"].contains($0.name.text) }) else { return .skipChildren }
        let wrappers = node.attributes.compactMap { $0.as(AttributeSyntax.self) }, isLet = node.bindingSpecifier.tokenKind == .keyword(.let)
        let given = wrappers.first { Self.given.contains($0.attributeName.trimmedDescription.prefix { $0 != "<" }.description) }
        for binding in node.bindings {
            guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { continue }
            if let given {
                if given.attributeName.trimmedDescription == "EnvironmentObject", let type = binding.typeAnnotation?.type { types[index].environment.append(type.trimmedDescription) }
                let written = given.arguments?.trimmedDescription ?? ""
                if given.attributeName.trimmedDescription == "Environment", written.hasSuffix(".self") { types[index].environment.append(String(written.dropLast(5))) }
                continue
            }
            if let accessors = binding.accessorBlock?.accessors {
                guard case .accessors(let list) = accessors, list.allSatisfy({ ["didSet", "willSet"].contains($0.accessorSpecifier.text) }) else { continue }
            }
            guard let type = binding.typeAnnotation?.type else { continue }
            let isOptional = type.is(OptionalTypeSyntax.self)
            let wrapper = wrappers.map(\.attributeName.trimmedDescription).first { ["Binding", "ViewBuilder"].contains($0) }
            if isLet, binding.initializer != nil { continue }
            types[index].stored.append(.init(label: name, name: name, type: type, hasDefault: binding.initializer != nil || (isOptional && !isLet && wrapper != "Binding"), wrapper: wrapper))
        }
        return .skipChildren
    }
}
