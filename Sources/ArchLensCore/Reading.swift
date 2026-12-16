import Foundation

/// A project as Claude tells it after reading it. Nothing in it is checked yet: `Comparison` does that.
public struct Reading: Codable, Sendable, Equatable {
    /// How much of the code Claude reads.
    /// shortcut: only `map` is built; `alone` and `team` come next and give the same `Reading`.
    public enum Level: Int, Codable, Sendable, CaseIterable {
        /// ArchLens's map, and the files Claude asks for.
        case map = 1
        /// The code, without the map.
        case alone
        /// Several Claudes, one for each piece of a large project.
        case team

        public var isReady: Bool { self == .map }
    }

    /// Where the code shows it, as Claude says.
    public struct Evidence: Codable, Sendable, Equatable {
        public var path: String
        public var line: Int?
        /// `Type.method(_:)`
        public var symbol: String?

        public init(path: String, line: Int? = nil, symbol: String? = nil) { (self.path, self.line, self.symbol) = (path, line, symbol) }
    }

    public struct Part: Codable, Sendable, Equatable {
        public var id: String
        public var title: String
        public var text: String
        /// Files, and folders with a slash at the end.
        public var files: [String]
    }

    public struct Link: Codable, Sendable, Equatable {
        public var from: String
        public var to: String
        /// `sends each tap to`
        public var says: String
        /// The code in `from`.
        public var evidence: Evidence
        /// What it uses in `to`.
        public var uses: String
    }

    public struct Step: Codable, Sendable, Equatable {
        public var text: String
        public var evidence: Evidence
    }

    public struct Flow: Codable, Sendable, Equatable {
        /// `You tap a key on the iPad`
        public var trigger: String
        public var steps: [Step]
    }

    public var summary: String
    public var parts: [Part]
    public var links: [Link]
    public var flows: [Flow]

    /// Says what is wrong in words that Claude can act on.
    public struct Invalid: LocalizedError, Equatable {
        public let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// Claude's answer, which is data from outside: everything in it is checked before it is used.
    public init(answer: String) throws {
        guard let json = Self.json(in: answer) else { throw Invalid("The answer has no JSON object.") }
        do { self = try JSONDecoder().decode(Reading.self, from: json) } catch let error as DecodingError { throw Invalid(Self.say(error)) }

        func text(_ value: inout String, _ limit: Int, _ what: String) throws {
            value = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !value.isEmpty else { throw Invalid("\(what) is empty.") }
            if value.count > limit { value = value.prefix(limit - 1) + "…" }
        }
        func evidence(_ value: inout Evidence, _ what: String) throws {
            try text(&value.path, 400, "The path of \(what)")
            if value.path.hasPrefix("./") { value.path.removeFirst(2) }
            if let line = value.line, line < 1 { value.line = nil }
            if value.symbol?.contains(where: { !$0.isWhitespace }) != true { value.symbol = nil }
        }
        try text(&summary, 600, "summary")
        guard (2...14).contains(parts.count) else { throw Invalid("There are \(parts.count) parts; give 2 to 14.") }
        guard (1...60).contains(links.count) else { throw Invalid("There are \(links.count) links; give 1 to 60.") }
        guard (1...12).contains(flows.count) else { throw Invalid("There are \(flows.count) flows; give 1 to 12.") }
        for index in parts.indices {
            try text(&parts[index].id, 40, "The id of part \(index + 1)")
            try text(&parts[index].title, 60, "The title of part \(index + 1)")
            try text(&parts[index].text, 300, "The text of part \(index + 1)")
            parts[index].files = parts[index].files.map { $0.hasPrefix("./") ? String($0.dropFirst(2)) : $0 }.filter { !$0.isEmpty }
            guard !parts[index].files.isEmpty else { throw Invalid("Part “\(parts[index].id)” has no files.") }
        }
        let ids = Set(parts.map(\.id))
        guard ids.count == parts.count else { throw Invalid("Two parts have the same id.") }
        for index in links.indices {
            for id in [links[index].from, links[index].to] where !ids.contains(id) { throw Invalid("Link \(index + 1) names the part “\(id)”, which is not in parts.") }
            guard links[index].from != links[index].to else { throw Invalid("Link \(index + 1) goes from a part to itself.") }
            try text(&links[index].says, 120, "The sentence of link \(index + 1)")
            try text(&links[index].uses, 200, "uses of link \(index + 1)")
            try evidence(&links[index].evidence, "link \(index + 1)")
        }
        for index in flows.indices {
            try text(&flows[index].trigger, 120, "The trigger of flow \(index + 1)")
            guard (2...14).contains(flows[index].steps.count) else { throw Invalid("Flow \(index + 1) has \(flows[index].steps.count) steps; give 2 to 14.") }
            for step in flows[index].steps.indices {
                try text(&flows[index].steps[step].text, 240, "Step \(step + 1) of flow \(index + 1)")
                try evidence(&flows[index].steps[step].evidence, "step \(step + 1) of flow \(index + 1)")
            }
        }
    }

    /// The object in an answer that may have words or a code fence around it.
    static func json(in answer: String) -> Data? {
        guard let start = answer.firstIndex(of: "{"), let end = answer.lastIndex(of: "}"), start < end else { return nil }
        return Data(answer[start...end].utf8)
    }

    private static func say(_ error: DecodingError) -> String {
        func place(_ context: DecodingError.Context) -> String { context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".") }
        return switch error {
        case .keyNotFound(let key, let context): "“\(key.stringValue)” is missing in \(place(context).isEmpty ? "the object" : place(context))."
        case .typeMismatch(_, let context), .valueNotFound(_, let context): "\(place(context)) has the wrong type."
        default: "The JSON cannot be read. It may have been cut off."
        }
    }
}
