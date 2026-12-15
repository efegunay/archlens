import ArchLensCore
import Foundation
import Testing
@testable import SwiftAnalyzer

private func graph(_ source: String) async throws -> Graph {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-flow-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appending(path: "App"), withIntermediateDirectories: true)
    try Data(source.utf8).write(to: root.appending(path: "App/A.swift"))
    return try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: [])
}

private let source = """
    import SwiftUI
    @Observable final class Store {
        var items: [Int] = []
        @ObservationIgnored var cache = 0
        var disk: Disk? = Disk()
        init() { items = [1] }
        func add() { items.append(1); cache = 2; helper(); forward() }
        func helper() { tidy() }
        func tidy() {}
        func forward() { self.disk?.save() }
    }
    protocol Saving { func save() }
    struct Disk: Saving {
        func save() {
            try? FileManager.default.removeItem(at: url)
            try? data.write(to: url)
            Remote().send()
            again()
        }
        func again() { save() }
    }
    struct Remote {
        func send() { let session = URLSession.shared; session.dataTask(with: url) }
    }
    struct Home: View {
        @State private var shown = false
        @Environment(Store.self) private var store
        var body: some View {
            Button("Show") { shown = true }
            Button("Add") {
                store.add()
            }
            Button("Add again") {
                store.add()
            }
            Text("").onTapGesture { store.helper() }
        }
    }
    """

@Test func readsEffects() async throws {
    let nodes = Dictionary(uniqueKeysWithValues: try await graph(source).nodes.map { ($0.id, $0.effects ?? []) })
    func effects(_ id: String) -> [String] { nodes[id]!.map { "\($0.kind.rawValue) \($0.what)" } }
    #expect(effects("function:App/Store.add()") == ["state Store.items"])
    #expect(effects("function:App/Store.init()").isEmpty)
    #expect(effects("function:App/Disk.save()") == ["fileWrite FileManager.removeItem(at:)", "fileWrite write(to:)"])
    #expect(effects("function:App/Remote.send()") == ["network URLSession.dataTask(with:)"])
    #expect(effects("type:App/Home") == ["state Home.shown"])
}

@Test func followsATapToItsEffects() async throws {
    let graph = try await graph(source)
    let starts = graph.flowStarts(matching: "Add again")
    #expect(starts.map(\.tap) == [2])
    let flow = try #require(Flow(from: starts[0].id, tap: starts[0].tap, in: graph))
    #expect(flow.title == "Add again")
    #expect(flow.start.effects.isEmpty)
    let add = try #require(flow.start.steps.first)
    #expect(flow.start.steps.count == 1 && add.name == "Store.add()" && add.calledAt == 34)
    #expect(add.helpers.map(\.name) == ["Store.helper()"])
    // forward() only passes the call on.
    let save = try #require(add.steps.first)
    #expect(save.name == "Disk.save()" && save.via == ["Store.forward()"])
    #expect(save.steps.map(\.name) == ["Remote.send()", "Disk.again()"])
    #expect(flow.effects.map(\.effect.kind) == [.state, .fileWrite, .fileWrite, .network])
    #expect(flow.unbuilt == ["App/A.swift"])
    #expect(flow.markdown(language: "tr").contains("Dosyaya yazar: `FileManager.removeItem(at:)`"))

    let short = try #require(Flow(from: starts[0].id, tap: starts[0].tap, in: graph, depth: 1))
    #expect(short.start.steps[0].cut == 2)
}

@Test func showsCallsWhenNothingHasAnEffect() async throws {
    let graph = try await graph(source)
    let flow = try #require(Flow(from: "type:App/Home", tap: 3, in: graph))
    #expect(flow.effects.isEmpty)
    #expect(flow.start.steps.map(\.name) == ["Store.helper()"])
    #expect(flow.start.steps[0].steps.map(\.name) == ["Store.tidy()"])
    #expect(Flow(from: "type:App/Home", tap: 9, in: graph) == nil)
    #expect(Flow(from: "type:App/Home", in: graph) == nil)
}

@Test func namesTapsByTheirTextNotTheirIcon() async throws {
    let body = """
        struct Bar: View {
            var body: some View {
                Button { go() } label: { icon("plus") }.help("x").accessibilityLabel("Add Page")
                Button { go() } label: { icon("chevron.up") }
                Key(title: 1, action: go)
            }
        }
        """
    #expect(try await graph("import SwiftUI\n" + body).nodes.first { $0.name == "Bar" }?.taps?.map(\.title) == ["Add Page", nil, nil])
    // Without SwiftUI, an `action:` argument is plain data.
    #expect(try await graph(body).nodes.first { $0.name == "Bar" }?.taps?.count == 2)
}
