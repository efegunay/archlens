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
        let server = MapServer(port: port) {
            let graph = try await project.scan()
            // Without a repository the rest of the map still works; the page says why changes are missing.
            let impact = Result { try changes.impact(on: graph, project: project) }
            return try MapData(graph: graph, impact: try? impact.get(), impactError: impact.failure?.localizedDescription).json()
        }
        try await server.start()

        let address = "http://127.0.0.1:\(port)"
        print("\(address) (Control-C stops it)")
        fflush(stdout)
        if !noOpen { try Process.run(URL(filePath: "/usr/bin/open"), arguments: [address]) }
        while true { try await Task.sleep(for: .seconds(3600)) }
    }
}

/// Everything the page shows.
private struct MapData: Encodable {
    var graph: Graph
    var impact: Impact?
    var impactError: String?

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
    /// Called for every load of the page.
    let map: @Sendable () async throws -> Data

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
        let host = lines.dropFirst().first { $0.lowercased().hasPrefix("host:") }?
            .dropFirst(5).trimmingCharacters(in: .whitespaces).lowercased()
        // A web page can point its own name at 127.0.0.1 and read the answer; its name gives it away.
        guard let host, ["127.0.0.1:\(port)", "localhost:\(port)"].contains(host) else {
            return Self.response("403 Forbidden", "text/plain", Data("Unknown host".utf8))
        }
        switch lines[0].split(separator: " ").prefix(2).joined(separator: " ") {
        case "GET /":
            return Self.response("200 OK", "text/html", Data(PackageResources.index_html))
        case "GET /map.json":
            do {
                return Self.response("200 OK", "application/json", try await map())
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
