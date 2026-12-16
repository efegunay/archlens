import AppKit
import ArchLensCore
import Foundation
import Testing
@testable import archlens

private func get(_ path: String, host: String = "127.0.0.1:4170",
                 map: @escaping @Sendable (String?) async throws -> Data = { Data(($0 ?? "{}").utf8) }) async -> String {
    let server = MapServer(port: 4170, map: map, summary: { _, _ in throw CocoaError(.featureUnsupported) },
                           flow: { Data("\($0) \($1 ?? -1)".utf8) }, open: { _, _, _ in })
    return String(decoding: await server.respond(to: "GET \(path) HTTP/1.1\r\nHost: \(host)\r\n\r\n"), as: UTF8.self)
}

@Test func servesThePageAndTheMap() async {
    let page = await get("/")
    #expect(page.hasPrefix("HTTP/1.1 200 OK\r\n"))
    #expect(page.contains("\r\n\r\n<!DOCTYPE html>"))
    #expect(await get("/map.json", host: "localhost:4170").hasSuffix("\r\n\r\n{}"))
    #expect(await get("/?since=abc").contains("\r\n\r\n<!DOCTYPE html>"))
    #expect(await get("/map.json?since=abc").hasSuffix("\r\n\r\nabc"))
    #expect(await get("/../Package.swift").hasPrefix("HTTP/1.1 404"))
}

@Test func refusesOtherHostNames() async {
    #expect(await get("/map.json", host: "evil.example:4170").hasPrefix("HTTP/1.1 403"))
}

@Test func scanErrorReachesThePage() async {
    let answer = await get("/map.json") { _ in throw CocoaError(.fileReadNoSuchFile) }
    #expect(answer.hasPrefix("HTTP/1.1 500"))
}

@Test func asksClaudeOnlyByPost() async {
    let server = MapServer(port: 4170, map: { _ in Data("{}".utf8) }, summary: { "\($0) in \($1)" },
                           flow: { _, _ in Data() }, open: { _, _, _ in })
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

@Test func opensFilesOnlyForItsOwnPage() async {
    let server = MapServer(port: 4170, map: { _ in Data() }, summary: { _, _ in "" }, flow: { _, _ in Data() },
                           open: { throw Problem("\($0) \($1 ?? -1) \($2 ?? "any")") })
    func answer(_ request: String, origin: String?) async -> String {
        let origin = origin.map { "Origin: \($0)\r\n" } ?? ""
        return String(decoding: await server.respond(to: "\(request) HTTP/1.1\r\nHost: 127.0.0.1:4170\r\n\(origin)\r\n"), as: UTF8.self)
    }
    let request = "POST /open?path=App%2FA%20b.swift&line=12&ide=dev.zed.Zed"
    #expect(await answer(request, origin: "http://127.0.0.1:4170").hasSuffix("\r\n\r\nApp/A b.swift 12 dev.zed.Zed"))
    #expect(await answer(request, origin: "http://evil.example").hasPrefix("HTTP/1.1 403"))
    #expect(await answer(request, origin: nil).hasPrefix("HTTP/1.1 403"))
    #expect(await answer("GET /open?path=A.swift", origin: "http://127.0.0.1:4170").hasPrefix("HTTP/1.1 404"))
}

@Test func buildsACopyOnlyForItsOwnPage() async {
    let server = MapServer(port: 4170, map: { _ in Data() }, summary: { _, _ in "" }, flow: { _, _ in Data() }, open: { _, _, _ in }, index: { Data($0.utf8) })
    func answer(_ request: String, origin: String? = nil) async -> String {
        let origin = origin.map { "Origin: \($0)\r\n" } ?? ""
        return String(decoding: await server.respond(to: "\(request) HTTP/1.1\r\nHost: 127.0.0.1:4170\r\n\(origin)\r\n"), as: UTF8.self)
    }
    #expect(await answer("GET /index/status").hasSuffix("\r\n\r\nstatus"))
    #expect(await answer("POST /index/on", origin: "http://127.0.0.1:4170").hasSuffix("\r\n\r\non"))
    #expect(await answer("POST /index/on").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("POST /index/off", origin: "http://evil.example").hasPrefix("HTTP/1.1 403"))
    #expect(await answer("GET /index/on").hasPrefix("HTTP/1.1 404"))
}

@Test func opensOnlyFilesOfTheMap() throws {
    let root = URL(filePath: "/project", directoryHint: .isDirectory)
    let graph = Graph(metadata: Metadata(root: root.path, language: "swift", analyzer: "test"),
                      nodes: [Node(id: "file:A.swift", kind: .file, name: "A.swift", path: "A.swift")], edges: [])
    #expect(try sourceFile("A.swift", in: graph, root: root).path == "/project/A.swift")
    #expect(throws: Problem.self) { try sourceFile("../.ssh/id", in: graph, root: root) }
    #expect(throws: Problem.self) { try sourceFile("A.swift", in: nil, root: root) }
}

@Test func readsCodeOnlyThroughItsCheck() async {
    let server = MapServer(port: 4170, map: { _ in Data() }, summary: { _, _ in "" }, flow: { _, _ in Data() }, open: { _, _, _ in },
                           code: { path in
                               guard path == "App/A b.swift" else { throw Problem("no \(path)") }
                               return Data("let a = 1".utf8)
                           }, diff: { path in
                               guard path == "App/A b.swift" else { throw Problem("no \(path)") }
                               return Data("+let a = 1".utf8)
                           })
    func answer(_ path: String) async -> String {
        String(decoding: await server.respond(to: "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:4170\r\n\r\n"), as: UTF8.self)
    }
    #expect(await answer("/code?path=App%2FA%20b.swift").hasSuffix("\r\n\r\nlet a = 1"))
    #expect(await answer("/code?path=..%2Fsecret").hasPrefix("HTTP/1.1 500"))
    #expect(await answer("/code").hasPrefix("HTTP/1.1 404"))
    #expect(await answer("/diff?path=App%2FA%20b.swift").hasSuffix("\r\n\r\n+let a = 1"))
    #expect(await answer("/diff?path=..%2Fsecret").hasPrefix("HTTP/1.1 500"))
}

@Test func makesPicturesSmall() throws {
    let large = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 1200, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let png = try #require(large.representation(using: .png, properties: [:])), data = try #require(smallImage(png))
    let small = try #require(NSBitmapImageRep(data: data))
    #expect(small.pixelsWide == 280 && small.pixelsHigh == 560)
    #expect(smallImage(Data("no picture".utf8)) == nil)
}
