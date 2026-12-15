import Foundation

/// The language-agnostic graph every analyzer produces.
public struct Graph: Codable, Sendable {
    public var schemaVersion = 1
    public var metadata: Metadata
    public var nodes: [Node]
    public var edges: [Edge]

    public init(metadata: Metadata, nodes: [Node], edges: [Edge]) {
        self.metadata = metadata
        self.nodes = nodes
        self.edges = edges
    }

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

public struct Metadata: Codable, Sendable {
    public var root: String
    public var language: String
    public var analyzer: String
    public var generatedAt: Date
    /// Files the parser could not fully read: their part of the graph may be incomplete.
    public var filesWithSyntaxErrors: [String]

    public init(root: String, language: String, analyzer: String, generatedAt: Date = Date(),
                filesWithSyntaxErrors: [String] = []) {
        self.root = root
        self.language = language
        self.analyzer = analyzer
        self.generatedAt = generatedAt
        self.filesWithSyntaxErrors = filesWithSyntaxErrors
    }
}

public struct Node: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case module, file, type, function, screen
    }

    public var id: String
    public var kind: Kind
    public var name: String
    /// Relative to `Metadata.root`.
    public var path: String
    public var lineRange: LineRange?
    /// Id of the containing node; nil for modules.
    public var parent: String?
    /// The language's own word for the declaration: struct, class, extension...
    public var declaration: String?
    /// Inherited types as written, including ones outside the project (View, Codable).
    public var inheritedTypes: [String]?
    public var state: [StateProperty]?

    public init(id: String, kind: Kind, name: String, path: String, lineRange: LineRange? = nil,
                parent: String? = nil, declaration: String? = nil, inheritedTypes: [String]? = nil,
                state: [StateProperty]? = nil) {
        self.id = id
        self.kind = kind
        self.name = name
        self.path = path
        self.lineRange = lineRange
        self.parent = parent
        self.declaration = declaration
        self.inheritedTypes = inheritedTypes
        self.state = state
    }
}

/// 1-based, both ends included.
public struct LineRange: Codable, Sendable, Equatable {
    public var start: Int
    public var end: Int

    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }
}

public struct StateProperty: Codable, Sendable, Equatable {
    public var name: String
    /// The property wrapper: State, Bindable, Environment...
    public var wrapper: String
    /// As written, or the constructor's name for `= Model()`; nil when the source does not say.
    public var type: String?

    public init(name: String, wrapper: String, type: String?) {
        self.name = name
        self.wrapper = wrapper
        self.type = type
    }
}

public struct Edge: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case contains, calls, references, conforms, inherits, navigates, ownsState
    }

    public var from: String
    public var to: String
    public var kind: Kind
    /// 1 is certain; name-based guesses are 0.6 to 0.8.
    public var confidence: Double
    /// Line of the first occurrence, in `path`.
    public var line: Int?
    public var path: String?
    /// How: "sheet", "@State controller", "extension".
    public var detail: String?

    public init(from: String, to: String, kind: Kind, confidence: Double, line: Int? = nil,
                path: String? = nil, detail: String? = nil) {
        self.from = from
        self.to = to
        self.kind = kind
        self.confidence = confidence
        self.line = line
        self.path = path
        self.detail = detail
    }
}
