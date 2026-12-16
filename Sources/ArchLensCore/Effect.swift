/// Something a function does besides computing: the points where a flow leaves the code or changes what is shown.
public struct Effect: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case network, fileWrite, fileRead, settings, keychain, process, system, state
        /// `what` starts with `read` or `write`, and `put` or `take`.
        case database, queue

        /// By language code.
        public var words: [String: String] {
            switch self {
            case .network: ["en": "Network", "tr": "Ağ"]
            case .fileWrite: ["en": "Writes a file", "tr": "Dosyaya yazar"]
            case .fileRead: ["en": "Reads a file", "tr": "Dosya okur"]
            case .settings: ["en": "Saves a setting", "tr": "Ayar kaydeder"]
            case .keychain: ["en": "Keychain", "tr": "Anahtar zinciri"]
            case .process: ["en": "Runs a program or script", "tr": "Program veya betik çalıştırır"]
            case .system: ["en": "Controls the system or another app", "tr": "Sistemi veya başka uygulamayı kontrol eder"]
            case .database: ["en": "Uses the database", "tr": "Veritabanını kullanır"]
            case .queue: ["en": "Uses a queue", "tr": "Kuyruk kullanır"]
            case .state: ["en": "Changes state", "tr": "State değiştirir"]
            }
        }
    }

    public var kind: Kind
    /// `FileManager.removeItem(at:)`, or the property for state.
    public var what: String
    public var line: Int
    public var source: Edge.Source

    public init(kind: Kind, what: String, line: Int, source: Edge.Source) {
        self.kind = kind
        self.what = what
        self.line = line
        self.source = source
    }
}
