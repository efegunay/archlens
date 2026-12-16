import ArchLensCore
import Foundation
import Testing
@testable import SwiftAnalyzer

/// A repository in a temporary directory, with the project in a subdirectory of it.
private final class Repository {
    let top = FileManager.default.temporaryDirectory.appending(path: "archlens-git-\(UUID().uuidString)")
    var root: URL { top.appending(path: "project") }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try git("init", "-q")
    }

    deinit { try? FileManager.default.removeItem(at: top) }

    func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-C", top.path, "-c", "user.name=T", "-c", "user.email=t@example.com",
                             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + arguments
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    func write(_ path: String, _ source: String?) throws {
        let url = root.appending(path: path)
        guard let source else { return try FileManager.default.removeItem(at: url) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: url)
    }

    func commit(_ message: String) throws {
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
    }

    func request(since base: String, limit: Int = 60_000) async throws -> SummaryRequest? {
        let graph = try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: ["build"])
        return try await SummaryRequest(impact(since: base), graph: graph, git: Git(root: root), limit: limit)
    }

    func impact(since base: String? = nil, depth: Int = 3) async throws -> Impact {
        let graph = try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: ["build"])
        let git = Git(root: root)
        let base = try base.map(git.commit) ?? git.beforeLastCommit()
        return Impact(of: try SwiftChanges.read(since: base, git: git, root: root, graph: graph, excluding: ["build"]),
                      in: graph, depth: depth)
    }
}

private extension Impact {
    var changed: Set<String> { Set(changeSet.changes.map { "\($0.status.rawValue) \($0.name)" }) }
}

private let app = """
    import SwiftUI
    func price() -> Int { 1 }
    func total() -> Int { price() }
    struct Cart: View { var body: some View { Text("\\(total())") } }
    struct Shop: View { var body: some View { Text("").sheet(isPresented: .constant(true)) { Cart() } } }
    """

@Test func comparesCodeNotLines() async throws {
    let repository = try Repository()
    try repository.write("App/A.swift", """
        struct A {
            var size = 1
            func keep() {}
            func edit() { print(1) }
            func gone() {}
            func label(_ n: Int) {}
            func over(_ n: Int) {}
            func over(_ s: String) {}
        }
        func moved() { print("same") }
        struct Old { func inner() {} }
        """)
    try repository.commit("one")
    try repository.write("App/A.swift", """
        // A comment moves every line.
        struct A {
            var size = 1
            /// Documented now.
            func keep() {

            }
            func edit() { print(2) }
            func over(_ n: Int) {}
            func over(_ s: String) { print(s) }
            func fresh() {}
            func label(_ n: Int, big: Bool) {}
        }
        """)
    try repository.write("App/B.swift", "func moved() { print(\"same\") }\nstruct New { func inner() {} }")
    try repository.write("build/Made.swift", "func made() {}")

    let impact = try await repository.impact(since: "HEAD")
    #expect(impact.changed == ["modified A.edit()", "deleted A.gone()", "modified A.over(_:)", "added A.fresh()", "modified A.label(_:big:)",
                               "added New", "deleted Old"])
    #expect(impact.changeSet.changes.first { $0.name == "A.over(_:)" }?.id == "function:App/A.over(_:)#2")
    #expect(impact.changeSet.commits.isEmpty)
}

@Test func followsCallersToScreensAndTests() async throws {
    let repository = try Repository()
    try repository.write("App/App.swift", app)
    try repository.write("AppTests/T.swift", "import App\nfunc testTotal() { total() }")
    try repository.commit("one")
    try repository.write("App/App.swift", app.replacingOccurrences(of: "{ 1 }", with: "{ 2 }"))
    try repository.commit("two\n\nCo-Authored-By: Claude <noreply@example.com>")

    let impact = try await repository.impact()
    #expect(impact.changeSet.commits.map(\.subject) == ["two"])
    #expect(impact.changeSet.commits.first?.coAuthors == ["Claude"])
    #expect(impact.changed == ["modified price()"])
    #expect(impact.affected.map(\.id) == ["function:App/total()", "function:AppTests/testTotal()", "type:App/Cart", "type:App/Shop"])
    #expect(impact.affected.map(\.distance) == [1, 2, 2, 3])
    #expect(impact.affected.map(\.isTest) == [false, true, false, false])
    #expect(impact.affected.last?.path == ["function:App/price()", "function:App/total()", "type:App/Cart", "type:App/Shop"])
    #expect(impact.screens.map(\.id) == ["type:App/Cart", "type:App/Shop"])
    #expect(impact.summary["tr"]?.contains("Cart, Shop") == true)
    #expect(try await repository.impact(depth: 1).affected.count == 1)
}

@Test func putsTheScreensToCheckFirst() async throws {
    let repository = try Repository()
    let source = """
        import SwiftUI
        func one() { print(%d) }
        func two() { print(%d) }
        func save() { try? FileManager.default.removeItem(atPath: "/a"); print(%d) }
        struct Far: View { var body: some View { Text("").onAppear { one() } } }
        struct Near: View { var body: some View { Text("").onAppear { one(); two() } } }
        struct Files: View { var body: some View {
            Button("Close") { print(0) }
            Button("Save") { save() }
        } }
        struct Own: View { var body: some View { Text("%d") } }
        struct Other: View { var body: some View { Text("same") } }
        """
    try repository.write("App/App.swift", source.replacingOccurrences(of: "%d", with: "1"))
    try repository.commit("one")
    try repository.write("App/App.swift", source.replacingOccurrences(of: "%d", with: "2"))
    let impact = try await repository.impact(since: "HEAD")
    #expect(impact.screens.map(\.id) == ["type:App/Own", "type:App/Near", "type:App/Files", "type:App/Far"])
    #expect(impact.screens.map(\.changes) == [1, 0, 0, 0])
    #expect(impact.screens.map(\.uses) == [0, 2, 1, 1])
    #expect(impact.screens.map(\.effects) == [[], [], [.fileWrite], []])
    #expect(impact.screens.map { $0.tap?.index } == [nil, nil, 1, nil])
}

@Test func firstCommitAndWrongNames() async throws {
    let repository = try Repository()
    try repository.write("App/App.swift", app)
    #expect(throws: (any Error).self) { try Git(root: repository.root).beforeLastCommit() }
    try repository.commit("one")
    #expect(try await repository.impact().changed == ["added price()", "added total()", "added Cart", "added Shop"])
    #expect(throws: (any Error).self) { try Git(root: repository.root).commit("--all") }
    #expect(throws: (any Error).self) { try Git(root: FileManager.default.temporaryDirectory).beforeLastCommit() }
}

@Test func newCodeAffectsNothingByItself() async throws {
    let repository = try Repository()
    try repository.write("App/A.swift", "struct Core { func old() {} }\nfunc use() { Core().old() }")
    try repository.commit("one")
    try repository.write("App/B.swift", "extension Core { func extra() {} }\nstruct Panel { func show() { Core() } }")
    let impact = try await repository.impact(since: "HEAD")
    #expect(impact.changed == ["added Core", "added Panel"])
    #expect(impact.affected.isEmpty)
}

@Test func extensionsReachOnlyModulesThatSeeThem() async throws {
    let repository = try Repository()
    try repository.write("Core/Tint.swift", "public struct Tint {}\npublic func mix() { Tint() }")
    let app = "import Core\nfunc paint() { Tint() }\nextension Tint { var name: String { %@ } }"
    try repository.write("App/App.swift", app.replacingOccurrences(of: "%@", with: "\"a\""))
    try repository.commit("one")
    try repository.write("App/App.swift", app.replacingOccurrences(of: "%@", with: "\"b\""))
    let impact = try await repository.impact(since: "HEAD")
    #expect(impact.affected.map(\.id) == ["function:App/paint()"])
}

@Test func sendsOnlyChangedLinesToTheModel() async throws {
    let repository = try Repository()
    let filler = (1...20).map { "// far \($0)" }.joined(separator: "\n")
    try repository.write("App/A.swift", "func secretFarAway() {}\n\(filler)\nfunc price() -> Int { 1 }")
    try repository.write("App/B.swift", "func total() -> Int { let unsent = 5; return price() }")
    try repository.commit("one")
    #expect(try await repository.request(since: "HEAD") == nil)

    try repository.write("App/A.swift", "func secretFarAway() {}\n\(filler)\nfunc price() -> Int { 2 }")
    try repository.write("App/New.swift", "func fresh() {}")
    let request = try #require(try await repository.request(since: "HEAD"))
    #expect(request.files == ["App/A.swift", "App/New.swift"])
    #expect(request.text.contains("-func price() -> Int { 1 }") && request.text.contains("+func price() -> Int { 2 }"))
    #expect(request.text.contains("+func fresh() {}"))
    #expect(request.text.contains("- total() uses price()"))
    for absent in ["unsent", "// far 1\n", "t@example.com", repository.top.path] { #expect(!request.text.contains(absent)) }

    let small = try #require(try await repository.request(since: "HEAD", limit: 100))
    #expect(small.files == ["App/New.swift"])
    #expect(small.leftOut == ["App/A.swift"])
}

@Test func marksTheChangedStepsOfAFlow() async throws {
    let repository = try Repository()
    func source(_ first: String, price: String, extra: String) -> String {
        """
        import SwiftUI
        struct Cart: View {
            var body: some View {
                Button("Pay") {
                    pay()
                    \(first)
                }
                Button("Look") { look() }
                Button("Help") { help() }
            }
            func pay() { price() }
            func look() { price() }
            func help() {}
            func price() { \(price) }
        \(extra)}
        """
    }
    try repository.write("App/A.swift", source("log()", price: "print(1)", extra: ""))
    try repository.commit("one")
    // The line after pay() is gone, and price() is different.
    try repository.write("App/A.swift", source("", price: "print(2); new()", extra: "    func new() {}\n"))
    let graph = try await SwiftSyntaxAnalyzer().analyze(root: repository.root, excluding: [])
    let changes = try SwiftChanges.read(since: "HEAD", git: Git(root: repository.root), root: repository.root, graph: graph, excluding: [])
    #expect(changes.changes.first { $0.name == "Cart" }?.lines == [7])
    func flow(_ tap: Int) throws -> Flow { try #require(Flow(from: "type:App/Cart", tap: tap, in: graph, changes: changes)) }

    let pay = try flow(0).start
    #expect(pay.mark == .modified && pay.steps.map(\.mark) == [.uses])
    #expect(pay.steps[0].steps.map(\.mark) == [.modified] && pay.steps[0].steps[0].steps.map(\.mark) == [.added])
    let look = try flow(1).start
    #expect(look.mark == nil && look.steps.map(\.mark) == [.uses])
    let help = try flow(2).start
    #expect(help.mark == nil && help.steps.map(\.mark) == [nil])
}

@Test func recentCommitsFollowTheMainLine() throws {
    let repository = try Repository(), git = Git(root: repository.root)
    for (name, title) in [("A", "one"), ("B", "two")] {
        try repository.write("App/\(name).swift", "func \(name.lowercased())() {}")
        try repository.commit(title)
    }
    try repository.git("checkout", "-q", "-b", "side", "HEAD~1")
    try repository.write("App/C.swift", "func c() {}")
    try repository.commit("aside")
    try repository.git("checkout", "-q", "-")
    try repository.git("merge", "-q", "--no-ff", "-m", "merge", "side")
    let history = try git.history(30)
    #expect(history.commits.map(\.subject) == ["merge", "two", "one"])
    #expect(history.commits.map(\.files) == [["App/C.swift"], ["App/B.swift"], ["App/A.swift"]])
    // The second one is what the last commit is compared with.
    #expect(try git.beforeLastCommit().hasPrefix(history.commits[1].id))
    // Nothing comes before the first commit, and that can be compared with too.
    #expect(try git.commits(since: git.commit(history.before)).count == 4)
    #expect(try git.commit(git.history(1).before).hasPrefix(history.commits[1].id))
    // "side" is merged.
    #expect(history.branches.isEmpty)
}

@Test func historyHasTheSideBranches() throws {
    let repository = try Repository(), git = Git(root: repository.root)
    func add(_ name: String, _ title: String) throws {
        try repository.write("App/\(name).swift", "func \(name.lowercased())() {}")
        try repository.commit(title)
    }
    try add("A", "one")
    try add("B", "two")
    try repository.git("checkout", "-q", "-b", "fix/done")
    try add("C", "fix: three")
    try repository.git("checkout", "-q", "-b", "half")
    try add("D", "not merged")
    try repository.git("checkout", "-q", "-b", "open", "HEAD~2")
    try add("E", "open")
    try repository.git("checkout", "-q", "-b", "current", "open~1")
    try add("C", "fix: three (#7)\n\nCo-Authored-By: Claude <noreply@anthropic.com>")

    let history = try git.history(30), branches = history.branches.sorted { $0.name < $1.name }
    #expect(history.commits.map(\.ai) == [true, false, false])
    #expect(branches.map(\.name) == ["fix/done", "half", "open"])
    #expect(branches.map(\.count) == [1, 2, 1])
    #expect(branches.map(\.base) == Array(repeating: history.commits[1].id, count: 3))
    #expect(branches.map(\.mergedAs) == [history.commits[0].id, nil, nil])
    // A branch from before the oldest commit has nowhere to start.
    #expect(try git.history(1).branches.isEmpty)
}
