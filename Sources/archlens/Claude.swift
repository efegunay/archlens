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

    /// An answer with what it took.
    struct Report: Decodable, Sendable {
        struct Usage: Decodable, Sendable {
            var input_tokens: Int?
            var cache_creation_input_tokens: Int?
            var cache_read_input_tokens: Int?
            var output_tokens: Int?
            var into: Int { (input_tokens ?? 0) + (cache_creation_input_tokens ?? 0) + (cache_read_input_tokens ?? 0) }
        }
        var result: String?
        var is_error: Bool?
        var usage: Usage?
        /// What it would cost through the API, as the command says.
        var total_cost_usd: Double?
    }

    func report(to text: String, instructions: String) async throws -> Report {
        let answer = try await answer(to: text, instructions: instructions, format: "json")
        guard let report = try? JSONDecoder().decode(Report.self, from: Data(answer.utf8)), report.is_error != true, report.result != nil else {
            throw Problem("Claude could not answer: \(Self.said(answer).prefix(300))")
        }
        return report
    }
    /// The words of the command when the person's plan is used up, such as "You've hit your limit · resets 3pm".
    static func isLimit(_ problem: String) -> Bool { problem.contains(/(?i)(usage|session|weekly|rate|hit your|reached your)[^.]{0,30}limit|limit reached/) }
    /// The words in an answer, also when it is JSON.
    private static func said(_ answer: String) -> String { (try? JSONDecoder().decode(Report.self, from: Data(answer.utf8)))?.result ?? answer }

    func answer(to text: String, instructions: String, model: String? = nil, format: String = "text") async throws -> String {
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
                             "--output-format", format, "--system-prompt", instructions] + (model.map { ["--model", $0] } ?? [])
        process.currentDirectoryURL = directory
        process.standardInput = try file("input", text)
        process.standardOutput = output
        process.standardError = errors
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                process.terminationHandler = { _ in done.resume() }
                do { try process.run() } catch {
                    process.terminationHandler = nil
                    done.resume(throwing: error)
                    return
                }
                let pid = process.processIdentifier
                // Stopped just before it ran.
                if Task.isCancelled { kill(pid, SIGTERM) }
                Task {
                    try? await Task.sleep(for: timeout)
                    if process.isRunning { kill(pid, SIGTERM) }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()

        func read(_ handle: FileHandle) throws -> String {
            try handle.seek(toOffset: 0)
            return String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let answer = try read(output)
        if process.terminationStatus == 0, process.terminationReason == .exit {
            guard !answer.isEmpty else { throw Problem("Claude gave an empty answer. Try again.") }
            return answer
        }
        // 143: `claude` noticed the signal and left by itself.
        if process.terminationReason == .uncaughtSignal || process.terminationStatus == 143 { throw Problem("Claude did not finish within \(timeout.components.seconds) seconds.") }
        if process.terminationStatus == 127 {
            throw Problem("The claude command was not found. Install Claude Code, run claude once to sign in, then start ArchLens again.")
        }
        // `claude` reports some problems, such as a missing login, as its answer.
        let problem = try [read(errors), Self.said(answer)].first { !$0.isEmpty } ?? "it stopped with code \(process.terminationStatus)"
        throw Problem("Claude could not answer: \(problem)")
    }
}
