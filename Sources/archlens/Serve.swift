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
        let shown = Shown()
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
            return try MapData(graph: graph, plain: Plain(graph, readme: readme), tour: Tour(graph), impact: impact, impactError: found.failure?.localizedDescription,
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
        case "GET /flow.json":
            guard let id = value("id") else {
                return Self.response("404 Not Found", "text/plain", Data("Not found".utf8))
            }
            do {
                return Self.response("200 OK", "application/json", try await flow(id, value("tap").flatMap(Int.init)))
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

    private static func response(_ status: String, _ type: String, _ body: Data) -> Data {
        let policy = "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src data:"
        return Data("""
            HTTP/1.1 \(status)\r
            Content-Type: \(type); charset=utf-8\r
            Content-Length: \(body.count)\r
            Content-Security-Policy: \(policy)\r
            X-Content-Type-Options: nosniff\r
            Cache-Control: no-store\r
            Connection: close\r
            \r\n
            """.utf8) + body
    }
}
