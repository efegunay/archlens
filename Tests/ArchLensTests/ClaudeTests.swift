import Foundation
import Testing
@testable import archlens

/// Runs a shell script in place of the real command.
private func ask(_ script: String, timeout: Duration = .seconds(20)) async throws -> String {
    let url = FileManager.default.temporaryDirectory.appending(path: "archlens-claude-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("#!/bin/sh\n\(script)".utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return try await Claude(command: url.path, timeout: timeout).answer(to: "the diff", instructions: "explain")
}

private func problem(_ work: () async throws -> String) async -> String {
    do { return "no error: \(try await work())" } catch { return error.localizedDescription }
}

@Test func sendsOnlyTheTextWithoutTools() async throws {
    let answer = try await ask(#"cat; for a in "$@"; do echo "[$a]"; done"#)
    #expect(answer.hasPrefix("the diff["))
    #expect(answer.contains("[--safe-mode]\n[--tools]\n[]\n"))
    #expect(answer.hasSuffix("[--system-prompt]\n[explain]"))
}

@Test func explainsWhatWentWrong() async {
    #expect(await problem { try await Claude(command: "archlens-no-such-command").answer(to: "", instructions: "") }.contains("was not found"))
    #expect(await problem { try await ask("echo Not logged in; exit 1") } == "Claude could not write the summary: Not logged in")
    #expect(await problem { try await ask("exit 0") }.contains("empty answer"))
    #expect(await problem { try await ask("exec sleep 30", timeout: .milliseconds(300)) }.contains("did not finish"))
}
