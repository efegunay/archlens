@testable import ArchLensCore
import Foundation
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

private func plan(_ files: [String: String]) async throws -> DescriptionPlan {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-describe-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    for (path, source) in files {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: url)
    }
    let graph = try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: [])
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

@Test func startsOnlyFromItsOwnPage() async {
    let server = MapServer(port: 4170, map: { _ in Data() }, summary: { _, _ in "" }, flow: { _, _ in Data() }, open: { _, _, _ in },
                           descriptions: { Data("\($0) \($1 ?? "-")".utf8) })
    func answer(_ request: String, origin: String? = nil) async -> String {
        let origin = origin.map { "Origin: \($0)\r\n" } ?? ""
        return String(decoding: await server.respond(to: "\(request) HTTP/1.1\r\nHost: 127.0.0.1:4170\r\n\(origin)\r\n"), as: UTF8.self)
    }
    #expect(await answer("GET /descriptions/preview").hasSuffix("\r\n\r\npreview -"))
    #expect(await answer("POST /descriptions/start?id=7", origin: "http://127.0.0.1:4170").hasSuffix("\r\n\r\nstart 7"))
    #expect(await answer("POST /descriptions/start?id=7", origin: "http://evil.example").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("POST /descriptions/start?id=7").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("GET /descriptions/start?id=7").hasPrefix("HTTP/1.1 404"))
}
