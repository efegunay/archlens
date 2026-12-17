import ArchLensCore
import Foundation
import Testing
@testable import SwiftAnalyzer

private func graph(_ source: String) async throws -> Graph {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-hand-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appending(path: "App"), withIntermediateDirectories: true)
    try Data(source.utf8).write(to: root.appending(path: "App/A.swift"))
    return try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: [])
}

private func pairs(_ edges: [Edge]?) -> Set<String> {
    Set((edges ?? []).map { "\($0.from) > \($0.to)".replacing("function:App/", with: "").replacing("type:App/", with: "") })
}

private let wire = """
    import Foundation
    import Network
    enum Message { case press(Int), state(String), ping }
    struct Envelope { var message: Message }
    extension Envelope: Codable {
        init(from decoder: Decoder) throws { message = .press(1) }
        func encode(to encoder: Encoder) throws {}
    }
    enum Wire {
        static func encode(_ envelope: Envelope) throws -> Data { try JSONEncoder().encode(envelope) }
        static func decode(_ data: Data) throws -> Envelope { try JSONDecoder().decode(Envelope.self, from: data) }
    }
    final class Remote {
        func press() -> Data? { pack(.press(1)) }
        func ping() -> Data? { pack(.ping) }
        private func pack(_ message: Message) -> Data? { try? Wire.encode(Envelope(message: message)) }
    }
    final class Host {
        func receive(_ data: Data) {
            guard let envelope = try? Wire.decode(data) else { return }
            switch envelope.message {
            case .press(let key): run(key)
            case .state, .ping: break
            }
        }
        func run(_ key: Int) {}
    }
    """

@Test func aMessageLinksWhoSendsItToWhoAnswersItInAnotherProgram() async throws {
    let found = try await graph(wire + """

        final class Phone {
            var connection: NWConnection, remote = Remote()
            func tap() { connection.send(content: remote.press(), completion: .idempotent) }
        }
        final class Mac {
            var connection: NWConnection, host = Host()
            func listen() { connection.receiveMessage { data, _, _, _ in self.host.receive(data!) } }
        }
        """)
    let network = found.edges.filter { $0.kind == .network }
    // `ping` is left to someone else, and the code that decodes a message does not send it.
    // Not to `receive`, which answers every message: from there every answer would look reachable.
    #expect(pairs(network) == ["Remote.press() > Host.run(_:)", "Phone.tap() > Mac.listen()"])
    #expect(network.filter { $0.detail == "message" }.allSatisfy { $0.confidence == 0.8 && $0.source == .syntax })
    #expect(network.first { $0.detail == "connection" }?.confidence == 0.6)
}

@Test func aScriptReachesTheCodeThatListensOnItsSocket() async throws {
    let found = try await graph(#"""
        import Foundation
        enum Paths { static let hook = "run/hook.sock"; static let other = "run/other.sock" }
        enum Hook { static let script = """
            #!/bin/sh
            curl --unix-socket "$HOME/run/hook.sock" http://x/
            """ }
        final class Listener {
            let path = Paths.hook
            func start() { let source = DispatchSource.makeReadSource(fileDescriptor: socket(AF_UNIX, SOCK_STREAM, 0)); source.setEventHandler { self.read() } }
            func read() {}
        }
        """#)
    let sockets = (found.edges + (found.callbacks ?? [])).filter { $0.detail == "socket" }
    #expect(pairs(sockets).allSatisfy { $0.hasPrefix("Hook > Listener.") })
    #expect(!sockets.isEmpty)
}

@Test func withoutANetworkNothingIsSent() async throws {
    // The same code can keep its messages in a file.
    #expect(try await graph(wire).edges.contains { $0.kind == .network } == false)
}

@Test func bothEndsDecideHowSureAMessageIs() {
    func end(_ id: String, _ side: String, sure: Bool = true, runs: [String] = []) -> MessageEnd {
        MessageEnd(message: "Message.press", id: id, side: side, line: 1, path: "a.py", isSure: sure, runs: runs)
    }
    let edges = Graph.network(from: [end("send", "phone"), end("guess", "web", sure: false)], to: [end("receive", "mac", runs: ["run"]), end("echo", "phone")])
    #expect(edges.map { "\($0.from) > \($0.to) \($0.confidence)" } == ["send > run 0.8", "guess > run 0.6", "guess > echo 0.6"])
}

@Test func aCaseThatIsHandedOnRunsTheCodeThatAnswersIt() async throws {
    let found = try await graph("""
        enum Output { case play(Int), stop, later }
        enum Phase { case stop, play }
        struct Session {
            var phase = Phase.stop
            func press() -> [Output] { [.play(1)] }
            func end() -> [Output] { [.stop] }
            func wait() -> [Output] { [.later] }
        }
        final class Driver {
            func perform(_ outputs: [Output]) {
                for output in outputs {
                    switch output {
                    case .play(let id): start(id)
                    case .stop: print("stopped")
                    case .later: break
                    }
                }
            }
            func start(_ id: Int) {}
            func name(_ output: Output) -> String { switch output { case .play: describe() case .stop, .later: "" } }
            func describe() -> String { "" }
        }
        """)
    // A function that only translates the case into text does not answer it.
    #expect(pairs(found.callbacks) == ["Session.press() > Driver.start(_:)", "Session.end() > Driver.perform(_:)"])
}

@Test func aClosureThatIsPassedOnIsRunByTheInnermostView() async throws {
    let found = try await graph("""
        import SwiftUI
        final class Model { func press() {} func release() {} }
        struct Press: ViewModifier {
            let onDown: (Int) -> Void
            func touch() { onDown(1) }
        }
        struct Key: View {
            let onDown: (Int) -> Void
            var body: some View { Text("a").modifier(Press(onDown: onDown)) }
        }
        struct Deck: View {
            let model: Model
            func key() -> some View {
                Key(onDown: { _ in model.press() })
            }
        }
        """)
    #expect(pairs(found.callbacks) == ["Press.touch() > Model.press()"])
}

@Test func aFunctionSetAsACallbackIsRunByWhoHasTheProperty() async throws {
    let found = try await graph("""
        final class Client {
            var onEvent: ((Int) -> Void)?
            func read() { onEvent?(1) }
        }
        final class Center {
            let client: Client = Client()
            func start() { client.onEvent = handle }
            func poke() { client.onEvent?(2) }
            func handle(_ n: Int) {}
        }
        """)
    // Setting it does not run it.
    #expect(pairs(found.callbacks) == ["Client.read() > Center.handle(_:)", "Center.poke() > Center.handle(_:)"])
}

@Test func aChangeLeadsToTheScreenThatShowsIt() async throws {
    let found = try await graph("""
        import SwiftUI
        @Observable final class Store { var items: [Int] = []; func load() { items = [1] } }
        struct ListScreen: View { let store: Store; var body: some View { Text("\\(store.items.count)") } }
        """)
    let updates = (found.callbacks ?? []).filter { $0.kind == .updates }
    #expect(pairs(updates) == ["Store.load() > ListScreen"])
    #expect(updates.first?.detail == "Store.items")
}

@Test func aMethodAnswersTheOneOfItsProtocol() async throws {
    let found = try await graph("""
        protocol Saving { func save(_ n: Int) }
        struct Disk: Saving { func save(_ n: Int) {}; func save() {} }
        """)
    #expect(pairs(found.edges.filter { $0.detail == "override" }) == ["Disk.save(_:) > Saving.save(_:)"])
}

@Test func timersSocketsAndMusicStartCode() async throws {
    let found = try await graph("""
        import CoreMIDI
        import Foundation
        final class Monitor {
            func start() {
                let timer = Timer(timeInterval: 10, repeats: true) { _ in self.tick() }
                RunLoop.main.add(timer, forMode: .common)
            }
            func listen(_ fd: Int32) {
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
                source.setEventHandler { self.tick() }
            }
            func block() -> MIDIReceiveBlock { return { _, _ in self.tick() } }
            func once() { _ = Timer(timeInterval: 10, repeats: false) { _ in self.tick() } }
            func tick() {}
        }
        """)
    let triggers = found.nodes.flatMap { node in (node.triggers ?? []).map { "\(node.name) \($0.kind.rawValue) \($0.event) \($0.detail ?? "-")" } }
    #expect(Set(triggers) == ["start() timer Timer 10", "listen(_:) message socket -", "block() message midi -"])
}
