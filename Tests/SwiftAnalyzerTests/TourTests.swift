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

private func tour(_ files: [String: String]) async throws -> Tour {
    let graph = try await graph(files)
    return Tour(graph, plain: Plain(graph))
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
    let tour = try await tour([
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
    ])
    // The same file is not told twice: the most used ones are not also the most connected.
    #expect(tour.steps.map(\.kind) == [.start, .screens, .flow, .used, .linked])
    #expect(tour.steps[0].items.map(\.name) == ["Shop"])
    #expect(tour.steps[0].items[0].note["en"] == "Starts App. Opens Home.")
    #expect(tour.steps[1].items.map(\.name) == ["Home"])
    // “Buy” goes through more files than “Look”, and one screen is told once.
    #expect(tour.steps[2].title["tr"] == "Biri “Buy” düğmesini kullanır")
    #expect(tour.steps[2].flow?.tap == 1)
    #expect(tour.steps[2].flow?.files == 3)
    #expect(Set(tour.steps[3].items.map(\.name)) == ["Core.swift", "Store.swift"])

    let text = tour.markdown(project: "Shop", language: "tr")
    #expect(text.hasPrefix("# Shop: projeye giriş turu\n\n## 1. Nerede başlıyor\n"))
    #expect(text.contains("2. **`buy()`**"))
}

@Test func leavesOutStepsWithNothingToShow() async throws {
    #expect(try await tour(["Lib/A.swift": "func a() {}"]).steps.isEmpty)
}

@Test func showsTheAppBeforeItsMainType() async throws {
    let tour = try await tour([
        "Host/A.swift": "@main enum Main { static func main() { Host.main() } }",
        "Host/B.swift": "struct Host: App { var body: some Scene { WindowGroup { Text(\"a\") } } }",
    ])
    #expect(tour.steps[0].items.map(\.name) == ["Host", "Main"])
    #expect(tour.steps[0].items[1].note["en"] == "Also starts here: runs before Host.")
}

@Test func startsAtMainTypes() async throws {
    let tour = try await tour([
        "Tool/Tool.swift": "@main struct Tool: AsyncParsableCommand { static func main() {} }",
        "Tool/A.swift": "struct A {}",
    ])
    #expect(tour.steps.map(\.kind) == [.start])
    #expect(tour.steps[0].items.map(\.name) == ["Tool"])
}

@Test func warnsAboutFilesThatWorkOutsideWithoutTests() async throws {
    let save = "try? FileManager.default.removeItem(atPath: \"a\")"
    let tour = try await tour([
        "App/Disk.swift": "func clean() { \(save) }", "App/Safe.swift": "func tidy() { \(save) }",
        "App/A.swift": "func a() { clean(); tidy() }", "App/B.swift": "func b() { clean(); tidy() }",
        "AppTests/T.swift": "@testable import App\nfunc testTidy() { tidy() }",
    ])
    let risky = tour.steps.first { $0.kind == .risky }
    #expect(risky?.items.map(\.name) == ["Disk.swift"])
    #expect(risky?.items.first?.note["en"] == "Can write files. 2 files use it.")
}
