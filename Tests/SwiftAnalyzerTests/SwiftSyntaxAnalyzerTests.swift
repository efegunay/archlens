import ArchLensCore
import Foundation
import Testing
@testable import SwiftAnalyzer

/// Writes `files` to a temporary directory and scans it.
private func scan(_ files: [String: String], excluding: Set<String> = ["build"]) async throws -> Graph {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    for (path, source) in files {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: url)
    }
    let graph = try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: excluding)
    let ids = Set(graph.nodes.map(\.id))
    #expect(ids.count == graph.nodes.count)
    #expect(graph.edges.allSatisfy { ids.contains($0.from) && ids.contains($0.to) })
    return graph
}

private extension Graph {
    func node(_ id: String) throws -> Node { try #require(nodes.first { $0.id == id }, "no node \(id)") }
    /// "from > to" of every edge of one kind.
    func pairs(_ kind: Edge.Kind) -> Set<String> {
        Set(edges.filter { $0.kind == kind }.map { "\($0.from) > \($0.to)" })
    }
}

@Test func collectsDeclarationsAndContainment() async throws {
    let graph = try await scan(["App/Model.swift": """
        protocol Store {}
        class Base {}
        final class Model: Base, Store {
            enum Phase { case idle }
            init(id: Int) {}
            func load(from url: String, _ force: Bool) {
                func helper() {}
            }
        }
        extension Model: Codable { func reset() {} }
        """, "build/Generated.swift": "struct Skipped {}", ".hidden/Copy.swift": "struct Hidden {}"])

    #expect(try graph.node("module:App").path == "App")
    let model = try graph.node("type:App/Model")
    #expect(model.declaration == "class")
    #expect(model.lineRange == LineRange(start: 3, end: 9))
    #expect(model.inheritedTypes == ["Base", "Store"])
    #expect(try graph.node("type:App/Model.Phase").parent == model.id)
    #expect(try graph.node("function:App/Model.load(from:_:)").parent == model.id)
    #expect(try graph.node("function:App/Model.reset()").parent == "extension:App/Model.swift/Model")
    #expect(graph.nodes.filter { $0.kind == .function }.count == 3)
    #expect(graph.pairs(.inherits) == ["type:App/Model > type:App/Base"])
    #expect(graph.pairs(.conforms) == ["type:App/Model > type:App/Store"])
    #expect(graph.pairs(.references) == ["extension:App/Model.swift/Model > type:App/Model"])
    #expect(!graph.nodes.contains { ["Skipped", "Hidden"].contains($0.name) })
}

@Test func findsScreensStateAndNavigation() async throws {
    let graph = try await scan(["App/Screens.swift": """
        import SwiftUI
        @Observable class Store {}
        struct Main: App {
            @State private var store = Store()
            var body: some Scene { WindowGroup { Home(store: store) } }
        }
        struct Home: View {
            @Bindable var store: Store
            @State private var shown = false
            @Environment(Store.self) private var shared
            var body: some View {
                NavigationLink { Detail() } label: { Badge() }
                NavigationLink(destination: Help()) { Badge() }
                    .sheet(isPresented: $shown, onDismiss: { shown = false }) { VStack { Options() } }
            }
        }
        struct Detail {}
        extension Detail: View { var body: some View { Text("") } }
        struct Help: View { var body: some View { Text("") } }
        struct Badge: View { var body: some View { Text("") } }
        struct Options: View { var body: some View { Text("") } }
        """])

    #expect(Set(graph.nodes.filter { $0.kind == .screen }.map(\.name)) == ["Home", "Detail", "Help", "Badge", "Options"])
    #expect(try graph.node("type:App/Home").state == [
        StateProperty(name: "store", wrapper: "Bindable", type: "Store"),
        StateProperty(name: "shown", wrapper: "State", type: nil),
        StateProperty(name: "shared", wrapper: "Environment", type: "Store"),
    ])
    #expect(graph.pairs(.ownsState) == ["type:App/Main > type:App/Store", "type:App/Home > type:App/Store"])
    #expect(graph.pairs(.navigates) == [
        "type:App/Main > type:App/Home", "type:App/Home > type:App/Detail",
        "type:App/Home > type:App/Help", "type:App/Home > type:App/Options",
    ])
}

@Test func resolvesCallsByScopeAndLabels() async throws {
    let graph = try await scan(["App/Calls.swift": """
        func log(_ text: String) {}
        struct Tool {
            static func make() -> Tool { Tool() }
            func run(_ count: Int, then: () -> Void = {}) { step(); self.step(); log("") }
            func run(name: String) { run(1) }
            func step() {}
            func shadow(step: () -> Void) { step() }
            func other() { close(now: true) }
            func close() {}
        }
        func main() { Tool.make() }
        struct Script {
            func play(_ app: Int, _ text: String, done: () -> Void) { play(text) {} }
            func play(_ text: String, done: () -> Void) {}
        }
        struct Limits { static let top = 1; func read() -> Int { Self.top } }
        """])

    #expect(!graph.pairs(.references).contains("function:App/Limits.read() > type:App/Limits"))
    #expect(graph.pairs(.calls) == [
        "function:App/Tool.make() > type:App/Tool",
        "function:App/Tool.run(_:then:) > function:App/Tool.step()",
        "function:App/Tool.run(_:then:) > function:App/log(_:)",
        "function:App/Tool.run(name:) > function:App/Tool.run(_:then:)",
        "function:App/main() > function:App/Tool.make()",
        "function:App/Script.play(_:_:done:) > function:App/Script.play(_:done:)",
    ])
    #expect(graph.edges.filter { $0.kind != .contains }.allSatisfy { (0.6...0.8).contains($0.confidence) })
}

@Test func sameNameResolvesToTheVisibleType() async throws {
    let graph = try await scan([
        "A/Style.swift": "struct Style {}", "B/Style.swift": "struct Style {}",
        "B/Private.swift": "private struct Secret {}",
        "B/Use.swift": "struct Use { var style: Style; var secret: Secret }",
        "C/Use.swift": "import A\nstruct Use { var style: Style }",
        "D/Use.swift": "struct Use { var style: Style }",
    ])
    #expect(graph.pairs(.references) == ["type:B/Use > type:B/Style", "type:C/Use > type:A/Style"])
}

@Test func readsTargetsFromPackageAndXcodeProject() async throws {
    let graph = try await scan([
        "Pkg/Package.swift": """
            let package = Package(name: "P", targets: [
                .target(name: "Core"),
                .testTarget(name: "CoreTests", dependencies: [.target(name: "Core")], path: "Checks"),
            ])
            """,
        "Pkg/Sources/Core/Deep/A.swift": "", "Pkg/Checks/T.swift": "", "Loose/L.swift": "",
        "Apps/Phone/Main.swift": "", "Sync/Sub/S.swift": "",
        "X.xcodeproj/project.pbxproj": """
            // !$*UTF8*$!
            { objects = {
                P = { isa = PBXProject; mainGroup = G; targets = (T, U); };
                G = { isa = PBXGroup; children = (H, S); sourceTree = "<group>"; };
                H = { isa = PBXGroup; path = "Apps/Phone"; children = (F); sourceTree = "<group>"; };
                F = { isa = PBXFileReference; path = Main.swift; sourceTree = "<group>"; };
                S = { isa = PBXFileSystemSynchronizedRootGroup; path = Sync; sourceTree = "<group>"; };
                T = { isa = PBXNativeTarget; name = PhoneApp; buildPhases = (B); };
                B = { isa = PBXSourcesBuildPhase; files = (BF); };
                BF = { isa = PBXBuildFile; fileRef = F; };
                U = { isa = PBXNativeTarget; name = SyncApp; buildPhases = (); fileSystemSynchronizedGroups = (S); };
            }; }
            """,
    ])
    let parents = Dictionary(uniqueKeysWithValues: graph.nodes.filter { $0.kind == .file }.map { ($0.path, $0.parent) })
    #expect(parents == [
        "Pkg/Package.swift": "module:Pkg", "Pkg/Sources/Core/Deep/A.swift": "module:Core",
        "Pkg/Checks/T.swift": "module:CoreTests", "Loose/L.swift": "module:Loose",
        "Apps/Phone/Main.swift": "module:PhoneApp", "Sync/Sub/S.swift": "module:SyncApp",
    ])
}

@Test func readsDeeplyNestedCodeWhole() async throws {
    let depth = 40
    let body = String(repeating: "VStack { ", count: depth) + "Leaf()" + String(repeating: " }", count: depth)
    let graph = try await scan(["App/Deep.swift": "struct Leaf {}\nfunc deep() { \(body) }\nstruct After {}"])
    #expect(graph.metadata.filesWithSyntaxErrors.isEmpty)
    #expect(graph.pairs(.calls) == ["function:App/deep() > type:App/Leaf"])
    _ = try graph.node("type:App/After")
}

@Test func hiddenFileDoesNotHideItsDirectory() async throws {
    let graph = try await scan(["S/.DS_Store": "", "S/A/a.swift": "", "S/B/b.swift": "", "S/c.swift": "", "S/z.swift": ""])
    #expect(graph.nodes.filter { $0.kind == .file }.count == 4)
}

@Test func missingDirectoryThrows() async {
    await #expect(throws: (any Error).self) {
        try await SwiftSyntaxAnalyzer().analyze(root: URL(filePath: "/nonexistent-archlens"), excluding: [])
    }
}
