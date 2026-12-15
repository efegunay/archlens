@testable import ArchLensCore
import Foundation
import Testing
@testable import SwiftAnalyzer

private func graph(_ files: [String: String]) async throws -> Graph {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-plain-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    for (path, source) in files {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: url)
    }
    return try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: [])
}

@Test func readsWhatTypesKeep() {
    let facts = FactCollector.collect(path: "A.swift", source: """
        import SwiftUI
        struct Cart {
            let items: [Item], owner: User?
            private var isOpen = false
            var total = Money(1)
            var names = [String]()
            var later = make()
            var seen = 0 { didSet { } }
            var count: Int { items.count }
            var other: Int { get { 1 } set { } }
            static let shared = Cart()
            func add() { let local = 1 }
        }
        enum Mode { case on, off(Int); var isOn: Bool { true } }
        """)
    #expect(facts.declarations.first { $0.name == "Cart" }?.members == [
        Member(name: "items", type: "[Item]"), Member(name: "owner", type: "User?"), Member(name: "isOpen", type: "Bool", isPrivate: true),
        Member(name: "total", type: "Money"), Member(name: "names", type: "[String]"), Member(name: "later"), Member(name: "seen", type: "Int"),
    ])
    #expect(facts.declarations.first { $0.name == "Mode" }?.members == [Member(name: "on", isCase: true), Member(name: "off", isCase: true)])
}

@Test(arguments: [
    ("renewToken()", "Renews the token"), ("fetchURL(_:)", "Gets the URL"), ("isValid(_:)", "Checks “is valid”"), ("applyAll()", "Applies all"),
    ("connectionLost()", "Responds to “connection lost”"), ("didFinishLaunching()", "Responds to “finish launching”"), ("cart()", "Runs “cart”"),
    ("openIPadPage()", "Opens the iPad page"), ("addNewItem()", "Adds a new item"),
])
func saysWhatAFunctionDoes(name: String, text: String) {
    #expect(Words.capitalized(Words.action(name, thirdPerson: true)) == text)
}

@Test func namesThingsPlainly() {
    #expect(Words.thing("PageEditorView", isScreen: true) == "Page editor")
    #expect(Words.thing("ContentView", isScreen: true) == "Main screen")
    #expect(Words.thing("connectedIDs") == "Connected IDs")
    #expect(Words.thing("OBSClientState") == "OBS client state")
    #expect(Words.thing("iPadConfig") == "iPad settings")
    let place = Node(id: "f", kind: .function, name: "body", path: "A.swift")
    func tap(_ trigger: String, icon: String? = nil, action: String? = nil) -> String {
        Words.tap(Tap(title: nil, lines: LineRange(start: 7, end: 7), hint: .init(trigger: trigger, icon: icon, action: action)), in: place)
    }
    #expect(tap("Button", action: "press(.transport(.tempoUp))") == "Tempo up")
    #expect(tap("onEnded", action: "sentSteps = 0") == "Drag: change “sent steps”")
    #expect(tap("Button", icon: "xmark.circle.fill") == "Xmark button")
}

@Test func keepsOnlyCommentsForEveryone() {
    #expect(Words.plain("Draws the current page") == "Draws the current page.")
    for doc in ["Calls `press`.", "Parses the JSON payload.", "Wraps RemoteController for tests.", "short", "lower case start of a comment", nil] { #expect(Words.plain(doc) == nil) }
}

@Test func readsTheReadme() {
    #expect(Words.summary("""
        # Shop
        ![Badge](x.svg)

        **Shop** sells [things](https://example.com) v1.2 online. It runs on
        a Mac. And a third sentence.

        More.
        """)?.hasSuffix("sells things v1.2 online. It runs on a Mac.") == true)
    #expect(Words.summary("# Shop\n\n```\ncode here that is long enough\n```") == nil)
}

private let twoApps = [
    "Phone/App.swift": """
        import SwiftUI
        import UIKit
        @main struct PhoneApp: App { var body: some Scene { WindowGroup { DeckView(deck: DeckController()) } } }
        struct DeckView: View {
            let deck: DeckController
            var body: some View { Button("Play") { deck.play() } }
        }
        @Observable class DeckController {
            var isPlaying = false
            let connection = DeckConnection()
            func play() { isPlaying = true; connection.send() }
        }
        class DeckConnection { func send() { URLSession.shared.dataTask(with: url) } }
        """,
    "Desktop/App.swift": """
        import AppKit
        import SwiftUI
        @main struct DesktopApp: App { var body: some Scene { MenuBarExtra("Deck") { PanelView(host: HostController()) } } }
        struct PanelView: View { let host: HostController; var body: some View { Button("Quit") { host.stop() } } }
        @Observable class HostController { var isOn = true; let server = HostServer(); func stop() { isOn = false; server.stop() } }
        class HostServer {
            let runner = ActionRunner()
            func listen() { let listener = NWListener(using: .tcp); listener.start(queue: .main); runner.run() }
            func stop() {}
        }
        class ActionRunner { func run() { let process = Process(); process.run() } }
        """,
]

@Test func drawsTheWayFromATapToTheOtherApp() async throws {
    let map = try await graph(twoApps), plain = Plain(map)
    #expect(plain.apps.map(\.name) == ["iPhone and iPad app", "Mac app"])
    let parts = Dictionary(uniqueKeysWithValues: plain.parts.map { ($0.id, $0) })
    let stops = [plain.path.first?.from].compactMap { $0 } + plain.path.map(\.to)
    #expect(stops.compactMap { parts[$0]?.name } == ["Deck", "Deck controller", "Deck connection", "Host server", "Action runner"])
    #expect(stops.compactMap { parts[$0]?.layer } == [.see, .does, .talks, .talks, .talks])
    // Nothing in the code joins the two apps.
    #expect(plain.path.dropFirst(2).first?.isGuess == true)
    #expect(parts[stops.dropFirst(3).first ?? ""]?.purpose == "Waits for messages from the network and answers them.")

    // Every part can be drawn: its types exist, and each type is in one part.
    let types = plain.parts.flatMap(\.types)
    #expect(Set(types).count == types.count)
    #expect(types.allSatisfy { plain.names[$0] != nil && plain.purposes[$0] != nil })

    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    #expect(try encoder.encode(plain) == encoder.encode(Plain(map)))
}

@Test func describesALibraryAndAnEmptyProject() async throws {
    let library = Plain(try await graph(["Kit/A.swift": "public struct Price { let cents: Int }"]))
    #expect(library.apps.map(\.name) == ["Kit"])
    #expect(library.apps.first?.isApp == false && library.path.isEmpty)
    let empty = Plain(try await graph(["README.md": "x"]))
    #expect(empty.apps.isEmpty && empty.parts.isEmpty)
    #expect(empty.summary.hasSuffix("has no Swift code yet."))
}
