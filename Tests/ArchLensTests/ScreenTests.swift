@testable import ArchLensCore
@testable import archlens
import Foundation
import SwiftParser
import SwiftSyntax
import Testing
@testable import SwiftAnalyzer

private let source = """
    import Network
    import SwiftUI
    @main struct Toy: App { var body: some Scene { WindowGroup { Home() } } }
    @Observable final class Model { var name = "Ada" }
    final class Server { let listener = try! NWListener(using: .tcp); init() { listener.start(queue: .main) } }
    final class Link { var connection: NWConnection?; func say() { connection?.send(content: nil, completion: .idempotent) } }
    enum Tone { case custom(Int), calm }
    struct Home: View { @Environment(Model.self) private var model; var body: some View { Text("a") } }
    private struct Row: View {
        private let title: String
        @Binding var isOn: Bool
        init(title: String, isOn: Binding<Bool>, tone: Tone = .calm) { self.title = title; _isOn = isOn }
        var body: some View { Toggle(title, isOn: $isOn) }
    }
    struct Card<Content: View>: View { let tone: Tone; let when: Date?; var note: String?; let names: [String]; let done: (Int) -> Bool; @ViewBuilder let content: Content; var body: some View { content } }
    struct Live: View { let server = Server(); var body: some View { Text("live") } }
    struct Holder: View { let live: Live; var body: some View { Text("holder") } }
    struct Opener: View { @State var server: Server?; var body: some View { Button("Start") { server = Server() } } }
    struct Talk: View { let link: Link; var body: some View { Button("Say") { link.say() }.onAppear { link.say() } } }
    struct Odd: View { let thing: Elsewhere; var body: some View { Text("odd") } }
    """

private func plan(skipped: Set<String> = []) async throws -> (ScreenPlan, URL) {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-screens-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root.appending(path: "Sources/Toy"), withIntermediateDirectories: true)
    try Data("import PackageDescription\nlet package = Package(name: \"Toy\", targets: [.executableTarget(name: \"Toy\")])".utf8).write(to: root.appending(path: "Package.swift"))
    try Data(source.utf8).write(to: root.appending(path: "Sources/Toy/App.swift"))
    return (ScreenPlan(try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: []), root: root, skipped: skipped), root)
}

@Test func screensThatStartRealThingsAreLeftOut() async throws {
    let (plan, root) = try await plan(skipped: ["type:Toy/Home"])
    defer { try? FileManager.default.removeItem(at: root) }
    // Also one that only holds such a screen. A button that starts a server is fine: nobody presses it.
    #expect(Set(plan.real.keys) == ["type:Toy/Live", "type:Toy/Holder"])
    #expect(plan.real["type:Toy/Live"]?.contains("NWListener.start") == true)
    #expect(Set(plan.screens) == ["type:Toy/Row", "type:Toy/Card", "type:Toy/Opener", "type:Toy/Talk"])
    #expect(plan.without["type:Toy/Odd"] == "It needs a Elsewhere, and ArchLens cannot make one up.")
}

@Test func samplesAreMadeFromTheDeclarations() async throws {
    let (plan, root) = try await plan()
    defer { try? FileManager.default.removeItem(at: root) }
    let app = try #require(plan.apps.first), code = Dictionary(uniqueKeysWithValues: app.samples.map { ($0.name, $0.code) })
    #expect(code["Row"] == "Row(title: \"Title\", isOn: .constant(true))")
    #expect(code["Card"] == "Card(tone: Tone.calm, when: nil, names: [\"Names\"], done: { _ in true }, content: { Text(\"Sample\") })")
    #expect(app.environment.map(\.name) == ["Model"])

    // What goes into the copy is valid Swift, and only the app's own start is gone.
    let samples = Dictionary(uniqueKeysWithValues: app.samples.enumerated().map { ($0.offset, $0.element) })
    for (environment, isPhone) in [([:], true), ([100_000: app.environment[0]], false)] {
        let files = ScreenMaker.injected(["Sources/Toy/App.swift": source], app: app, samples: samples, environment: environment, isPhone: isPhone)
        let text = try #require(files["Sources/Toy/App.swift"])
        #expect(!Parser.parse(source: text).hasError)
        #expect(text.contains(" struct Toy: App") && text.components(separatedBy: "@main").count == 2)
    }
}

@Test func picturesAreMadeOnlyForTheirOwnPage() async {
    let server = MapServer(port: 4170, map: { _ in Data() }, summary: { _, _ in "" }, flow: { _, _ in Data() }, open: { _, _, _ in },
                           screens: { action, id, skipped in Data("\(action) \(id ?? "-") \(skipped)".utf8) }, picture: { $0 == "a.png" ? Data([1]) : nil })
    func answer(_ request: String, origin: String? = nil) async -> String {
        String(decoding: await server.respond(to: "\(request) HTTP/1.1\r\nHost: 127.0.0.1:4170\r\n\(origin.map { "Origin: \($0)\r\n" } ?? "")\r\n"), as: UTF8.self)
    }
    #expect(await answer("POST /screens/start?id=1&skip=a%26b", origin: "http://127.0.0.1:4170").hasSuffix("start 1 [\"a&b\"]"))
    #expect(await answer("POST /screens/start?id=1").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("POST /screens/stop", origin: "https://example.com").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("GET /screens/start?id=1").hasPrefix("HTTP/1.1 404"))
    #expect(await answer("GET /screen.png?name=a.png").contains("image/png"))
    #expect(await answer("GET /screen.png?name=../screens.json").hasPrefix("HTTP/1.1 404"))
}
