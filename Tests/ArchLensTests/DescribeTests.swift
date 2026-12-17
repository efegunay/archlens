@testable import ArchLensCore
import Foundation
import PythonAnalyzer
import SwiftAnalyzer
import Testing
@testable import archlens

private let code = [
    "App/Store.swift": """
        /// Keeps the cart for next time.
        struct Store {
            let items: [String]
            func save() { UserDefaults.standard.set(items, forKey: "cart") }
            func log() {
                let token = "abcd efgh"
                send("sk-live-1234567890abcdef", to: "https://me:pw@example.com", "/Users/someone/x")
            }
        }
        struct Price { let cents: Int }
        """,
    "App/Other.swift": "struct Other { func open() { print(1) } }",
    "App/Secrets.swift": "struct HiddenThing { let value = \"topsecretvalue\" }",
    "AppTests/StoreTests.swift": "struct StoreTests { func savesTheCart() {} }",
]

private func plan(_ files: [String: String], _ analyzer: any Analyzer = SwiftSyntaxAnalyzer()) async throws -> DescriptionPlan {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-describe-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    for (path, source) in files {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: url)
    }
    let graph = try await analyzer.analyze(root: root, excluding: [])
    return DescriptionPlan(graph, plain: Plain(graph)) { try? String(contentsOf: root.appending(path: $0), encoding: .utf8) }
}

/// Every number answered, as Claude would.
private func answers(_ request: DescriptionRequest) -> String { request.keys.indices.map { "\($0 + 1) | Name \($0 + 1) | Does thing \($0 + 1)." }.joined(separator: "\n") }
private func written(_ plan: DescriptionPlan, _ cache: [String: Written] = [:]) throws -> [String: Written] {
    try plan.requests(cache).reduce(into: cache) { cache, request in cache.merge(try #require(DescriptionPlan.read(answers(request), for: request))) { $1 } }
}

@Test func sendsOnlyWhatDescribesTheCode() async throws {
    let plan = try await plan(code), text = plan.requests([:]).map(\.text).joined()
    #expect(text.contains("struct Store. Keeps the cart for next time."))
    #expect(text.contains("property Store.items: [String]"))
    #expect(text.contains("func Store.save() [uses settings]\n    func save()"))
    #expect(text.contains("module App: Other, Price, Store\n"))
    // Files with secret names, tests and secrets in code stay here.
    #expect(plan.leftOut == ["App/Secrets.swift"])
    for hidden in ["HiddenThing", "topsecret", "savesTheCart", "abcd efgh", "sk-live", "me:pw", "someone"] { #expect(!text.contains(hidden)) }
    #expect(plan.changedFiles([:]) == ["App/Other.swift", "App/Store.swift"])
}

@Test(arguments: ["Secrets.swift", ".env.local", "App/APIKeys.swift", "certs/dev.pem", "Credentials/A.swift", "Keys.swift", "PasswordList.swift"])
func knowsSecretFiles(path: String) { #expect(Secrets.isSecret(path)) }

@Test(arguments: ["KeySymbols.swift", "RemoteKeychain.swift", "Monkey.swift", "Environment.swift", "ClaudeTokens.swift"])
func knowsOtherFiles(path: String) { #expect(!Secrets.isSecret(path)) }

@Test func hidesSecretsInCode() {
    #expect(Secrets.redact("let apiKey = \"x y\"; let api_key: String = \"z\"") == "let apiKey = \"…\"; let api_key: String = \"…\"")
    #expect(Secrets.redact("-----BEGIN KEY-----\nabc\n-----END KEY-----;") == "…;")
    #expect(Secrets.redact("id 6f1ed002ab5595859014ebf0951522d9 of a@b.co") == "id … of …")
    let plain = "func skipOneNotificationForTheFirstTime() { save(\"cart\") }"
    #expect(Secrets.redact(plain) == plain)
}

@Test func asksAgainOnlyForChangedFiles() async throws {
    let first = try await plan(code), cache = try written(first)
    #expect(first.requests(cache).isEmpty)
    #expect(first.changedFiles(cache).isEmpty)

    var edited = code
    edited["App/Store.swift"]!.replace("forKey: \"cart\"", with: "forKey: \"basket\"")
    let second = try await plan(edited), requests = second.requests(cache)
    #expect(second.changedFiles(cache) == ["App/Store.swift"])
    #expect(requests.count == 1 && !requests[0].text.contains("Other"))
    // The old sentence does not stay on the new code; the others do.
    let better = second.better(cache)
    #expect(better.purposes["function:App/Store.save()"] == nil)
    #expect(better.purposes["type:App/Price"] != nil && better.words["type:App/Store.items"] != nil)
    #expect(second.requests(try written(second, cache)).isEmpty)
}

@Test func splitsLargeProjects() async throws {
    let plan = try await plan(code), all = plan.requests([:]), small = plan.requests([:], items: 2)
    #expect(small.allSatisfy { $0.keys.count <= 2 && $0.text.hasPrefix("## ") })
    #expect(Set(small.flatMap(\.keys)) == Set(all.flatMap(\.keys)))
}

@Test func readsOnlyProperAnswers() {
    let request = DescriptionRequest(text: "", keys: ["a", "b", "c"])
    #expect(DescriptionPlan.read("Sure!\n1 | Save it | Saves it | really.\n2 || \n9 | x | y", for: request)
        == ["a": Written(name: "Save it", text: "Saves it | really."), "b": Written(), "c": Written()])
    #expect(DescriptionPlan.read("I cannot do this.", for: request) == nil)
    #expect(DescriptionPlan.read("1 | \(String(repeating: "x", count: 99)) | ok\n2 || ok", for: request)?["a"] == Written(text: "ok"))
}

@Test func keepsAnswersOutsideTheProject() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "archlens-cache-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let cache = DescriptionCache(root: URL(filePath: "/project"), in: directory)
    #expect(cache.read().isEmpty)
    #expect(cache.file != DescriptionCache(root: URL(filePath: "/other"), in: directory).file)

    // In place of claude: fails for the second question.
    let script = directory.appending(path: "claude")
    try Data("#!/bin/sh\nif grep -q fail; then echo no; exit 1; fi\necho '1 | Open | Opens it.'".utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let claude = Claude(command: script.path, timeout: .seconds(20))
    await #expect(throws: Problem.self) {
        try await describe([DescriptionRequest(text: "good", keys: ["a"]), DescriptionRequest(text: "fail", keys: ["b"])], cache: cache, claude: claude) { _ in }
    }
    #expect(cache.read() == ["a": Written(name: "Open", text: "Opens it.")])
}

private let pages = [
    "App/Main.swift": """
        import SwiftUI
        @main struct MyApp: App { var body: some Scene { WindowGroup { HomeView() } } }
        struct HomeView: View {
            @State var asks = false
            var body: some View {
                Button("Delete all") { Store().remove() }
                    .alert("Sure?", isPresented: $asks) {
                        Button("Cancel") {}
                        Button("Yes") { Store().skip() }.onHover { _ in }
                    }
                Image(systemName: "goforward").onTapGesture { Store().skip() }
                Button("Later") {}
            }
        }
        """,
    "App/Old.swift": """
        import SwiftUI
        /// Was the first page.
        struct OldView: View { var body: some View { Button("Go") { print(1) } } }
        #Preview { OldView() }
        """,
    "App/Late.swift": """
        import SwiftUI
        struct LateView_Previews: PreviewProvider { static var previews: some View { LateView() } }
        public struct OfferedView: View { var body: some View { Text("b") } }
        struct LateView: View { var body: some View { Text("a") } }
        let makers: [String: () -> Any] = ["late": { LateView() }]
        """,
    "App/Store.swift": """
        struct Store {
            let disk = Disk.shared
            func skip() { Disk.make() }
            func remove() { first(); second(); third(); disk.wipe() }
            func first() {}
            func second() {}
            func third() { fourth() }
            func fourth() {}
        }
        """,
    "App/Disk/Disk.swift": "final class Disk { static let shared = make(); static func make() -> Disk { Disk() }\nfunc wipe() {} }",
]

@Test func leavesOutOnlyWhatTheCodeShowsAsUnused() async throws {
    let plan = try await plan(pages), request = try #require(plan.requests([:], .pages).first), lines = request.text.split(separator: "\n").filter { $0.first!.isNumber }
    #expect(lines.count == request.keys.count)
    let old = try #require(lines.first { $0.contains("screen OldView") }), later = try #require(lines.first { $0.contains("“Later”") })
    #expect(old.hasSuffix("[Nothing else in the project names it.]"))
    #expect(later.hasSuffix("[Its action is empty.]"))
    #expect(lines.filter { $0.hasSuffix("]") }.count == 2)   // `LateView` is used after its preview, another project can use `OfferedView`, and “Cancel” closes the alert.

    // Claude calls everything unused and renames everything.
    let answer = lines.indices.map { "\($0 + 1) | New \($0 + 1) | Text. | unused" }.joined(separator: "\n")
    let better = plan.better(try #require(plan.read(answer, for: request)))
    #expect(Set(better.unused.keys) == ["type:App/OldView", "type:App/HomeView|4"])
    #expect(better.names["type:App/HomeView"] != nil && better.purposes["type:App/HomeView"] == "Text.")
    // A text that people see stays; only the one without gets a name.
    #expect(Set(better.taps.keys) == ["type:App/HomeView|3"])
    #expect(plan.changedFiles(try #require(plan.read(answer, for: request))).isEmpty)
}

@Test func asksForPythonCodeThatStartsByItself() async throws {
    let plan = try await plan(["shop/app.py": """
        from flask import Flask
        app = Flask(__name__)

        @app.route("/order", methods=["POST"])
        def order():
            return save()

        def save():
            return 1
        """, "nightly.py": "\"\"\"Cleans old orders.\"\"\"\nif __name__ == \"__main__\":\n    print(1)\n"], PythonAnalyzer())
    let request = try #require(plan.requests([:], .pages).first)
    #expect(request.keys.count == request.text.split(separator: "\n").filter { $0.first!.isNumber }.count)
    #expect(request.text.contains("order(), started by: POST /order") && request.text.contains("nightly.py, started by: ") && !request.text.contains("code save"))
    let better = plan.better(try #require(plan.read(request.keys.indices.map { "\($0 + 1) | New \($0 + 1) | Text. | unused" }.joined(separator: "\n"), for: request)))
    #expect(better.names["function:shop/app.py/order()"] != nil && better.names["file:nightly.py"] != nil && better.unused.isEmpty)
}

@Test func sortsEveryTypeIntoOnePart() async throws {
    let plan = try await plan(pages), request = try #require(plan.requests([:], .parts).first)
    #expect(request.text.contains("## F1 App\n") && request.text.contains("## F2 App/Disk\n"))
    let answer = #"Here: {"summary": "An app.", "parts": [{"name": "Pages", "text": "Seen.", "layer": "see", "folders": ["F1"], "types": [99]}, {"name": "Disk", "text": "Kept.", "layer": "talks", "folders": ["F2", "F1"], "types": [7]}]}"#
    let cache = try #require(plan.read(answer, for: request)), better = plan.better(cache)
    #expect(better.sorted.map(\.name) == ["Pages", "Disk"])
    #expect(better.sorted[1].types.sorted() == ["type:App/Disk/Disk", "type:App/Store"])
    #expect(better.links.contains { $0.from == "claude:0" && $0.to == "claude:1" && $0.count > 0 })
    #expect(plan.requests(cache, .parts).isEmpty)
    #expect(plan.read("{}", for: request) == nil)

    // A new type goes to the part of its folder, and can be sorted again.
    var edited = pages
    edited["App/Disk/Tape.swift"] = "struct Tape { let a = 1 }"
    let later = try await ArchLensTests.plan(edited)
    #expect(later.better(cache).sorted[1].types.sorted() == ["type:App/Disk/Disk", "type:App/Disk/Tape", "type:App/Store"])
    #expect(later.requests(cache, .parts).count == 1)
}

@Test func checksTheStoryOfAFlow() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-told-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    var code = pages
    // ArchLens cannot know what `thing` is; only one function is called `wipe`.
    code["App/Store.swift"]!.replace("disk.wipe()", with: "things[0].wipe()")
    for (path, source) in code {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: url)
    }
    let graph = try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: []), read = { (path: String) in try? String(contentsOf: root.appending(path: path), encoding: .utf8) }
    let flow = try #require(Flow(from: "type:App/HomeView", tap: 0, in: graph)), telling = try #require(Telling(flow, title: "Delete all", place: "Home", in: graph, source: read))
    #expect(telling.text.hasPrefix("Action: “Delete all” on “Home”. Its code: "))
    #expect(telling.key == Telling(flow, title: "Other name", place: "Home", in: graph, source: read)?.key)
    let count = telling.steps.count
    #expect(count == 5)
    let told = try #require(telling.read(#"{"summary": "S", "stages": [{"name": "A", "text": "a", "steps": [1, 1, 99], "only": null}, {"name": "B", "text": "b", "steps": [1]}], "left_out": [{"steps": [2], "why": "small"}], "links": [{"call": "a", "to": 1, "text": "Empties the disk.", "stage": "A"}, {"call": "z", "to": 1, "text": "x", "stage": "A"}, {"call": "a", "to": 7, "text": "x", "stage": "A"}], "maybe": [{"after": 1, "text": "m"}, {"after": 50, "text": "m"}]}"#))
    // Each piece is in one place, also the ones that Claude forgot.
    #expect((told.stages.flatMap(\.steps) + told.left.flatMap(\.steps)).sorted() == telling.steps.sorted())
    #expect(told.stages.count == 1 && told.maybe.count == 1)
    #expect(told.links.map(\.to) == ["function:App/Disk/Disk.wipe()"] && told.links[0].isFound && told.links[0].line == 4)
    #expect(telling.read("no") == nil)
}

@Test func startsOnlyFromItsOwnPage() async {
    let server = MapServer(port: 4170, map: { _ in Data() }, summary: { _, _ in "" }, flow: { _, _ in Data() }, open: { _, _, _ in },
                           tell: { Data($0.utf8) }, descriptions: { Data("\($0) \($1 ?? "-") \($2.joined(separator: ","))".utf8) })
    func answer(_ request: String, origin: String? = nil) async -> String {
        let origin = origin.map { "Origin: \($0)\r\n" } ?? ""
        return String(decoding: await server.respond(to: "\(request) HTTP/1.1\r\nHost: 127.0.0.1:4170\r\n\(origin)\r\n"), as: UTF8.self)
    }
    #expect(await answer("GET /descriptions/preview").hasSuffix("\r\n\r\npreview - "))
    #expect(await answer("POST /descriptions/start?id=7&kind=parts&kind=pages", origin: "http://127.0.0.1:4170").hasSuffix("\r\n\r\nstart 7 parts,pages"))
    #expect(await answer("POST /descriptions/start?id=7", origin: "http://evil.example").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("POST /descriptions/start?id=7").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("POST /tell?id=7", origin: "http://127.0.0.1:4170").hasSuffix("\r\n\r\n7"))
    #expect(await answer("POST /tell?id=7").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("GET /descriptions/start?id=7").hasPrefix("HTTP/1.1 404"))
}
