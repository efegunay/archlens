import Foundation

/// The language-agnostic graph every analyzer produces.
public struct Graph: Codable, Sendable {
    public var schemaVersion = 1
    public var metadata: Metadata
    public var nodes: [Node]
    public var edges: [Edge]
    /// What runs without a call by name: a closure that was kept, the answer to an enum case, a screen that is drawn again. Always a best guess.
    public var callbacks: [Edge]?
    /// Where programs leave work for each other, by name. They do not call each other.
    public var queues: [Queue]?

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

public struct Queue: Codable, Sendable, Equatable {
    public struct Use: Codable, Sendable, Equatable {
        /// The function, or the file for code outside functions.
        public var id: String
        public var line: Int
        /// False when only the name of the variable says which queue it is.
        public var confirmed: Bool
        /// What can be started that leads here: nodes with a trigger.
        public var programs: [String] = []

        public init(id: String, line: Int, confirmed: Bool) { (self.id, self.line, self.confirmed) = (id, line, confirmed) }
    }

    public var name: String
    public var writers: [Use]
    public var readers: [Use]

    public init(name: String, writers: [Use] = [], readers: [Use] = []) { (self.name, self.writers, self.readers) = (name, writers, readers) }
}

public struct Metadata: Codable, Sendable {
    public var root: String
    public var language: String
    public var analyzer: String
    public var generatedAt: Date
    /// Files the parser could not fully read: their part of the graph may be incomplete.
    public var filesWithSyntaxErrors: [String]
    /// Nil when the graph comes from source alone.
    public var index: IndexInfo?
    /// What git calls the files of the language.
    package var sourcePatterns: [String] { language == "python" ? ["*.py"] : ["*.swift", "*.m", "*.mm"] }

    public init(root: String, language: String, analyzer: String, generatedAt: Date = Date(),
                filesWithSyntaxErrors: [String] = [], index: IndexInfo? = nil) {
        self.root = root
        self.language = language
        self.analyzer = analyzer
        self.generatedAt = generatedAt
        self.filesWithSyntaxErrors = filesWithSyntaxErrors
        self.index = index
    }
}

/// How much of the project the compiler's index covers.
public struct IndexInfo: Codable, Sendable {
    public var stores: [String]
    public var newestIndex: Date?
    public var newestSource: Date?
    public var indexedFiles: Int
    /// Changed after they were last compiled: their edges are name-based.
    public var staleFiles: [String]
    /// Never compiled in any store: their edges are name-based.
    public var missingFiles: [String]

    public init(stores: [String], newestIndex: Date?, newestSource: Date?, indexedFiles: Int,
                staleFiles: [String], missingFiles: [String]) {
        self.stores = stores
        self.newestIndex = newestIndex
        self.newestSource = newestSource
        self.indexedFiles = indexedFiles
        self.staleFiles = staleFiles
        self.missingFiles = missingFiles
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
    /// Where a tap runs code in this declaration.
    public var taps: [Tap]?
    /// The program starts here.
    public var isEntry: Bool?
    /// The first sentence of its documentation comment.
    public var doc: String?
    public var effects: [Effect]?
    /// What starts code here besides taps.
    public var triggers: [Trigger]?
    public var branches: [Branch]?
    /// Screens only: what they show. They are drawn again when it changes.
    public var reads: [Read]?
    /// What a type stores: its own properties, or the cases of an enum.
    public var members: [Member]?
    /// Frameworks and modules a file imports.
    public var imports: [String]?

    public init(id: String, kind: Kind, name: String, path: String, lineRange: LineRange? = nil,
                parent: String? = nil, declaration: String? = nil, inheritedTypes: [String]? = nil,
                state: [StateProperty]? = nil, taps: [Tap]? = nil, isEntry: Bool? = nil, doc: String? = nil) {
        self.id = id
        self.kind = kind
        self.name = name
        self.path = path
        self.lineRange = lineRange
        self.parent = parent
        self.declaration = declaration
        self.inheritedTypes = inheritedTypes
        self.state = state
        self.taps = taps
        self.isEntry = isEntry
        self.doc = doc
    }
}

public struct Member: Codable, Sendable, Equatable {
    public var name: String
    /// As written, or read from its first value; nil for enum cases and when the source does not say.
    public var type: String?
    public var isCase: Bool?
    public var isPrivate: Bool?

    public init(name: String, type: String? = nil, isCase: Bool? = nil, isPrivate: Bool? = nil) {
        self.name = name
        self.type = type
        self.isCase = isCase
        self.isPrivate = isPrivate
    }
}

/// A button or tap gesture.
public struct Tap: Codable, Sendable, Equatable {
    /// The button's text; nil when it is not a plain string.
    public var title: String?
    /// The lines of its action.
    public var lines: LineRange
    /// What tells it apart when it has no title.
    public var hint: Hint?
    /// The name of the SF Symbol on it.
    public var icon: String?
    /// Nothing is written on it, only drawn.
    public var isIconOnly: Bool?
    /// The part of the screen around it: `Cut & Trim`.
    public var section: String?
    /// Names in the code that also say what it is: `zoomIn`.
    public var keywords: [String]?

    public struct Hint: Codable, Sendable, Equatable {
        /// The button, control, own view or gesture: `Button`, `onTapGesture`.
        public var trigger: String
        /// The name of its SF Symbol.
        public var icon: String?
        /// The first thing it does, as written: `press(slot)`, `selected = id`.
        public var action: String?

        public init(trigger: String, icon: String? = nil, action: String? = nil) {
            self.trigger = trigger
            self.icon = icon
            self.action = action
        }
    }

    public init(title: String?, lines: LineRange, hint: Hint? = nil, icon: String? = nil, isIconOnly: Bool? = nil, section: String? = nil, keywords: [String]? = nil) {
        (self.icon, self.isIconOnly, self.section, self.keywords) = (icon, isIconOnly, section, keywords)
        self.title = title
        self.lines = lines
        self.hint = hint
    }
}

/// 1-based, both ends included.
public struct LineRange: Codable, Sendable, Hashable {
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
        /// A message to another program. The two do not call each other.
        case network
        /// Changes what a screen shows, so that it is drawn again. Only in `callbacks`.
        case updates
    }

    public enum Source: String, Codable, Sendable {
        /// Certain: resolved by the compiler, or in Python by following the imports.
        case index
        /// A guess from the source text.
        case syntax
    }

    public var from: String
    public var to: String
    public var kind: Kind
    public var source: Source
    /// 1 is certain: containment and everything from the index; name-based guesses are 0.6 to 0.8.
    public var confidence: Double
    /// Line of the first occurrence, in `path`.
    public var line: Int?
    public var path: String?
    /// Where the same thing happens again, in `path`.
    public var otherLines: [Int]?
    /// How: "sheet", "@State controller", "extension", "override".
    public var detail: String?

    public init(from: String, to: String, kind: Kind, source: Source = .syntax, confidence: Double,
                line: Int? = nil, path: String? = nil, detail: String? = nil) {
        self.from = from
        self.to = to
        self.kind = kind
        self.source = source
        self.confidence = confidence
        self.line = line
        self.path = path
        self.detail = detail
    }

    /// Keeps another place of the same edge.
    public mutating func repeated(at line: Int?, in path: String?) {
        guard let line, path == self.path, line != self.line, otherLines?.contains(line) != true else { return }
        otherLines = (otherLines ?? []) + [line]
    }

    /// Every line it happens on.
    public var lines: [Int] { (line.map { [$0] } ?? []) + (otherLines ?? []) }
}
