import ArchLensCore
import Foundation
import Testing
@testable import SwiftAnalyzer

private func graph(_ files: [String: String]) async throws -> Graph {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-tour-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    for (path, source) in files {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: url)
    }
    return try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: [])
}

@Test func readsTapsAndDocs() {
    let facts = FactCollector.collect(path: "A.swift", source: """
        /// Shows the cart (spec.md 5.1, "Cart") with prices (6.4, K7). And more.
        /// Still the first paragraph.
        ///
        /// Not this.
        struct Cart: View {
            var body: some View {
                Button("Pay") {
                    pay()
                }
                Button(action: pay) { Label("Again", systemImage: "gear") }
                Button { pay() } label: { Image(systemName: "x") }
                Text("Hi").onTapGesture { pay() }
            }
        }
        """)
    #expect(facts.declarations[0].doc == "Shows the cart with prices.")
    #expect(facts.declarations[0].taps == [
        Tap(title: "Pay", lines: LineRange(start: 7, end: 9)),
        Tap(title: "Again", lines: LineRange(start: 10, end: 10)),
        Tap(title: nil, lines: LineRange(start: 11, end: 11), hint: .init(trigger: "Button", icon: "x", action: "pay()")),
        Tap(title: nil, lines: LineRange(start: 12, end: 12), hint: .init(trigger: "onTapGesture", action: "pay()")),
    ])
}

@Test func guidesThroughAProject() async throws {
    let tour = Tour(try await graph([
        "App/App.swift": """
            import SwiftUI
            import Core
            struct Shop: App { var body: some Scene { WindowGroup { Home() } } }
            struct Home: View {
                var body: some View {
                    Button("Look") { near() }
                    Button("Buy") {
                        buy()
                    }
                }
            }
            func near() {}
            extension Color { static func brand() {} }
            func paint() { Color.brand() }
            """,
        "App/Store.swift": "import Core\nfunc buy() { send(Order()) }",
        "Core/Core.swift": "public struct Order {}\npublic func send(_ order: Order) { write() }\nfunc write() {}",
        "CoreTests/T.swift": "import Core\nfunc testSend() { send(Order()) }",
    ]))
    #expect(tour.steps.map(\.kind) == [.start, .modules, .screens, .types, .flow])
    #expect(tour.steps[0].items.map(\.name) == ["Shop"])
    #expect(tour.steps[0].items[0].note["en"] == "Starts App. Opens Home.")
    #expect(tour.steps[1].items.map(\.name) == ["App", "Core", "CoreTests"])
    #expect(tour.steps[1].items[1].note["en"]?.hasPrefix("Shared code for App. 1 file.") == true)
    #expect(tour.steps[3].items.map(\.name) == ["Order"])
    // It ends where the calls stop reaching new files.
    #expect(tour.steps[4].items.map(\.name) == ["Home", "buy()", "send(_:)"])
    #expect(tour.steps[4].items[0].note["tr"] == "Biri “Buy” düğmesine dokunur.")

    let text = tour.markdown(project: "Shop", language: "tr")
    #expect(text.hasPrefix("# Shop: projeye giriş turu\n\n## 1. Nerede başlıyor\n"))
    #expect(text.contains("2. **`buy()`**"))
}

@Test func leavesOutStepsWithNothingToShow() async throws {
    #expect(Tour(try await graph(["Lib/A.swift": "func a() {}"])).steps.map(\.kind) == [.modules])
}

@Test func showsTheAppBeforeItsMainType() async throws {
    let tour = Tour(try await graph([
        "Host/A.swift": "@main enum Main { static func main() { Host.main() } }",
        "Host/B.swift": "struct Host: App { var body: some Scene { WindowGroup { Text(\"a\") } } }",
    ]))
    #expect(tour.steps[0].items.map(\.name) == ["Host", "Main"])
    #expect(tour.steps[0].items[1].note["en"] == "Also starts here: runs before Host.")
}

@Test func startsAtMainTypes() async throws {
    let tour = Tour(try await graph([
        "Tool/Tool.swift": "@main struct Tool: AsyncParsableCommand { static func main() {} }",
        "Tool/A.swift": "struct A {}",
    ]))
    #expect(tour.steps.map(\.kind) == [.start, .modules])
    #expect(tour.steps[0].items.map(\.name) == ["Tool"])
    #expect(tour.steps[1].items[0].note["en"] == "A program. 2 files.")
}
