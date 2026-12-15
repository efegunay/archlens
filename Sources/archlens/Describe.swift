import ArchLensCore
import ArgumentParser
import CryptoKit
import Foundation

/// Claude's texts for one project, outside the project: ArchLens never writes into it.
/// shortcut: texts of old code stay, so going back to it costs nothing. Remove them when the file grows past a few MB.
struct DescriptionCache: Sendable {
    let file: URL

    init(root: URL, in directory: URL = .cachesDirectory.appending(path: "ArchLens")) {
        let name = SHA256.hash(data: Data(root.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        file = directory.appending(path: "\(name)/descriptions.json")
    }

    /// Empty when there is none, or it cannot be read: then everything can be written again.
    func read() -> [String: Written] {
        (try? JSONDecoder().decode([String: Written].self, from: Data(contentsOf: file))) ?? [:]
    }
    func add(_ written: [String: Written]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(read().merging(written) { $1 }).write(to: file, options: .atomic)
    }
}

/// What would be sent, to look at before saying yes. Exactly `requests` is sent after that.
struct DescriptionPreview: Sendable {
    var requests: [DescriptionRequest]
    var files: [String]
    var leftOut: [String]

    init(_ plan: DescriptionPlan, cache: [String: Written]) {
        (requests, files, leftOut) = (plan.requests(cache), plan.changedFiles(cache), plan.leftOut)
    }

    var characters: Int { requests.reduce(0) { $0 + $1.text.count + DescriptionPlan.instructions.count } }
    /// Rough: about 4 characters a token, and about 20 tokens for each answered line.
    var tokensToSend: Int { characters / 4 }
    var tokensToWrite: Int { requests.reduce(0) { $0 + $1.keys.count } * 20 }
    var text: String { DescriptionPlan.instructions + "\n\n" + requests.enumerated().map { "=== Request \($0 + 1) of \(requests.count)\n\n\($1.text)" }.joined(separator: "\n") }
}

extension ProjectOptions {
    func plan(_ graph: Graph, _ plain: Plain? = nil) -> DescriptionPlan {
        DescriptionPlan(graph, plain: plain ?? Plain(graph)) { try? String(contentsOf: root.appending(path: $0), encoding: .utf8) }
    }
}

/// Asks three questions at a time and keeps each answer as it arrives, so a problem halfway loses nothing that was paid for.
/// Call it only when the person has seen what is sent and said yes.
func describe(_ requests: [DescriptionRequest], cache: DescriptionCache, claude: Claude = Claude(timeout: .seconds(600)),
              progress: @Sendable (Int) async -> Void) async throws {
    var waiting = requests[...], done = 0, problem: (any Error)?
    await withTaskGroup(of: Result<[String: Written], any Error>.self) { group in
        func next() {
            guard problem == nil, let request = waiting.popFirst() else { return }
            group.addTask {
                do {
                    let answer = try await claude.answer(to: request.text, instructions: DescriptionPlan.instructions)
                    guard let written = DescriptionPlan.read(answer, for: request) else {
                        throw Problem("Claude’s answer could not be read. Try again: the texts that are ready stay.")
                    }
                    return .success(written)
                } catch { return .failure(error) }
            }
        }
        for _ in 0..<3 { next() }
        while let result = await group.next() {
            do {
                try cache.add(result.get())
                done += 1
                await progress(done)
            } catch { problem = problem ?? error }
            next()
        }
    }
    if let problem { throw problem }
}

struct Describe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Let Claude write better descriptions for the map.",
        discussion: "Shows what would be sent to Anthropic and asks first. Only new and changed code is sent. Uses the claude command and your Claude plan.")

    @OptionGroup var project: ProjectOptions

    @Flag(help: "Show what would be sent, and send nothing.")
    var dryRun = false

    @Option(help: "Also write the exact text that would be sent to this file.")
    var out: String?

    func run() async throws {
        let cache = DescriptionCache(root: project.root), preview = DescriptionPreview(project.plan(try await project.scan()), cache: cache.read())
        guard !preview.requests.isEmpty else { return print("Every description is up to date. There is nothing to send.") }
        print("Files (\(preview.files.count)):")
        for file in preview.files { print("  \(file)") }
        if !preview.leftOut.isEmpty { print("Never sent, their names say they hold secrets (\(preview.leftOut.count)):") }
        for file in preview.leftOut { print("  \(file)") }
        print("""

            \(preview.characters.formatted()) characters in \(preview.requests.count) request\(preview.requests.count == 1 ? "" : "s").
            Roughly \(preview.tokensToSend.formatted()) tokens to send and \(preview.tokensToWrite.formatted()) for the answers.
            """)
        if let out {
            try Data(preview.text.utf8).write(to: URL(fileURLWithPath: out), options: .atomic)
            print("The exact text: \(out)")
        }
        guard !dryRun else { return print("Nothing was sent.") }
        guard Claude.isInstalled else { throw Problem("The claude command was not found. Install Claude Code and run claude once to sign in.") }
        print("\nThis goes to Anthropic and counts toward your Claude plan. Send it? [y/N] ", terminator: "")
        fflush(stdout)
        guard ["y", "yes"].contains(readLine()?.trimmingCharacters(in: .whitespaces).lowercased()) else { return print("Nothing was sent.") }
        let total = preview.requests.count
        try await describe(preview.requests, cache: cache) { done in
            print("\(done) of \(total)")
            fflush(stdout)
        }
        print("Done. archlens serve shows the new descriptions.")
    }
}
