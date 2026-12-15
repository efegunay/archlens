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

@Test func hintsAtTapsWithoutATitle() async throws {
    let hints = try await graph("""
        import SwiftUI
        struct Key: View { let symbol: String; let run: () -> Void; var body: some View { Button(action: run) { Image(systemName: symbol) } } }
        struct Bar: View {
            var body: some View {
                Key(symbol: "play.fill") { player.start(at: 0) }
                Text("").onTapGesture { guard on else { return stop() }; let x = find(); withAnimation { selected = x } }
                Text("").onSubmit(save)
                Text("").onTapGesture {}
                AppField(action: key.action) { pick($0) }
                Button { go() } label: { if on { Image(systemName: "check") } }
                Button { count = 1; send(one: "a long first value", two: "a long second value") } label: { icon }
            }
        }
        """).nodes.first { $0.name == "Bar" }?.taps?.map(\.hint)
    #expect(hints == [
        .init(trigger: "Key", icon: "play.fill", action: "player.start(at: 0)"), .init(trigger: "onTapGesture", action: "selected = x"),
        .init(trigger: "onTapGesture"), .init(trigger: "AppField", action: "pick($0)"), .init(trigger: "Button", action: "go()"),
        .init(trigger: "Button", action: "send(…)"),
    ])
}

@Test func findsButtonsMadeByTheProjectsOwnViews() async throws {
    let graph = try await graph("""
        import SwiftUI
        struct MenuItem: View {
            let title: String
            let run: () -> Void
            var body: some View { Button(action: run) { Text(title) } }
        }
        struct Plain: View {
            let done: () -> Void
            var body: some View { Text("x").onAppear(perform: done) }
        }
        struct Sheet: View {
            let save: () -> Void
            let close: () -> Void
            var body: some View {
                Button("Cancel", action: close)
                Button("Save") { save() }
            }
        }
        struct Home: View {
            @State private var on = false
            var model = Model()
            var body: some View {
                MenuItem(title: "Quit") { model.quit() }
                MenuItem(title: "Open", run: model.open)
                Plain { model.quit() }
                Sheet(save: model.open) {
                    on = false
                }
                row("Trace", button: "Record") { model.quit() }
                Button("Add", action: add)
            }
            func add() {}
            private func row(_ title: String, button: String, action: @escaping () -> Void) -> some View {
                Button(button) { action() }
            }
        }
        struct Model { func quit() {}; func open() {} }
        """)
    let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
    #expect(nodes["type:App/Home"]?.taps?.map(\.title) == ["Quit", "Open", "Save", "Cancel", "Trace", "Add"])
    // The button inside belongs to whoever passes the action.
    #expect(nodes["type:App/MenuItem"]?.taps == nil)
    #expect(nodes["function:App/Home.row(_:button:action:)"]?.taps == nil)
    #expect(Flow(from: "type:App/Home", tap: 1, in: graph)?.start.steps.map(\.name) == ["Model.open()"])
    #expect(Flow(from: "type:App/Home", tap: 5, in: graph)?.start.steps.map(\.name) == ["Home.add()"])
}

@Test func findsControlsAndTheirTitles() async throws {
    let taps = try await graph("""
        import SwiftUI
        struct Home: View {
            @State private var on = false
            var body: some View {
                Toggle("Zoom", isOn: Binding(get: { on }, set: { _ in zoom() }))
                Toggle("Plain", isOn: $on)
                Picker(selection: Binding(get: { 1 }, set: { pick($0) })) { Text("First") } label: { Text("Camera") }
                Slider(value: Binding { 1 } set: { pick($0) }).accessibilityLabel("Volume for \\(name)")
                Button(on ? "Stop" : "Start") { zoom() }
                Button("\\(name)") { zoom() }
            }
        }
        """).nodes.first { $0.name == "Home" }?.taps
    #expect(taps?.map(\.title) == ["Zoom", "Camera", "Volume for …", "Stop / Start", nil])
}

@Test func findsScreensInAppKitWindows() async throws {
    let graph = try await graph("""
        import SwiftUI
        struct Main: View { var body: some View { Text("") } }
        final class Model {
            func show() { window.contentView = NSHostingView(rootView: Main().environmentObject(self)) }
        }
        """)
    let edge = graph.edges.first { $0.kind == .navigates }
    #expect(edge?.from == "type:App/Model" && edge?.to == "type:App/Main" && edge?.detail == "NSHostingView")
}
