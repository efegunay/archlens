import Foundation

/// A message for the person, in the terminal and on the page.
struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Asks Claude through the `claude` command of this Mac, with its login. Sends the code to Anthropic:
/// call it only when the person asked for it.
struct Claude: Sendable {
    var command = "claude"
    var timeout: Duration = .seconds(180)

    /// Looked up like `env` does. Says nothing about the login.
    static var isInstalled: Bool {
        (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").contains { FileManager.default.isExecutableFile(atPath: "\($0)/claude") }
    }

    /// `model`: `opus` or `sonnet`; nil for the one the person uses.
    func answer(to text: String, instructions: String, model: String? = nil) async throws -> String {
        // An empty directory and no tools or customizations: nothing but `text` and `instructions` can be sent.
        let directory = URL.temporaryDirectory.appending(path: "archlens-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        // Files instead of pipes: no deadlock, and no SIGPIPE when the command stops early.
        func file(_ name: String, _ content: String = "") throws -> FileHandle {
            let url = directory.appending(path: name)
            try Data(content.utf8).write(to: url)
            return try FileHandle(forUpdating: url)
        }
        let output = try file("output"), errors = try file("errors")

        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [command, "--print", "--safe-mode", "--tools", "", "--no-session-persistence",
                             "--output-format", "text", "--system-prompt", instructions] + (model.map { ["--model", $0] } ?? [])
        process.currentDirectoryURL = directory
        process.standardInput = try file("input", text)
        process.standardOutput = output
        process.standardError = errors
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch {
                process.terminationHandler = nil
                done.resume(throwing: error)
                return
            }
            let pid = process.processIdentifier
            Task {
                try? await Task.sleep(for: timeout)
                if process.isRunning { kill(pid, SIGTERM) }
            }
        }

        func read(_ handle: FileHandle) throws -> String {
            try handle.seek(toOffset: 0)
            return String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let answer = try read(output)
        if process.terminationStatus == 0, process.terminationReason == .exit {
            guard !answer.isEmpty else { throw Problem("Claude gave an empty answer. Try again.") }
            return answer
        }
        if process.terminationReason == .uncaughtSignal { throw Problem("Claude did not finish within \(timeout.components.seconds) seconds.") }
        if process.terminationStatus == 127 {
            throw Problem("The claude command was not found. Install Claude Code, run claude once to sign in, then start ArchLens again.")
        }
        // `claude` reports some problems, such as a missing login, as its answer.
        let problem = try [read(errors), answer].first { !$0.isEmpty } ?? "it stopped with code \(process.terminationStatus)"
        throw Problem("Claude could not answer: \(problem)")
    }
}
