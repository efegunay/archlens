/// One end of a message between two programs, as a language pack finds it in the code.
public struct MessageEnd: Sendable {
    /// What both ends call it: the id of the type, with the case.
    public var message: String
    /// The function.
    public var id: String
    /// Whoever sends and answers the same message is one side: its type, or its program.
    public var side: String
    public var line: Int
    public var path: String
    /// The code itself shows that this end writes to or reads from the network.
    public var isSure: Bool
    /// At the receiving end: what runs for this message only.
    public var runs: [String]

    public init(message: String, id: String, side: String, line: Int, path: String, isSure: Bool, runs: [String] = []) {
        (self.message, self.id, self.side, self.line, self.path, self.isSure, self.runs) = (message, id, side, line, path, isSure, runs)
    }
}

extension Graph {
    /// From whoever sends a message to whoever answers it in another program, and to what it runs there.
    /// Never certain: no compiler sees both ends. 0.8 when both ends are written in the code, else 0.6.
    public static func network(from senders: [MessageEnd], to handlers: [MessageEnd]) -> [Edge] {
        let answers = Dictionary(grouping: handlers, by: \.message)
        var found: [String: Int] = [:], edges: [Edge] = []
        for sender in senders {
            for handler in answers[sender.message] ?? [] where handler.side != sender.side {
                // What runs for this message only; the function that answers every message only when nothing does.
                for target in (handler.runs.isEmpty ? [handler.id] : handler.runs) where target != sender.id {
                    let confidence = sender.isSure && handler.isSure ? 0.8 : 0.6
                    if let known = found["\(sender.id)|\(target)"] {
                        edges[known].confidence = max(edges[known].confidence, confidence)
                        edges[known].repeated(at: sender.line, in: sender.path)
                    } else {
                        found["\(sender.id)|\(target)"] = edges.count
                        edges.append(Edge(from: sender.id, to: target, kind: .network, confidence: confidence, line: sender.line, path: sender.path, detail: "message"))
                    }
                }
            }
        }
        return edges
    }

    /// What more parts than this show, such as `connected`, says little about where a change leads.
    private static let showLimit = 3

    /// From a function that changes something to the screens that show it: they are drawn again.
    public func updates() -> [Edge] {
        var readers: [String: [String]] = [:], found: [Edge] = [], seen: [String: Int] = [:]
        for node in nodes { for what in Set((node.reads ?? []).map(\.what)) { readers[what, default: []].append(node.id) } }
        for node in nodes {
            for effect in node.effects ?? [] where effect.kind == .state {
                for reader in readers[effect.what].flatMap({ $0.count <= Self.showLimit ? $0 : nil }) ?? [] where reader != node.id {
                    if let known = seen["\(node.id)|\(reader)"] { found[known].repeated(at: effect.line, in: node.path); continue }
                    seen["\(node.id)|\(reader)"] = found.count
                    found.append(Edge(from: node.id, to: reader, kind: .updates, confidence: 0.6, line: effect.line, path: node.path, detail: effect.what))
                }
            }
        }
        return found
    }
}
