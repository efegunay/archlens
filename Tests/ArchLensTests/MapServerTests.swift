import Foundation
import Testing
@testable import archlens

private func get(_ path: String, host: String = "127.0.0.1:4170",
                 map: @escaping @Sendable () async throws -> Data = { Data("{}".utf8) }) async -> String {
    let server = MapServer(port: 4170, map: map, summary: { _, _ in throw CocoaError(.featureUnsupported) },
                           flow: { Data("\($0) \($1 ?? -1)".utf8) })
    return String(decoding: await server.respond(to: "GET \(path) HTTP/1.1\r\nHost: \(host)\r\n\r\n"), as: UTF8.self)
}

@Test func servesThePageAndTheMap() async {
    let page = await get("/")
    #expect(page.hasPrefix("HTTP/1.1 200 OK\r\n"))
    #expect(page.contains("\r\n\r\n<!DOCTYPE html>"))
    #expect(await get("/map.json", host: "localhost:4170").hasSuffix("\r\n\r\n{}"))
    #expect(await get("/../Package.swift").hasPrefix("HTTP/1.1 404"))
}

@Test func refusesOtherHostNames() async {
    #expect(await get("/map.json", host: "evil.example:4170").hasPrefix("HTTP/1.1 403"))
}

@Test func scanErrorReachesThePage() async {
    let answer = await get("/map.json") { throw CocoaError(.fileReadNoSuchFile) }
    #expect(answer.hasPrefix("HTTP/1.1 500"))
}

@Test func asksClaudeOnlyByPost() async {
    let server = MapServer(port: 4170, map: { Data("{}".utf8) }, summary: { "\($0) in \($1)" },
                           flow: { _, _ in Data() })
    func answer(_ request: String) async -> String {
        String(decoding: await server.respond(to: "\(request) HTTP/1.1\r\nHost: 127.0.0.1:4170\r\n\r\n"), as: UTF8.self)
    }
    #expect(await answer("POST /summary/id/tr").hasSuffix("\r\n\r\nid in tr"))
    #expect(await answer("GET /summary/id/tr").hasPrefix("HTTP/1.1 404"))
    #expect(await answer("POST /summary/id").hasPrefix("HTTP/1.1 404"))
}

@Test func decodesWhatAFlowStartsFrom() async {
    #expect(await get("/flow.json?id=function%3AApp%2FA.b(_%3A)%232&tap=3").hasSuffix("\r\n\r\nfunction:App/A.b(_:)#2 3"))
    #expect(await get("/flow.json?id=a").hasSuffix("\r\n\r\na -1"))
    #expect(await get("/flow.json?tap=1").hasPrefix("HTTP/1.1 404"))
}
