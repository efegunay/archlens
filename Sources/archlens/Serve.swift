import ArchLensCore
import ArgumentParser
import Foundation
import Network

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Open a Swift project's map in the browser.",
        discussion: "Only this Mac can reach the map. Reloading the page scans the project again.")

    @OptionGroup var project: ProjectOptions
    @OptionGroup var changes: ChangeOptions

    @Option(help: "The port on 127.0.0.1.")
    var port: UInt16 = 4170

    @Flag(help: "Print the address without opening the browser.")
    var noOpen = false

    func run() async throws {
        _ = try await project.scan()    // A wrong path or index fails here, not in the browser.
        if changes.since != nil { _ = try changes.base(in: Git(root: project.root)) }
        let project = project, changes = changes
        let shown = Shown(), cache = DescriptionCache(root: project.root)
        let server = MapServer(port: port, map: { since in
            let git = Git(root: project.root)
            var changes = changes
            if let since { (changes.since, changes.workingTree) = (since, false) }
            let graph = try await project.scan()
            // Without a repository the rest of the map still works; the page says why changes are missing.
            let found = Result { [changes] in
                let impact = try changes.impact(on: graph, project: project)
                return (impact, try SummaryRequest(impact, graph: graph, git: git))
            }
            let (impact, request) = (try? found.get()) ?? (nil, nil)
            await shown.set(graph, changes: impact?.changeSet)
            let readme = ["README.md", "Readme.md", "readme.md"].lazy.compactMap { try? String(contentsOf: project.root.appending(path: $0), encoding: .utf8) }.first
            let plain = Plain(graph, readme: readme), plan = project.plan(graph, plain), written = cache.read()
            return try MapData(graph: graph, plain: plain, better: plan.better(written), undescribed: plan.changedFiles(written).count, tour: Tour(graph), impact: impact, impactError: found.failure?.localizedDescription,
                               request: request, requestID: await shown.set(request),
                               recent: (try? git.recent(15)) ?? [],
                               uncommitted: (try? !git.changedFiles(since: "HEAD", matching: "*.swift").isEmpty) ?? false).json()
        }, summary: { id, language in
            guard let request = await shown.request(id), let instructions = request.instructions[language] else {
                throw Problem("The page was loaded again since. Reload it to see what would be sent now.")
            }
            return try await Claude().answer(to: request.text, instructions: instructions)
        }, flow: { id, tap in
            guard let graph = await shown.graph, let flow = Flow(from: id, tap: tap, in: graph, changes: await shown.changes) else {
                throw Problem("This is not in the project any more. Reload the page.")
            }
            return try JSONEncoder().encode(flow)
        }, open: { path, line in
            try await openInXcode(sourceFile(path, in: await shown.graph, root: project.root), line: line)
        }, descriptions: { action, id in
            switch action {
            case "preview":
                // From the files as they are now, not as they were when the page loaded.
                let plan = project.plan(try await project.scan())
                return try JSONEncoder().encode(DescriptionOffer(id: await shown.offer(plan, cache: cache.read()), await shown.preview))
            case "start":
                guard let (plan, requests) = await shown.accept(id) else {
                    throw Problem("This was already started, or the page is old. Reload it to see what would be sent now.")
                }
                Task {
                    let found: (any Error)?
                    do {
                        try await describe(requests, cache: cache) { await shown.describing(done: $0) }
                        found = nil
                    } catch { found = error }
                    let written = cache.read()
                    await shown.described(plan.better(written), undescribed: plan.changedFiles(written).count, problem: found?.localizedDescription)
                }
                return try JSONEncoder().encode(await shown.progress)
            default:
                return try JSONEncoder().encode(await shown.progress)
            }
        })
        try await server.start()

        let address = "http://127.0.0.1:\(port)"
        print("\(address) (Control-C stops it)")
        fflush(stdout)
        if !noOpen { try Process.run(URL(filePath: "/usr/bin/open"), arguments: [address]) }
        while true { try await Task.sleep(for: .seconds(3600)) }
    }
}

/// What the last loaded page shows. Of the text for Claude, exactly that is sent, and only by its button.
/// The id is random, so another web page cannot ask for it.
private actor Shown {
    private(set) var graph: Graph?
    private(set) var changes: ChangeSet?
    private var current: (id: String, request: SummaryRequest)?

    func set(_ graph: Graph, changes: ChangeSet?) { (self.graph, self.changes) = (graph, changes) }
    func set(_ request: SummaryRequest?) -> String? {
        current = request.map { (UUID().uuidString, $0) }
        return current?.id
    }
    func request(_ id: String) -> SummaryRequest? { current?.id == id ? current?.request : nil }

    // The same for descriptions: only what was looked at is sent, and only once.
    private var offered: (id: String, plan: DescriptionPlan)?
    private(set) var preview: DescriptionPreview?
    private(set) var progress = DescriptionProgress()

    func offer(_ plan: DescriptionPlan, cache: [String: Written]) -> String {
        let id = UUID().uuidString
        (offered, preview) = ((id, plan), DescriptionPreview(plan, cache: cache))
        return id
    }
    func accept(_ id: String?) -> (DescriptionPlan, [DescriptionRequest])? {
        guard !progress.running, let offered, offered.id == id, let requests = preview?.requests else { return nil }
        (self.offered, preview) = (nil, nil)
        progress = DescriptionProgress(running: true, total: requests.count)
        return (offered.plan, requests)
    }
    func describing(done: Int) { progress.done = done }
    func described(_ better: Better, undescribed: Int, problem: String?) {
        progress = DescriptionProgress(running: false, done: progress.done, total: progress.total, problem: problem, better: better, undescribed: undescribed)
    }
}

private struct DescriptionProgress: Encodable {
    var running = false
    var done = 0
    var total = 0
    var problem: String?
    /// When it stopped: what there is now.
    var better: Better?
    var undescribed: Int?
}

/// What the page shows before anything is sent.
private struct DescriptionOffer: Encodable {
    var id: String
    var files: [String]
    var leftOut: [String]
    var characters: Int
    var tokensToSend: Int
    var tokensToWrite: Int
    var requests: Int
    var text: String
    var hasClaude = Claude.isInstalled

    init(id: String, _ preview: DescriptionPreview?) {
        self.id = id
        (files, leftOut, requests) = (preview?.files ?? [], preview?.leftOut ?? [], preview?.requests.count ?? 0)
        (characters, tokensToSend, tokensToWrite, text) = (preview?.characters ?? 0, preview?.tokensToSend ?? 0, preview?.tokensToWrite ?? 0, preview?.text ?? "")
    }
}

/// Where `path` is on this Mac. Only a file of the map: the page cannot open anything else.
func sourceFile(_ path: String, in graph: Graph?, root: URL) throws -> URL {
    guard graph?.nodes.contains(where: { $0.kind == .file && $0.path == path }) == true else {
        throw Problem("\(path) is not in the project any more. Reload the page.")
    }
    return root.appending(path: path)
}

private func openInXcode(_ file: URL, line: Int?) async throws {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/xed")
    process.arguments = (line.map { ["--line", "\($0)"] } ?? []) + [file.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
        process.terminationHandler = { _ in done.resume() }
        do { try process.run() } catch {
            process.terminationHandler = nil
            done.resume(throwing: error)
        }
    }
    guard process.terminationStatus == 0 else {
        throw Problem("Xcode could not open \(file.lastPathComponent). Check that Xcode is installed and has been opened once.")
    }
}

/// Everything the page shows.
private struct MapData: Encodable {
    var graph: Graph
    var plain: Plain
    /// Claude's texts, when there are any. The page's switch chooses.
    var better: Better
    /// Files with code that Claude has not described.
    var undescribed: Int
    var tour: Tour
    var impact: Impact?
    var impactError: String?
    var request: SummaryRequest?
    var requestID: String?
    /// To choose what to compare with.
    var recent: [Commit]
    var uncommitted: Bool
    /// In the order to show them.
    var effectKinds = Effect.Kind.allCases
    var effectWords = Dictionary(uniqueKeysWithValues: Effect.Kind.allCases.map { ($0.rawValue, $0.words) })

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { error } else { nil }
    }
}

/// Serves the page and its data to this Mac only.
struct MapServer: Sendable {
    let port: UInt16
    /// Called for every load of the page, with the commit to compare with when the person chose one.
    let map: @Sendable (String?) async throws -> Data
    /// Called when the person asks Claude for a summary, with the request's id and the language.
    let summary: @Sendable (String, String) async throws -> String
    /// What runs after a function, or after one of a declaration's taps.
    let flow: @Sendable (String, Int?) async throws -> Data
    /// Opens a file of the project in Xcode, at a line.
    let open: @Sendable (String, Int?) async throws -> Void
    /// Claude's descriptions: `preview`, `start` with the preview's id, or `progress`.
    var descriptions: @Sendable (String, String?) async throws -> Data = { _, _ in throw Problem("Not available") }

    func start() async throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            receive(from: connection, buffer: Data())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.resume()
                case .failed(let error), .waiting(let error):
                    continuation.resume(throwing: ValidationError("Port \(port) is not available (\(error.localizedDescription)). Choose another with --port."))
                default: return
                }
                listener.stateUpdateHandler = nil
            }
            listener.start(queue: .global())
        }
    }

    private func receive(from connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
            let buffer = buffer + (data ?? Data())
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                Task {
                    let response = await respond(to: String(decoding: buffer, as: UTF8.self))
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                }
            } else if isComplete || error != nil || buffer.count > 65_536 {
                connection.cancel()
            } else {
                receive(from: connection, buffer: buffer)
            }
        }
    }

    func respond(to request: String) async -> Data {
        let lines = request.components(separatedBy: "\r\n")
        func header(_ name: String) -> String? {
            lines.dropFirst().first { $0.lowercased().hasPrefix(name + ":") }?
                .dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces).lowercased()
        }
        let host = header("host")
        // A web page can point its own name at 127.0.0.1 and read the answer; its name gives it away.
        guard let host, ["127.0.0.1:\(port)", "localhost:\(port)"].contains(host) else {
            return Self.response("403 Forbidden", "text/plain", Data("Unknown host".utf8))
        }
        let target = lines[0].split(separator: " ").prefix(2).joined(separator: " ")
        let query = URLComponents(string: String(target.drop { $0 != "/" }))?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        switch target.prefix(while: { $0 != "?" }) {
        case "GET /":
            return Self.response("200 OK", "text/html", Data(PackageResources.index_html))
        case "GET /map.json":
            do {
                return Self.response("200 OK", "application/json", try await map(value("since")))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case "GET /symbol.png":
            guard let image = value("name").flatMap(symbolImage) else { return Self.response("404 Not Found", "text/plain", Data("Not an Apple symbol".utf8)) }
            return Self.response("200 OK", "image/png", image, cache: "private, max-age=86400")
        case "GET /flow.json":
            guard let id = value("id") else {
                return Self.response("404 Not Found", "text/plain", Data("Not found".utf8))
            }
            do {
                return Self.response("200 OK", "application/json", try await flow(id, value("tap").flatMap(Int.init)))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case "GET /descriptions/preview", "GET /descriptions/progress", "POST /descriptions/start":
            let isStart = target.hasPrefix("POST")
            guard !isStart || header("origin") == "http://\(host)" else { return Self.response("403 Forbidden", "text/plain", Data("Unknown page".utf8)) }
            do {
                return Self.response("200 OK", "application/json", try await descriptions(isStart ? "start" : target.hasSuffix("preview") ? "preview" : "progress", value("id")))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case "POST /open":
            // Any web page can send this request; the browser says which one did.
            guard header("origin") == "http://\(host)" else { return Self.response("403 Forbidden", "text/plain", Data("Unknown page".utf8)) }
            guard let path = value("path") else { return Self.response("404 Not Found", "text/plain", Data("Not found".utf8)) }
            do {
                try await open(path, value("line").flatMap(Int.init))
                return Self.response("200 OK", "text/plain", Data())
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case _ where target.hasPrefix("POST /summary/"):
            let parts = target.split(separator: "/").map(String.init)   // "POST ", "summary", id, language
            guard parts.count == 4 else { return Self.response("404 Not Found", "text/plain", Data("Not found".utf8)) }
            do {
                return Self.response("200 OK", "text/plain", Data(try await summary(parts[2], parts[3]).utf8))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        default:
            return Self.response("404 Not Found", "text/plain", Data("Not found".utf8))
        }
    }

    private static func response(_ status: String, _ type: String, _ body: Data, cache: String = "no-store") -> Data {
        let policy = "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:"
        return Data("""
            HTTP/1.1 \(status)\r
            Content-Type: \(type)\(type.hasPrefix("image") ? "" : "; charset=utf-8")\r
            Content-Length: \(body.count)\r
            Content-Security-Policy: \(policy)\r
            X-Content-Type-Options: nosniff\r
            Cache-Control: \(cache)\r
            Connection: close\r
            \r\n
            """.utf8) + body
    }
}
