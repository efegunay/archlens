@testable import ArchLensCore
import Foundation
import PythonAnalyzer
import SwiftAnalyzer
import Testing
@testable import archlens

private let code = [
    "App/Cart.swift": """
        import SwiftUI
        struct CartView: View {
            let store = Store()
            var body: some View { Button("Buy") { buy() } }
            func buy() { prepare() }
            func prepare() { store.save(1) }
        }
        """,
    "App/Store.swift": """
        final class Store {
            var items = 0
            func save(_ count: Int) {
                UserDefaults.standard.set(count, forKey: "cart")
            }
            func lonely() { print(1) }
        }
        """,
    "App/Net.swift": """
        struct Sender {
            let store = Store()
            let apiKey = "topsecretvalue"
            func send() { store.save(2); store.save(3) }
            func again() { store.save(4) }
            func more() { store.save(5) }
        }
        """,
    "App/Secrets.swift": "struct Hidden { let value = \"hiddenvalue\" }",
    "AppTests/CartTests.swift": "struct CartTests { func buys() {} }",
    "notes.txt": "private notes",
]

/// A project on disk, gone after the test.
private func project(_ files: [String: String] = code, _ work: (URL) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-reading-\(UUID().uuidString)/project", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    for (path, source) in files {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: url)
    }
    try await work(root)
}
private func scan(_ root: URL) async throws -> Graph { try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: []) }

/// A link from the cart to the store, changed by each test.
private func answer(uses: String = "Store.save", path: String = "App/Cart.swift", line: Int = 6, symbol: String = "CartView.prepare", steps: String? = nil, files: String = "\"App/Cart.swift\"") -> String {
    """
    Here it is:
    ```json
    {"summary": "A shop.", "parts": [
      {"id": "cart", "title": "The cart", "text": "What you buy.", "files": [\(files)]},
      {"id": "store", "title": "Memory", "text": "Keeps it.", "files": ["App/Store.swift"]},
      {"id": "net", "title": "Network", "text": "Sends it.", "files": ["App/"]}],
     "links": [{"from": "cart", "to": "store", "says": "saves the cart in", "evidence": {"path": "\(path)", "line": \(line), "symbol": "\(symbol)"}, "uses": "\(uses)"}],
     "flows": [{"trigger": "You tap Buy", "steps": \(steps ?? #"[{"text": "a", "evidence": {"path": "App/Cart.swift", "line": 4, "symbol": "CartView"}}, {"text": "b", "evidence": {"path": "App/Store.swift", "line": 3, "symbol": "Store.save"}}]"#)}]}
    ```
    """
}
private func compare(_ root: URL, _ answer: String) async throws -> Comparison { Comparison(try Reading(answer: answer), graph: try await scan(root), source: projectSource(root)) }

// MARK: Comparison

@Test func ticksWhatArchLensFoundToo() async throws {
    try await project { root in
        let result = try await compare(root, answer()), link = result.links[0]
        #expect(link.verdict == .match && result.matched == 1)
        #expect(link.place == .init(path: "App/Cart.swift", line: 6))
        #expect(result.parts.map(\.verdict) == [.match, .match, .match])
        // With and without parameters.
        let value1 = try await compare(root, answer(uses: "Store.save(_:)")).links[0].verdict
        #expect(value1 == .match)
        // A file named by itself is not in the folder around it.
        #expect(result.partOf["App/Cart.swift"] == "cart" && result.partOf["App/Net.swift"] == "net")
    }
}

@Test func marksWhatOnlyClaudeSays() async throws {
    try await project { root in
        // Both are in the code, but nothing calls it.
        let alone = try await compare(root, answer(uses: "Store.lonely")).links[0]
        #expect(alone.verdict == .only && alone.why?.contains("no link") == true && alone.place == .init(path: "App/Cart.swift", line: 6))
        // A property is in the code too.
        let value2 = try await compare(root, answer(uses: "Store.items")).links[0].verdict
        #expect(value2 == .only)
        // The call is real, but it is in the code of another part.
        let other = try await compare(root, answer(path: "App/Net.swift", line: 4, symbol: "Sender.send")).links[0]
        #expect(other.verdict == .only && other.why?.contains("another part") == true)
    }
}

@Test func marksWhatIsNotInTheCode() async throws {
    try await project { root in
        let value3 = try await compare(root, answer(uses: "Store.teleport")).links[0].verdict
        #expect(value3 == .missing)
        let value4 = try await compare(root, answer(symbol: "CartView.teleport")).links[0].verdict
        #expect(value4 == .missing)
        let value5 = try await compare(root, answer(path: "App/Nothing.swift")).links[0].verdict
        #expect(value5 == .missing)
        let part = try await compare(root, answer(files: "\"App/Cart.swift\", \"Gone/\"")).parts[0]
        #expect(part.verdict == .missing && part.why?.contains("Gone/") == true)
    }
}

@Test func putsClaudesLineRight() async throws {
    try await project { root in
        let value6 = try await compare(root, answer(line: 999)).links[0].place?.line
        #expect(value6 == 6)
        let value7 = try await compare(root, answer(uses: "Store.lonely", line: 999)).links[0].place?.line
        #expect(value7 != 999)
    }
}

@Test func listsWhatClaudeLeftOut() async throws {
    try await project { root in
        let left = try await compare(root, answer()).leftOut
        // Made from names only, so it is too weak to hold against Claude.
        #expect(left.allSatisfy { $0.from != "cart" || $0.to != "store" })
        var graph = try await scan(root)
        for index in graph.edges.indices { (graph.edges[index].source, graph.edges[index].confidence) = (.index, 1) }
        let sure = Comparison(try Reading(answer: answer()), graph: graph, source: projectSource(root)).leftOut
        #expect(sure.contains { $0.from == "net" && $0.to == "store" && $0.count > 2 && $0.place?.path == "App/Net.swift" })
        #expect(!sure.contains { $0.from == "cart" && $0.to == "store" })
    }
}

@Test func checksEachStep() async throws {
    try await project { root in
        // The small call in between, `prepare`, does not have to be told.
        let value8 = try await compare(root, answer()).flows
        #expect(value8 == [[.init(verdict: .match, place: .init(path: "App/Cart.swift", line: 4)), .init(verdict: .match, place: .init(path: "App/Store.swift", line: 3))]])
        func step(_ path: String, _ line: Int, _ symbol: String) -> String { #"{"text": "x", "evidence": {"path": "\#(path)", "line": \#(line), "symbol": "\#(symbol)"}}"# }
        let tap = step("App/Cart.swift", 4, "CartView"), save = step("App/Store.swift", 3, "Store.save")
        func verdicts(_ steps: String...) async throws -> [Comparison.Verdict] { try await compare(root, answer(steps: "[\(steps.joined(separator: ","))]")).flows[0].map(\.verdict) }
        let value9 = try await verdicts(tap, step("App/Net.swift", 4, "Sender.send"), save)
        #expect(value9 == [.match, .only, .match])
        let value10 = try await verdicts(tap, save, step("App/Store.swift", 4, "Store.save"))
        #expect(value10 == [.match, .match, .match])
        let value11 = try await verdicts(tap, save, step("App/Store.swift", 5, "Store.save"))
        #expect(value11 == [.match, .match, .only])
        let value12 = try await verdicts(step("App/Store.swift", 6, "Store.lonely"), step("App/Store.swift", 6, "Store.gone"))
        #expect(value12 == [.only, .missing])
        // `buy` has no button of its own, but the button on the screen runs it; nothing runs `prepare` that way.
        let button = try await verdicts(step("App/Cart.swift", 5, "CartView.buy"), save), inner = try await verdicts(step("App/Cart.swift", 6, "CartView.prepare"), save)
        #expect(button == [.match, .match] && inner == [.only, .match])
    }
}

@Test func checksPythonTheSameWay() async throws {
    let files = ["shop/cart.py": "from shop.store import save\n\ndef buy():\n    save(1)\n\nif __name__ == \"__main__\":\n    buy()\n",
                 "shop/store.py": "def save(count):\n    open(\"cart\", \"w\").write(str(count))\n\ndef lonely():\n    pass\n"]
    try await project(files) { root in
        let graph = try await PythonAnalyzer().analyze(root: root, excluding: [])
        func link(_ uses: String) throws -> Comparison.Check {
            let text = #"{"summary": "s", "parts": [{"id": "a", "title": "A", "text": "a", "files": ["shop/cart.py"]}, {"id": "b", "title": "B", "text": "b", "files": ["shop/store.py"]}], "links": [{"from": "a", "to": "b", "says": "x", "evidence": {"path": "shop/cart.py", "line": 4, "symbol": "buy"}, "uses": "\#(uses)"}], "flows": [{"trigger": "t", "steps": [{"text": "a", "evidence": {"path": "shop/cart.py", "line": 3, "symbol": "buy"}}, {"text": "b", "evidence": {"path": "shop/store.py", "line": 1, "symbol": "save"}}]}]}"#
            return Comparison(try Reading(answer: text), graph: graph, source: projectSource(root)).links[0]
        }
        #expect(try link("save").verdict == .match)
        #expect(try link("lonely").verdict == .only)
        #expect(try link("gone").verdict == .missing)
    }
}

// MARK: Claude's answer

@Test func refusesAnswersThatDoNotFit() throws {
    #expect(try Reading(answer: answer()).parts.count == 3)
    func problem(_ text: String) -> String { do { _ = try Reading(answer: text); return "none" } catch { return error.localizedDescription } }
    #expect(problem("I cannot do this.").contains("no JSON"))
    #expect(problem(answer().replacing(#""summary": "A shop.","#, with: "")).contains("summary"))
    #expect(problem(answer().replacing(#""to": "store""#, with: #""to": "nowhere""#)).contains("nowhere"))
    #expect(problem(answer().replacing(#""to": "store""#, with: #""to": "cart""#)).contains("itself"))
    #expect(problem(answer().replacing(#""id": "net""#, with: #""id": "cart""#)).contains("same id"))
    #expect(problem(answer(steps: "[]")).contains("0 steps"))
    #expect(problem(answer().replacing(#""line": 6"#, with: #""line": "six""#)).contains("wrong type"))
    #expect(problem(String(answer().prefix(400))).contains("JSON"))
}

// MARK: What is sent

@Test func sendsTheMapWithoutCode() async throws {
    try await project { root in
        let offer = ReadingOffer(try await scan(root), root: root, old: nil)
        #expect(offer.plan.files.keys.sorted() == ["App/Cart.swift", "App/Net.swift", "App/Store.swift"])
        #expect(offer.plan.leftOut == ["App/Secrets.swift"])
        #expect(offer.text.contains("App/Cart.swift (7 lines,") && offer.text.contains("prepare:6 > Store.save@6"))
        for hidden in ["topsecretvalue", "hiddenvalue", "Hidden", "CartTests", "private notes", "forKey"] { #expect(!offer.text.contains(hidden)) }
    }
}

@Test func givesOnlySourceFilesOfTheProject() async throws {
    try await project { root in
        let outside = root.deletingLastPathComponent().appending(path: "Outside.swift")
        try Data("struct Outside { let x = \"outsidevalue\" }".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "App/Link.swift"), withDestinationURL: outside)
        // Also when the link is in the map.
        var graph = try await scan(root)
        if !graph.nodes.contains(where: { $0.path == "App/Link.swift" }) { graph.nodes.append(Node(id: "file:App/Link.swift", kind: .file, name: "Link.swift", path: "App/Link.swift", parent: "module:App")) }
        var talk = ReadingOffer(graph, root: root, old: nil).talk
        let asked = ["../Outside.swift", outside.path, "App/../../Outside.swift", "App/Link.swift", "App/Secrets.swift", "notes.txt", "AppTests/CartTests.swift", "/etc/passwd", "App/Net.swift"]
        let json = String(decoding: try JSONEncoder().encode(["need_files": asked]), as: UTF8.self)
        guard case .ask = try talk.take(json) else { Issue.record("asks again"); return }
        #expect(talk.sent == ["App/Net.swift"])
        #expect(talk.refused.count == asked.count - 1)
        for hidden in ["outsidevalue", "hiddenvalue", "private notes", "topsecretvalue", "func buys"] { #expect(!talk.text.contains(hidden)) }
        #expect(talk.text.contains("4     func send() { store.save(2); store.save(3) }"))
    }
}

@Test func staysInsideTheBudget() async throws {
    var files: [String: String] = [:]
    for index in 0..<40 { files["App/File\(index).swift"] = "struct Type\(index) {}\n" + String(repeating: "// words to fill it\n", count: 500) }
    try await project(files) { root in
        let offer = ReadingOffer(try await scan(root), root: root, old: nil)
        #expect(offer.plan.budget < offer.plan.characters / 8)
        var talk = offer.talk
        func ask(_ range: Range<Int>) throws { _ = try talk.take(String(decoding: try JSONEncoder().encode(["need_files": range.map { "App/File\($0).swift" }]), as: UTF8.self)) }
        try ask(0..<20)
        #expect(talk.characters <= offer.plan.budget && !talk.sent.isEmpty && talk.sent.count <= ReadingPlan.filesPerRound)
        try ask(20..<40)
        #expect(talk.characters <= offer.plan.budget)
        // It cannot go on for ever.
        #expect(throws: Reading.Invalid.self) { try ask(0..<1) }
    }
}

@Test func asksOnceMoreForAUsableResult() async throws {
    try await project { root in
        var talk = ReadingOffer(try await scan(root), root: root, old: nil).talk
        guard case .ask = try talk.take("Sorry") else { Issue.record("asks again"); return }
        #expect(talk.text.contains("no JSON object"))
        #expect(throws: Reading.Invalid.self) { try talk.take("Sorry") }
        guard case .done = try talk.take(answer()) else { Issue.record("is done"); return }
    }
}

@Test func keepsLinesWhenItHidesKeys() {
    let text = "a\n-----BEGIN KEY-----\nabc\n-----END KEY-----\nb"
    #expect(Secrets.redactLines(text).split(separator: "\n", omittingEmptySubsequences: false).count == 5)
    #expect(!Secrets.redactLines(text).contains("abc") && Secrets.redactLines(text).hasSuffix("\nb"))
}

// MARK: Keeping it

/// In place of claude: asks for a file first, then answers. Keeps what it was sent.
private func fake(_ directory: URL) throws -> Claude {
    let script = directory.appending(path: "claude"), result = directory.appending(path: "result.json")
    let usage: [String: Int] = ["input_tokens": 10, "cache_read_input_tokens": 5, "output_tokens": 3]
    func report(_ text: String) throws -> Data { try JSONSerialization.data(withJSONObject: ["result": text, "is_error": false, "usage": usage]) }
    try report(answer()).write(to: result)
    try report(#"{"need_files": ["App/Store.swift"]}"#).write(to: directory.appending(path: "ask.json"))
    try Data("""
        #!/bin/sh
        cat > "\(directory.path)/sent"
        echo x >> "\(directory.path)/count"
        if grep -q "You asked for files" "\(directory.path)/sent" || grep -q "explained this project before" "\(directory.path)/sent"; then cat "\(result.path)"; else cat "\(directory.path)/ask.json"; fi
        """.utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    return Claude(command: script.path, timeout: .seconds(20))
}

@Test func readsAgainOnlyWhatChanged() async throws {
    try await project { root in
        let directory = root.deletingLastPathComponent(), cache = ReadingCache(root: root, in: directory), claude = try fake(directory)
        func sent() throws -> String { try String(contentsOf: directory.appending(path: "sent"), encoding: .utf8) }
        #expect(cache.read() == nil)
        try await read(ReadingOffer(try await scan(root), root: root, old: nil), cache: cache, claude: claude) { _ in }
        let first = try #require(cache.read())
        #expect(first.requests == 2 && first.sent == ["App/Store.swift"] && first.tokensIn == 30 && first.tokensOut == 6 && !first.isUpdate)
        #expect(first.characters == code["App/Store.swift"]!.count)
        #expect(!cache.file.path.hasPrefix(root.path + "/"))

        // The same code costs nothing.
        #expect(ReadingOffer(try await scan(root), root: root, old: first).isUpToDate)

        try Data(code["App/Store.swift"]!.replacing("\"cart\"", with: "\"basket\"").utf8).write(to: root.appending(path: "App/Store.swift"))
        let offer = ReadingOffer(try await scan(root), root: root, old: first)
        #expect(offer.changed == ["App/Store.swift"] && !offer.isUpToDate)
        #expect(offer.text.contains("basket") && !offer.text.contains("App/Net.swift (") && !offer.text.contains("func buy"))
        try await read(offer, cache: cache, claude: claude) { _ in }
        #expect(try sent().contains("basket"))
        let second = try #require(cache.read())
        #expect(second.requests == 1 && second.isUpdate && second.sent == ["App/Store.swift"])
        #expect(ReadingOffer(try await scan(root), root: root, old: second).isUpToDate)

        // A file that is gone is a change too.
        try FileManager.default.removeItem(at: root.appending(path: "App/Net.swift"))
        let third = ReadingOffer(try await scan(root), root: root, old: second)
        #expect(third.deleted == ["App/Net.swift"] && !third.isUpToDate && third.text.contains("Deleted: App/Net.swift"))
    }
}

@Test func saysWhatClaudeSaid() async throws {
    try await project { root in
        let script = root.deletingLastPathComponent().appending(path: "claude")
        try Data("#!/bin/sh\necho '{\"result\": \"Not logged in\", \"is_error\": true}'; exit 1".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let cache = ReadingCache(root: root, in: root.deletingLastPathComponent())
        do {
            try await read(ReadingOffer(try await scan(root), root: root, old: nil), cache: cache, claude: Claude(command: script.path, timeout: .seconds(20))) { _ in }
            Issue.record("should fail")
        } catch { #expect(error.localizedDescription.hasSuffix(": Not logged in")) }
        #expect(cache.read() == nil)
    }
}

@Test func readsOnlyFromItsOwnPage() async {
    let server = MapServer(port: 4170, map: { _ in Data() }, summary: { _, _ in "" }, flow: { _, _ in Data() }, open: { _, _, _ in },
                           reading: { Data("\($0) \($1 ?? "-")".utf8) })
    func answer(_ request: String, origin: String? = nil) async -> String {
        let origin = origin.map { "Origin: \($0)\r\n" } ?? ""
        return String(decoding: await server.respond(to: "\(request) HTTP/1.1\r\nHost: 127.0.0.1:4170\r\n\(origin)\r\n"), as: UTF8.self)
    }
    #expect(await answer("GET /reading/preview").hasSuffix("\r\n\r\npreview -"))
    #expect(await answer("POST /reading/start?id=7", origin: "http://127.0.0.1:4170").hasSuffix("\r\n\r\nstart 7"))
    #expect(await answer("POST /reading/start?id=7", origin: "http://evil.example").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("POST /reading/start?id=7").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("GET /reading/start?id=7").hasPrefix("HTTP/1.1 404"))
}
