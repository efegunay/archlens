import Foundation
import Testing
@testable import archlens

private func get(_ path: String, host: String = "127.0.0.1:4170",
                 graph: @escaping @Sendable () async throws -> Data = { Data("{}".utf8) }) async -> String {
    let server = MapServer(port: 4170, graph: graph)
    return String(decoding: await server.respond(to: "GET \(path) HTTP/1.1\r\nHost: \(host)\r\n\r\n"), as: UTF8.self)
}

@Test func servesThePageAndTheGraph() async {
    let page = await get("/")
    #expect(page.hasPrefix("HTTP/1.1 200 OK\r\n"))
    #expect(page.contains("\r\n\r\n<!DOCTYPE html>"))
    #expect(await get("/graph.json", host: "localhost:4170").hasSuffix("\r\n\r\n{}"))
    #expect(await get("/../Package.swift").hasPrefix("HTTP/1.1 404"))
}

@Test func refusesOtherHostNames() async {
    #expect(await get("/graph.json", host: "evil.example:4170").hasPrefix("HTTP/1.1 403"))
}

@Test func scanErrorReachesThePage() async {
    let answer = await get("/graph.json") { throw CocoaError(.fileReadNoSuchFile) }
    #expect(answer.hasPrefix("HTTP/1.1 500"))
}
