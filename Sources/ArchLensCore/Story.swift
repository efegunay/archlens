/// A flow for someone who does not read code: steps and the cases between them, then what is different at the end.
public struct Story: Codable, Sendable, Equatable {
    /// `If the host name is missing`
    public struct Case: Codable, Sendable, Equatable {
        /// The condition as written when `isPlain` is false.
        public var text: String
        public var isPlain: Bool
        public var isError: Bool
    }

    /// Something a function does.
    public struct Line: Codable, Sendable, Equatable {
        public var id: String
        public var name: String
        public var path: String
        public var line: Int?
        public var confirmed: Bool
        public var mark: Flow.Mark?
        public var effects: [Effect]
        /// More conditions inside the case it is in.
        public var also: [Case] = []
    }

    public struct Option: Codable, Sendable, Equatable {
        public var when: Case
        /// Empty: the function it is in stops here. What called that function can go on.
        public var lines: [Line] = []
    }

    /// Either a step that always comes, or the cases of one decision.
    public struct Block: Codable, Sendable, Equatable {
        public var step: Line?
        public var options: [Option]?
    }

    public struct Change: Codable, Sendable, Equatable {
        /// `Store.items`
        public var what: String
        public var isGuess: Bool
        /// The screens that read it.
        public var screens: [String]
    }

    /// What has to be true for anything to happen.
    public var given: [Case] = []
    /// What the start itself always does.
    public var start: [Effect] = []
    public var blocks: [Block] = []
    public var changes: [Change] = []
}
