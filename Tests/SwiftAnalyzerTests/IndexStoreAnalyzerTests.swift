import ArchLensCore
import Foundation
import Testing
@testable import SwiftAnalyzer

/// A module compiled with an index by the active toolchain.
private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-index-\(UUID().uuidString)")

    init(_ files: [String: String]) throws {
        try FileManager.default.createDirectory(at: root.appending(path: "App"), withIntermediateDirectories: true)
        for (name, source) in files { try write(name, source) }
        let compiler = Process()
        compiler.executableURL = URL(filePath: "/usr/bin/xcrun")
        compiler.currentDirectoryURL = root
        compiler.arguments = ["swiftc", "-emit-library", "-parse-as-library", "-module-name", "App", "-o", "app.dylib",
                              "-index-store-path", root.path + "/build/Index.noindex/DataStore"]
            + files.keys.sorted().map { root.path + "/App/" + $0 }
        try compiler.run()
        compiler.waitUntilExit()
        try #require(compiler.terminationStatus == 0)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func write(_ name: String, _ source: String, modified: Date = Date()) throws {
        let url = root.appending(path: "App/\(name)")
        try Data(source.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    func scan() async throws -> Graph {
        let stores = IndexReader.discover(root: root, derivedData: root.appending(path: "none"))
        #expect(stores.count == 1)
        return try await IndexStoreAnalyzer(stores: stores).analyze(root: root, excluding: ["build"])
    }
}

private extension Graph {
    /// "from > to" of the edges of one kind, without the module.
    func pairs(_ kind: Edge.Kind, _ source: Edge.Source = .index) -> Set<String> {
        Set(edges.filter { $0.kind == kind && $0.source == source }.map {
            "\($0.from) > \($0.to)".replacingOccurrences(of: "App/", with: "")
        })
    }
}

private let model = """
    protocol Store { func save(_ n: Int) }
    class Base { func close() {} }
    final class Disk: Base {
        override func close() {}
    }
    extension Disk: Store { func save(_ n: Int) {} }
    struct Key { var id = 0 }
    enum Mode: String { case on; init(flag: Bool) { self = .on } }
    func pick(_ n: Int) {}
    func pick(_ s: String) {}
    """

private let use = """
    struct Screen {
        let store: any Store
        let disk: Disk
        func run() {
            store.save(1)
            let copy = disk
            copy.close()
            pick("a")
        }
        func make() -> Key { .init(id: 2) }
        func modes() { _ = Mode(rawValue: "on"); _ = Mode(flag: true); _ = Key() }
        func pass() { [1].forEach(store.save) }
        #if NEVER
        func off() { pick(1) }
        #endif
    }
    """

@Test func indexResolvesWhatNamesCannot() async throws {
    let graph = try await Fixture(["Model.swift": model, "Use.swift": use]).scan()

    #expect(graph.metadata.index?.indexedFiles == 2)
    #expect(graph.pairs(.calls) == [
        "function:Screen.run() > function:Store.save(_:)",      // through a protocol value
        "function:Screen.run() > function:Disk.close()",        // through a local variable
        "function:Screen.run() > function:pick(_:)#2",          // overload by type
        "function:Screen.make() > type:Key",                    // .init
        "function:Screen.modes() > type:Mode",                  // synthesized initializer
        "function:Screen.modes() > function:Mode.init(flag:)",
        "function:Screen.modes() > type:Key",
    ])
    #expect(graph.pairs(.inherits) == ["type:Disk > type:Base"])
    #expect(graph.pairs(.conforms) == ["type:Disk > type:Store"])
    #expect(graph.pairs(.references).isSuperset(of: [
        "function:Disk.close() > function:Base.close()",        // override
        "function:Disk.save(_:) > function:Store.save(_:)",     // protocol requirement
        "extension:Model.swift/Disk > type:Disk",
        "function:Screen.pass() > function:Store.save(_:)",     // function as a value
        "type:Screen > type:Disk",
    ]))
    // Only the branch that was not compiled is still a guess.
    #expect(graph.pairs(.calls, .syntax) == ["function:Screen.off() > function:pick(_:)"])
    #expect(graph.edges.filter { $0.source == .index }.allSatisfy { $0.confidence == 1 })
}

@Test func changedFileFallsBackToNames() async throws {
    let fixture = try Fixture(["Model.swift": model, "Use.swift": use])
    // Lines move and a type is added, after the build.
    try fixture.write("Model.swift", "struct New {}\nfunc fresh() { pick(1) }\n" + model, modified: Date() + 60)
    let graph = try await fixture.scan()

    #expect(graph.metadata.index?.staleFiles == ["App/Model.swift"])
    #expect(graph.pairs(.calls, .syntax).contains("function:fresh() > function:pick(_:)"))
    #expect(graph.pairs(.conforms, .syntax) == ["type:Disk > type:Store"])
    // The unchanged file still reaches the moved declarations, through the compiler.
    #expect(graph.pairs(.calls).isSuperset(of: [
        "function:Screen.run() > function:Store.save(_:)", "function:Screen.run() > function:Disk.close()",
        "function:Screen.run() > function:pick(_:)#2", "function:Screen.modes() > type:Key",
    ]))
}

@Test func buildOfACopyCountsByContents() async throws {
    let copy = try Fixture(["Model.swift": model, "Use.swift": use])
    let project = FileManager.default.temporaryDirectory.appending(path: "archlens-original-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: project) }
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: copy.root.appending(path: "App"), to: project.appending(path: "App"))
    func stale() async throws -> [String]? {
        let stores = IndexReader.discover(root: copy.root, derivedData: copy.root.appending(path: "none"))
        return try await IndexStoreAnalyzer(stores: [], copy: IndexedCopy(root: copy.root, stores: stores)).analyze(root: project, excluding: []).metadata.index?.staleFiles
    }
    func write(_ source: String, modified: Date) throws {
        let file = project.appending(path: "App/Use.swift")
        try Data(source.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
    }

    // A newer date alone changes nothing; another text does, also with an old date (edited while the build ran).
    try write(use, modified: Date() + 60)
    #expect(try await stale() == [])
    try write(use + "\n// edited", modified: Date() - 3600)
    #expect(try await stale() == ["App/Use.swift"])
    // Copied after the build, and not built yet.
    try copy.write("Use.swift", use + "\n// edited", modified: Date() + 60)
    #expect(try await stale() == ["App/Use.swift"])
}

/// The index knows nothing about libraries: what the names say must stay.
@Test func indexKeepsDatabaseCalls() async throws {
    let graph = try await Fixture(["Data.swift": """
        import SQLite3
        struct Table { func clear(_ db: OpaquePointer?) { sqlite3_exec(db, "DELETE FROM a", nil, nil, nil) } }
        """]).scan()
    #expect(graph.nodes.flatMap { $0.effects ?? [] }.map(\.what) == ["write sqlite3_exec"])
}

@Test func storeMustExist() {
    #expect(throws: (any Error).self) { try IndexStoreAnalyzer(stores: [URL(filePath: "/nonexistent-archlens")]) }
}

@Test func theCompilerSaysWhichEnumACaseIsOf() async throws {
    let fixture = try Fixture(["Cases.swift": """
        enum Output { case play(Int), stop }
        enum Other { case play(Int), stop }
        enum Mode { case deep, flat }
        func make() -> Output { .play(1) }
        func other() -> Other { let made: () -> Other = { .play(1) }; return made() }
        func mode() -> Mode { .deep }
        func use(_ mode: Mode) { switch mode { case .deep: start(); case .flat: break } }
        func perform(_ output: Output) { switch output { case .play: start(); case .stop: break } }
        func start() {}
        """])
    let callbacks = try await fixture.scan().callbacks ?? []
    // `Mode` only has options: handing one over is not a message.
    #expect(callbacks.map { "\($0.from) > \($0.to)" } == ["function:App/make() > function:App/start()"])
}
