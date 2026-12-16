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

// MARK: What starts code besides a screen

private extension Graph {
    /// "kind event detail" of everything that starts code.
    var starts: Set<String> {
        Set(nodes.flatMap { $0.triggers ?? [] }.map { [$0.kind.rawValue, $0.event, $0.detail].compactMap(\.self).joined(separator: " ") })
    }
}

@Test func findsWebAddressesWithTheirPrefixes() async throws {
    let graph = try await scan([
        "App/routes.swift": """
            import Vapor
            func routes(_ app: Application) throws {
                app.get { req in home() }
                let api = app.grouped("api")
                api.post("login") { req in home() }
                try api.register(collection: TodoController())
            }
            func home() {}
            """,
        "App/TodoController.swift": """
            import Vapor
            struct TodoController: RouteCollection {
                func boot(routes: RoutesBuilder) throws {
                    let todos = routes.grouped("todos")
                    todos.get(use: index)
                    todos.delete(":id", use: self.remove)
                }
                func index(req: Request) async throws -> [String] { [] }
                func remove(req: Request) async throws {}
            }
            """,
        "Bird/Bird.swift": """
            import Hummingbird
            func build() {
                let router = Router()
                router.addRoutes(PostController().endpoints, atPath: "/posts")
            }
            struct PostController {
                var endpoints: RouteCollection<Context> { RouteCollection(context: Context.self).get(":id", use: show) }
                func show(request: Request, context: Context) {}
            }
            """,
        "App/Plain.swift": "func plain(cache: Cache) { cache.get(\"no address\") }",
    ])
    #expect(graph.starts == ["web path /", "web path POST /api/login", "web path /api/todos", "web path DELETE /api/todos/:id", "web path /posts/:id"])
    let index = try graph.node("function:App/TodoController.index(req:)")
    #expect(index.triggers?.map(\.detail) == ["/api/todos"])
}

@Test func findsCommands() async throws {
    let graph = try await scan(["Tool/Tool.swift": """
        import ArgumentParser
        @main struct Tool: ParsableCommand {
            static let configuration = CommandConfiguration(commandName: "tool", subcommands: [Copy.self])
        }
        struct Copy: ParsableCommand {
            @Flag var force = false
            @Option(name: .long) var outputPath: String
            func run() throws { copy() }
        }
        func copy() {}
        """, "Scripts/make.swift": "#!/usr/bin/swift\nmake()\nfunc make() {}"])
    #expect(graph.starts == ["script command tool copy --force --output-path", "script main swift Scripts/make.swift"])
    #expect(graph.pairs(.calls).contains("file:Scripts/make.swift > function:Scripts/make()"))
}

@Test func findsWhatTheSystemStarts() async throws {
    let graph = try await scan(["App/System.swift": """
        import AppIntents
        import SwiftUI
        import WidgetKit
        struct Provider: TimelineProvider {
            func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) { completion(load()) }
        }
        struct AddFeed: AppIntent {
            static let title: LocalizedStringResource = "Add Feed"
            func perform() async throws -> some IntentResult { .result() }
        }
        struct Home: View {
            var body: some View { Text("a").onOpenURL { open($0) } }
            func open(_ url: URL) {}
        }
        """])
    #expect(graph.starts.isSuperset(of: ["system widget", "system intent Add Feed"]))
    #expect(graph.starts.contains { $0.hasPrefix("system url") })
}

@Test func followsStoryboardsAndMadeControllers() async throws {
    let graph = try await scan([
        "App/Main.storyboard": """
            <document><scenes><scene><objects>
            <viewController id="a" sceneMemberID="viewController" customClass="ListController"><connections><segue destination="b" kind="show"/></connections></viewController>
            </objects></scene><scene><objects><viewController id="b" sceneMemberID="viewController" storyboardIdentifier="Detail" customClass="DetailController"/></objects></scene></scenes></document>
            """,
        "App/Controllers.swift": """
            import UIKit
            class ListController: UIViewController {
                func settings() {
                    let next = SettingsController()
                    navigationController?.pushViewController(next, animated: true)
                }
            }
            class DetailController: UIViewController {}
            class SettingsController: UIViewController {}
            """,
    ])
    let opens = graph.pairs(.navigates)
    #expect(opens.contains { $0.hasSuffix("> type:App/DetailController") || $0.hasSuffix("> screen:App/DetailController") })
    #expect(opens.contains { $0.hasSuffix("/SettingsController") })
}

@Test func followsActionsOfTheComposableArchitecture() async throws {
    let graph = try await scan(["App/Counter.swift": """
        import ComposableArchitecture
        import SwiftUI
        @Reducer struct Counter {
            @ObservableState struct State { var count = 0 }
            enum Action { case addTapped, loaded(Int) }
            var body: some ReducerOf<Self> {
                Reduce { state, action in
                    switch action {
                    case .addTapped:
                        state.count += 1
                        return .send(.loaded(1))
                    case .loaded:
                        return .none
                    }
                }
            }
        }
        struct CounterView: View {
            let store: StoreOf<Counter>
            var body: some View { Button("Add") { store.send(.addTapped) } }
        }
        """])
    let reached = graph.pairs(.calls).filter { $0.contains("addTapped") || $0.contains("add tapped") || $0.contains("loaded") }
    #expect(reached.count == 2, "\(graph.pairs(.calls))")
    #expect(graph.nodes.contains { $0.effects?.contains { $0.kind == .state } == true })
}

@Test func findsDatabaseCalls() async throws {
    let source = """
        func find(db: Database) async throws { _ = try await Todo.query(on: db).all() }
        func keep(todo: Todo, db: Database) async throws { try await todo.save(on: db) }
        func other(list: inout Set<Int>) { list.insert(1) }
        """
    let graph = try await scan(["App/Data.swift": "import Fluent\n" + source, "Plain/Data.swift": source])
    let effects = graph.nodes.flatMap { node in (node.effects ?? []).map { "\(node.id) \($0.kind.rawValue) \($0.what.prefix(5))" } }
    #expect(Set(effects) == ["function:App/find(db:) database read ", "function:App/keep(todo:db:) database write"])
}

// MARK: Objective-C

@Test func readsObjectiveCWithSwift() async throws {
    let graph = try await scan([
        "App/Store.h": """
            #import <Foundation/Foundation.h>
            @interface Base : NSObject
            - (void)reset;
            @end
            @interface Store : Base <NSCopying>
            @property (nonatomic, strong, nullable) NSMutableArray<NSString *> *items;
            + (instancetype)shared;
            - (instancetype)initWithName:(NSString *)name count:(NSInteger)count;
            - (void)loadItemsForUser:(NSString *)user;
            @end
            """,
        "App/Store.m": """
            #import "Store.h"
            #define TWICE(x) [x \\
                missing]
            static NSInteger limit(NSInteger count) { return count; }
            @implementation Base
            - (void)reset {}
            @end
            @implementation Store
            + (instancetype)shared { return nil; }
            - (instancetype)initWithName:(NSString *)name count:(NSInteger)count { return [super init]; }
            /// Loads the items. Slowly.
            - (void)loadItemsForUser:(NSString *)user {
                // [self missing]; "}"
                NSString *brace = @"}";
                [self reset];
                limit(self.items[0] ? [self.items count] : 2);
                [[NSUserDefaults standardUserDefaults] setObject:user forKey:@"user"];
                [[SwiftHelper new] showWithName:brace animated:YES];
            }
            @end
            @implementation Store (Extra)
            - (void)clear { [self loadItemsForUser:nil]; }
            @end
            """,
        "App/List.h": "@interface ListController : UITableViewController\n@property (nonatomic, strong) Store *store;\n@end\n@interface DetailController : UIViewController\n@end",
        "App/List.m": """
            #import "List.h"
            @implementation ListController
            - (void)viewDidLoad {
                [super viewDidLoad];
                self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Add" style:UIBarButtonItemStylePlain target:self action:@selector(add:)];
                [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh) name:UIApplicationDidEnterBackgroundNotification object:nil];
            }
            - (void)refresh { [self.store clear]; }
            - (void)add:(id)sender {
                DetailController *detail = [[DetailController alloc] init];
                [self.navigationController pushViewController:detail animated:YES];
            }
            @end
            @implementation DetailController
            @end
            """,
        "App/Helper.swift": """
            import Foundation
            @objc class SwiftHelper: NSObject {
                @objc func show(name: String, animated: Bool) {
                    let store = Store(name: name, count: 1)
                    store.loadItems(forUser: name)
                    _ = Store.shared()
                }
            }
            """,
    ])
    let store = "type:App/Store", load = "function:App/Store.loadItemsForUser(_:)"
    #expect(try graph.node(store).inheritedTypes == ["Base", "NSCopying"])
    #expect(try graph.node(load).doc == "Loads the items.")
    #expect(try graph.node(load).effects?.map(\.kind) == [.settings])
    #expect(Set(graph.pairs(.calls).filter { $0.hasPrefix(load) }) == Set([
        "\(load) > function:App/Base.reset()", "\(load) > function:App/limit(_:)", "\(load) > type:App/SwiftHelper", "\(load) > function:App/SwiftHelper.show(name:animated:)",
    ]))
    #expect(graph.pairs(.calls).filter { $0.hasPrefix("function:App/SwiftHelper") }.map { $0.components(separatedBy: " > ")[1] }.sorted() == ["function:App/Store.loadItemsForUser(_:)", "function:App/Store.shared()", "type:App/Store"])
    #expect(graph.pairs(.calls).contains("function:App/ListController.refresh() > function:App/Store.clear()"))
    #expect(graph.pairs(.navigates) == ["screen:App/ListController > screen:App/DetailController"] || graph.pairs(.navigates) == ["type:App/ListController > type:App/DetailController"])
    #expect(try graph.node("type:App/ListController").kind == .screen)
    #expect(graph.nodes.flatMap { $0.taps ?? [] }.map(\.title) == ["Add"])
    #expect(graph.starts == ["app background", "screen viewDidLoad"])
}

@Test(arguments: [
    ("initWithURL:count:", ["NSURL", nil], "init(url:count:)"), ("loadItemsForUser:", ["NSString"], "loadItems(forUser:)"), ("addArticle:", ["WMFArticle"], "add(_:)"),
    ("dataForColumn:", [nil], "data(forColumn:)"), ("setURLString:", [nil], "setURLString(_:)"), ("reset", [], "reset()"),
] as [(String, [String?], String)]) func namesObjectiveCAsSwiftDoes(selector: String, types: [String?], name: String) {
    let names = ObjCReader.swiftNames(selector.split(separator: ":").map(String.init), types).map { "\($0.base)(\($0.labels.map { $0 + ":" }.joined()))" }
    #expect(names.contains(name), "\(names)")
}
