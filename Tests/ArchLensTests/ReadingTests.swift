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

@Test func aRedrawnScreenEndsTheWay() async throws {
    try await project { root in
        var graph = try await scan(root)
        func id(_ name: String) -> String { graph.nodes.first { $0.name.hasPrefix(name) && $0.kind != .file }!.id }
        // `send` changes what the cart shows; the cart's button runs `buy` only after a tap.
        graph.callbacks = [Edge(from: id("send"), to: id("CartView"), kind: .updates, confidence: 0.6, detail: "Store.items")]
        func step(_ path: String, _ line: Int, _ symbol: String) -> String { #"{"text": "x", "evidence": {"path": "\#(path)", "line": \#(line), "symbol": "\#(symbol)"}}"# }
        func verdicts(_ steps: String...) throws -> [Comparison.Verdict] {
            Comparison(try Reading(answer: answer(steps: "[\(steps.joined(separator: ","))]")), graph: graph, source: projectSource(root)).flows[0].map(\.verdict)
        }
        let send = step("App/Net.swift", 4, "Sender.send")
        #expect(try verdicts(send, step("App/Cart.swift", 2, "CartView")).last == .match)
        #expect(try verdicts(send, step("App/Cart.swift", 5, "CartView.buy")).last == .only)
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

@Test func mapShowsEntriesThenGuessedLinksBeforeOtherFiles() {
    let files = ["A.swift", "B.swift", "Z.swift"].map { Node(id: $0, kind: .file, name: $0, path: $0) }
    let entry = Node(id: "main", kind: .function, name: "main", path: "Z.swift", parent: "Z.swift", isEntry: true)
    let helper = Node(id: "helper", kind: .function, name: "helper", path: "A.swift", parent: "A.swift")
    var graph = Graph(metadata: .init(root: "/", language: "Swift", analyzer: "test"), nodes: files + [entry, helper], edges: [
        Edge(from: "Z.swift", to: "main", kind: .contains, confidence: 1),
        Edge(from: "A.swift", to: "helper", kind: .contains, confidence: 1),
    ])
    graph.callbacks = [Edge(from: "main", to: "B.swift", kind: .calls, source: .syntax, confidence: 0.5)]
    let plan = ReadingPlan(graph) { _ in "code" }
    #expect(plan.map.hasPrefix("Z.swift"))
    #expect(plan.map == plan.map(of: ["Z.swift", "B.swift", "A.swift"]))
}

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
                           reading: { Data("\($0) \($1 ?? "-") \($2) \($3?.joined(separator: ",") ?? "same")".utf8) })
    func answer(_ request: String, origin: String? = nil) async -> String {
        let origin = origin.map { "Origin: \($0)\r\n" } ?? ""
        return String(decoding: await server.respond(to: "\(request) HTTP/1.1\r\nHost: 127.0.0.1:4170\r\n\(origin)\r\n"), as: UTF8.self)
    }
    #expect(await answer("GET /reading/preview").hasSuffix("\r\n\r\npreview - 1 same"))
    #expect(await answer("GET /reading/preview?level=2&skip=App/&skip=a%20b.py").hasSuffix("\r\n\r\npreview - 2 App/,a b.py"))
    #expect(await answer("GET /reading/preview?level=2&skip=").hasSuffix("\r\n\r\npreview - 2 "))
    #expect(await answer("POST /reading/stop", origin: "http://evil.example").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("POST /reading/start?id=7", origin: "http://127.0.0.1:4170").hasSuffix("\r\n\r\nstart 7 1 same"))
    #expect(await answer("POST /reading/start?id=7", origin: "http://evil.example").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("POST /reading/start?id=7").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("GET /reading/start?id=7").hasPrefix("HTTP/1.1 404"))
}

// MARK: Level 2

private func notes(_ files: [String: String], known: [String: FileNote] = [:]) -> Notes {
    Notes(files: files.mapValues(\.count), hashes: files.mapValues(ReadingPlan.hash), known: known, source: { files[$0] })
}
private func noted(_ paths: some Collection<String>, does: String = "Does its work.") -> String {
    #"{"files": ["# + paths.sorted().map { #"{"path": "\#($0)", "does": "\#(does)", "declares": ["Type"], "uses": [{"what": "Store.save", "line": 6, "symbol": "CartView.prepare"}], "starts": [], "effects": []}"# }.joined(separator: ",") + "]}"
}

@Test func packsFoldersIntoBatches() {
    let big = Notes.batchLimit / 5 * 2
    #expect(Notes.batches([("B/1", big), ("A/1", big), ("A/2", big), ("B/2", big)]) == [["A/1", "A/2"], ["B/1", "B/2"]])
    // A folder that does not fit anywhere is split; one long file goes alone.
    #expect(Notes.batches([("A/1", big), ("A/2", big), ("A/3", big), ("A/4", Notes.batchLimit * 2), ("main", 1)]) == [["main"], ["A/1", "A/2"], ["A/3"], ["A/4"]])
    // Many small files would need too long an answer.
    let many = Notes.batches((0..<100).map { ("A/\($0)", 1) })
    #expect(many.map(\.count) == [40, 40, 20] && Set(many.joined()).count == 100)
    #expect(Notes.batches([]).isEmpty)
}

@Test func sendsNothingThatArchLensFound() async throws {
    try await project { root in
        var graph = try await scan(root)
        // Everything ArchLens can say about the code, marked.
        for index in graph.nodes.indices where ![.file, .module].contains(graph.nodes[index].kind) { (graph.nodes[index].name, graph.nodes[index].doc) = ("GRAPHNAME\(index)", "GRAPHDOC") }
        for index in graph.edges.indices { graph.edges[index].detail = "GRAPHEDGE" }
        let directory = root.deletingLastPathComponent(), offer = AloneOffer(graph, root: root, cache: ReadingCache(root: root, level: .alone, in: directory))
        #expect(graph.nodes.contains { $0.name.hasPrefix("GRAPHNAME") })
        var notes = offer.notes
        let request = notes.request(notes.batches[0])
        #expect(try notes.take(noted(request.hashes.keys), for: request).isEmpty)
        let bare = Notes(files: offer.plan.files, hashes: offer.plan.hashes, known: [:], source: projectSource(root))
        // The same without any graph at all.
        #expect(request.text == bare.request(bare.batches[0]).text)
        for text in [offer.text, request.text, notes.story(), Notes.instructions, Notes.storyInstructions] {
            for word in ["GRAPH", "ArchLens", "topsecretvalue", "hiddenvalue", "Secrets.swift", "CartTests", "private notes"] { #expect(!text.contains(word), "\(word) in \(text.prefix(40))") }
        }
        #expect(request.text.contains("6     func prepare() { store.save(1) }"))
        #expect(notes.story().contains("CartView.prepare@6 > Store.save"))
    }
}

@Test func checksClaudesNotes() throws {
    var book = notes(["A/a.swift": "a", "A/b.swift": "b", "A/empty.swift": "", "A/long.swift": String(repeating: "x", count: Notes.fileLimit + 1)])
    #expect(book.batches == [["A/a.swift", "A/b.swift"]] && book.tooLarge == ["A/long.swift"])
    let request = book.request(book.batches[0])
    #expect(throws: Reading.Invalid.self) { try book.take("Sorry", for: request) }
    #expect(throws: Reading.Invalid.self) { try book.take(String(noted(["A/a.swift"]).dropLast(20)), for: request) }
    // A bad entry, a file that was not sent and a path from nowhere do not count; the good one stays.
    let mixed = noted(["A/a.swift", "A/empty.swift", "/etc/passwd"]).replacing("]}]}", with: #"]}, {"path": "A/b.swift", "does": 7}]}"#)
    #expect(try book.take(mixed, for: request) == ["A/b.swift"])
    #expect(book.known.keys.sorted() == ["A/a.swift"])
    #expect(try book.take(noted(["A/b.swift"], does: " "), for: request) == ["A/b.swift"])
    // The next request knows what was read before.
    #expect(book.request(["A/b.swift"], problem: "Too short.").text.contains("A/a.swift: Type -- Does its work."))
    #expect(book.request(["A/b.swift"], problem: "Too short.").text.contains("Too short."))
}

@Test func notesOfALargeProjectFit() throws {
    let files = Dictionary(uniqueKeysWithValues: (0..<3000).map { ("Some/Folder/With/A/Name\($0).swift", "x") })
    var book = notes(files)
    for batch in book.batches { _ = try book.take(noted(batch, does: String(repeating: "word ", count: 60)), for: book.request(batch)) }
    #expect(book.unread.isEmpty && book.story().count < Notes.notesLimit + 200)
    #expect(book.request([files.keys.first!]).text.count < Notes.indexLimit + 1000)
}

/// In place of claude: notes for the files it gets, then the result. `fail` breaks the request with that number.
private func fakeAlone(_ directory: URL, fail: Int? = nil, with: String = "") throws -> Claude {
    let script = directory.appending(path: "claude-alone"), report = { (text: String) in try JSONSerialization.data(withJSONObject: ["result": text, "total_cost_usd": 0.5, "usage": ["input_tokens": 10, "output_tokens": 3]]) }
    try report(answer()).write(to: directory.appending(path: "result.json"))
    try report(noted(["App/Cart.swift"])).write(to: directory.appending(path: "one.json"))
    try report(noted(["App/Cart.swift", "App/Net.swift", "App/Store.swift"])).write(to: directory.appending(path: "all.json"))
    try Data("""
        #!/bin/sh
        cd "\(directory.path)"
        echo x >> count; n=$(wc -l < count | tr -d ' ')
        cat > "sent-$n"
        \(fail.map { "if [ $n = \($0) ]; then \(with); fi" } ?? "")
        if grep -q "^Your notes about all" "sent-$n"; then cat result.json
        else cat all.json; fi
        """.utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    return Claude(command: script.path, timeout: .seconds(20))
}
private func sent(_ directory: URL) -> [String] { (1...9).compactMap { try? String(contentsOf: directory.appending(path: "sent-\($0)"), encoding: .utf8) } }
/// So long that each file is a batch of its own.
private let longCode = code.mapValues { $0 + "\n" + String(repeating: "// words to fill it up\n", count: 4500) }

@Test func readsTheCodeAloneAndThenOnlyChanges() async throws {
    try await project { root in
        let directory = root.deletingLastPathComponent(), cache = ReadingCache(root: root, level: .alone, in: directory), claude = try fakeAlone(directory)
        try await readAlone(AloneOffer(try await scan(root), root: root, cache: cache), cache: cache, claude: claude) { _ in }
        let first = try #require(cache.read())
        #expect(first.level == .alone && first.requests == 2 && first.sent.count == 3 && first.cost == 1 && first.tokensIn == 20 && !first.isUpdate)
        #expect(Comparison(first.reading, graph: try await scan(root), source: projectSource(root)).matched == 1)
        // Level 1 keeps its own result.
        #expect(ReadingCache(root: root, in: directory).read() == nil && cache.file.lastPathComponent == "reading-2.json")
        #expect(AloneOffer(try await scan(root), root: root, cache: cache).isUpToDate)

        try Data(code["App/Store.swift"]!.replacing("\"cart\"", with: "\"basket\"").utf8).write(to: root.appending(path: "App/Store.swift"))
        let offer = AloneOffer(try await scan(root), root: root, cache: cache)
        #expect(!offer.isUpToDate && offer.notes.batches == [["App/Store.swift"]] && offer.estimate.requests == 2)
        try await readAlone(offer, cache: cache, claude: claude) { _ in }
        let second = try #require(cache.read()), all = sent(directory)
        #expect(second.isUpdate && second.sent == ["App/Store.swift"] && all.count == 4)
        #expect(all[2].contains("basket") && !all[2].contains("func buy") && all[2].contains("App/Cart.swift: Type"))
        #expect(all[3].contains("App/Net.swift: Does its work."))

        // Left out: not sent, not named, and remembered.
        let without = AloneOffer(try await scan(root), root: root, cache: cache, skipping: ["App/Net.swift"])
        #expect(without.notes.unread.isEmpty && !without.isUpToDate && without.plan.skipped == ["App/Net.swift"] && !without.text.contains("Net.swift"))
        try await readAlone(without, cache: cache, claude: claude) { _ in }
        let again = AloneOffer(try await scan(root), root: root, cache: cache)
        #expect(again.isUpToDate && again.skipping == ["App/Net.swift"])
        #expect(AloneOffer(try await scan(root), root: root, cache: cache, skipping: ["App/"]).plan.files.isEmpty)
    }
}

@Test func keepsNotesWhenTheLimitIsReached() async throws {
    try await project(longCode) { root in
        let directory = root.deletingLastPathComponent(), cache = ReadingCache(root: root, level: .alone, in: directory)
        let offer = AloneOffer(try await scan(root), root: root, cache: cache)
        #expect(offer.notes.batches.count == 3)
        do {
            try await readAlone(offer, cache: cache, claude: try fakeAlone(directory, fail: 2, with: #"echo '{"result": "You'"'"'ve hit your limit · resets 3pm", "is_error": true}'; exit 1"#)) { _ in }
            Issue.record("should fail")
        } catch { #expect(error.localizedDescription.contains("plan’s limit") && error.localizedDescription.contains("resets 3pm") && error.localizedDescription.contains("1 of 3 files")) }
        #expect(cache.read() == nil && cache.notes().keys.sorted() == ["App/Cart.swift"])
        // It goes on from there.
        let rest = AloneOffer(try await scan(root), root: root, cache: cache)
        #expect(rest.notes.batches == [["App/Net.swift"], ["App/Store.swift"]])
        try await readAlone(rest, cache: cache, claude: try fakeAlone(directory)) { _ in }
        #expect(cache.read()?.requests == 3)
    }
}

@Test func stopsAndKeepsNotes() async throws {
    try await project(longCode) { root in
        let directory = root.deletingLastPathComponent(), cache = ReadingCache(root: root, level: .alone, in: directory), offer = AloneOffer(try await scan(root), root: root, cache: cache)
        let claude = try fakeAlone(directory, fail: 2, with: "exec sleep 15"), start = ContinuousClock.now
        let task = Task { try await readAlone(offer, cache: cache, claude: claude) { _ in } }
        while sent(directory).count < 2, ContinuousClock.now - start < .seconds(10) { try await Task.sleep(for: .milliseconds(20)) }
        task.cancel()
        do { try await task.value; Issue.record("should stop") } catch { #expect(error.localizedDescription.hasPrefix("Stopped. The notes about 1 of 3 files")) }
        // The running command is stopped too, not waited for.
        #expect(ContinuousClock.now - start < .seconds(12))
        #expect(cache.notes().count == 1 && cache.read() == nil)
    }
}

@Test func asksOnceMoreForUsableNotes() async throws {
    try await project { root in
        let directory = root.deletingLastPathComponent(), cache = ReadingCache(root: root, level: .alone, in: directory), offer = AloneOffer(try await scan(root), root: root, cache: cache)
        // Only one of three the first time: the others are asked for again, not that one.
        try await readAlone(offer, cache: cache, claude: try fakeAlone(directory, fail: 1, with: "cat one.json; exit")) { _ in }
        let all = sent(directory)
        #expect(all.count == 3 && cache.read()?.requests == 3)
        #expect(!all[1].contains("func buy") && all[1].contains("func send"))
    }
}

@Test func knowsWhenThePlanIsUsedUp() {
    for text in ["Claude AI usage limit reached|1766000000", "You've hit your limit · resets 3pm", "You've hit your session limit", "5-hour limit reached"] { #expect(Claude.isLimit(text)) }
    for text in ["Not logged in", "Claude did not finish within 5 seconds."] { #expect(!Claude.isLimit(text)) }
}

// MARK: Level 3

@Test func splitsAProjectIntoEqualPieces() {
    let big = Notes.batchLimit, files = Dictionary(uniqueKeysWithValues: (0..<40).map { ("Folder\($0 / 10)/\($0).swift", big / 5) })
    let book = Notes(files: files, hashes: [:], known: [:], source: { _ in nil })
    let first = (0..<10).map { "Folder0/\($0).swift" }, pieces = book.pieces([("App: Screens", first), ("Again", first)])
    // Every file in exactly one piece, and the parts stay together.
    #expect(pieces.flatMap(\.files).sorted() == files.keys.sorted())
    #expect(pieces.count == 4 && pieces.contains { $0.name == "App: Screens" && $0.files == first.sorted() } && Set(pieces.map(\.name)).count == 4)
    // A part that is too large is split, and there are never more than 12.
    let one = book.pieces([("All", Array(files.keys))])
    #expect(one.count == 4 && one.map(\.name).sorted() == ["All", "All 2", "All 3", "All 4"] && one.allSatisfy { $0.files.count == 10 })
    let huge = Notes(files: Dictionary(uniqueKeysWithValues: (0..<500).map { ("F\($0)/a.py", big) }), hashes: [:], known: [:], source: { _ in nil })
    #expect(huge.pieces([]).count == 12 && huge.pieces([]).flatMap(\.files).count == 500)
    #expect(book.estimate(pieces, helpers: 4).seconds < book.estimate().seconds && book.estimate(pieces, helpers: 4).requests == book.estimate().requests)
    #expect(Notes(files: [:], hashes: [:], known: [:], source: { _ in nil }).pieces([]).isEmpty)
}

/// In place of claude for a team: writes down when each one starts and ends. `when` runs for the request that has the file.
private func fakeTeam(_ directory: URL, file: String = "none", when: String = "") throws -> Claude {
    _ = try fakeAlone(directory)
    let script = directory.appending(path: "claude-team")
    try Data("""
        #!/bin/sh
        cd "\(directory.path)"
        cat > "team-$$"
        if grep -q "^Your notes about all" "team-$$"; then echo lead >> order; cat result.json; exit; fi
        echo start >> order
        if grep -q "^=== \(file)" "team-$$"; then \(when.isEmpty ? ":" : when); fi
        sleep 1
        echo end >> order
        cat all.json
        """.utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    return Claude(command: script.path, timeout: .seconds(20))
}
private func order(_ directory: URL) throws -> [String] { try String(contentsOf: directory.appending(path: "order"), encoding: .utf8).split(separator: "\n").map(String.init) }
/// One piece for each file, whatever their size.
private func team(_ root: URL, _ cache: ReadingCache, helpers: Int = 3) async throws -> AloneOffer {
    let offer = AloneOffer(try await scan(root), root: root, cache: cache, helpers: helpers)
    return AloneOffer(offer, pieces: offer.notes.files.keys.sorted().map { .init(name: $0, files: [$0]) })
}
private actor Seen {
    var all: [ReadingProgress] = []
    func add(_ progress: ReadingProgress) { all.append(progress) }
}

@Test func aTeamReadsAtTheSameTime() async throws {
    try await project { root in
        let directory = root.deletingLastPathComponent(), cache = ReadingCache(root: root, level: .team, in: directory), seen = Seen()
        try await readAlone(try await team(root, cache), cache: cache, claude: try fakeTeam(directory)) { await seen.add($0) }
        // All three start before the first one ends, and the lead comes last.
        #expect(try order(directory) == ["start", "start", "start", "end", "end", "end", "lead"])
        let record = try #require(cache.read()), last = try #require(await seen.all.last)
        #expect(record.level == .team && record.requests == 4 && record.sent.count == 3 && record.cost == 2 && record.tokensIn == 40)
        #expect(last.pieces?.allSatisfy { $0.state == .done && $0.read == 1 && $0.links == 1 } == true && last.done == 3 && last.total == 4)
        #expect(Comparison(record.reading, graph: try await scan(root), source: projectSource(root)).matched == 1)

        // Level 2 has nothing left to read, and keeps a result of its own.
        let alone = ReadingCache(root: root, level: .alone, in: directory), offer = AloneOffer(try await scan(root), root: root, cache: alone)
        #expect(alone.read() == nil && offer.notes.unread.isEmpty && !offer.isUpToDate && offer.estimate.requests == 1)
        #expect(AloneOffer(try await scan(root), root: root, cache: cache).isUpToDate)
        #expect(AloneOffer(try await scan(root), root: root, cache: cache, fresh: true).notes.unread.count == 3)
    }
}

@Test func aTeamNeverHasMoreThanItsHelpers() async throws {
    try await project { root in
        let directory = root.deletingLastPathComponent(), cache = ReadingCache(root: root, level: .team, in: directory)
        try await readAlone(try await team(root, cache, helpers: 2), cache: cache, claude: try fakeTeam(directory)) { _ in }
        var now = 0, most = 0
        for line in try order(directory) { now += line == "start" ? 1 : line == "end" ? -1 : 0; most = max(most, now) }
        #expect(most == 2)
    }
}

@Test func aTeamGoesOnFromWhatIsMissing() async throws {
    try await project { root in
        let directory = root.deletingLastPathComponent(), cache = ReadingCache(root: root, level: .team, in: directory), seen = Seen()
        let broken = try fakeTeam(directory, file: "App/Net.swift", when: #"echo '{"result": "Overloaded", "is_error": true}'; exit 1"#)
        do {
            try await readAlone(try await team(root, cache), cache: cache, claude: broken) { await seen.add($0) }
            Issue.record("should fail")
        } catch { #expect(error.localizedDescription.contains("Overloaded") && error.localizedDescription.contains("2 of 3 files")) }
        // The others finished, and the lead did not start without all notes.
        let lines = try order(directory)
        #expect(cache.read() == nil && cache.notes().keys.sorted() == ["App/Cart.swift", "App/Store.swift"] && !lines.contains("lead"))
        #expect(await seen.all.last?.pieces?.map(\.state) == [.done, .failed, .done])
        let rest = try await team(root, cache)
        #expect(rest.notes.unread == ["App/Net.swift"] && rest.estimate.requests == 2)
        try await readAlone(rest, cache: cache, claude: try fakeTeam(directory)) { _ in }
        #expect(cache.read()?.sent == ["App/Net.swift"])
    }
}

@Test func aTeamStopsWhenThePlanIsUsedUp() async throws {
    try await project { root in
        let directory = root.deletingLastPathComponent(), cache = ReadingCache(root: root, level: .team, in: directory)
        let claude = try fakeTeam(directory, file: "App/", when: #"echo '{"result": "You have hit your limit", "is_error": true}' | sed 's/You have/You/'; exit 1"#)
        await #expect(throws: Problem.self) { try await readAlone(try await team(root, cache, helpers: 1), cache: cache, claude: claude) { _ in } }
        // No second one is started to hear the same.
        #expect(try order(directory) == ["start"])
    }
}

@Test func aTeamIsNotToldWhoReadsWhat() async throws {
    try await project { root in
        var graph = try await scan(root)
        for index in graph.nodes.indices where ![.file].contains(graph.nodes[index].kind) { graph.nodes[index].name = graph.nodes[index].kind == .module ? graph.nodes[index].name : "GRAPHNAME\(index)" }
        let directory = root.deletingLastPathComponent(), cache = ReadingCache(root: root, level: .team, in: directory), offer = AloneOffer(graph, root: root, cache: cache)
        #expect(offer.pieces.flatMap(\.files).sorted() == ["App/Cart.swift", "App/Net.swift", "App/Store.swift"])
        try await readAlone(AloneOffer(offer, pieces: offer.pieces.flatMap { $0.files.map { .init(name: "PIECENAME", files: [$0]) } }), cache: cache, claude: try fakeTeam(directory)) { _ in }
        let sent = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("team-") }.map { try String(contentsOf: $0, encoding: .utf8) }
        #expect(sent.count == 4)
        for text in sent { for word in ["GRAPH", "PIECENAME", "ArchLens", "topsecretvalue", "Secrets.swift"] { #expect(!text.contains(word)) } }
    }
}
