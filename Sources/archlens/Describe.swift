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

/// What would be sent of one kind, to look at before saying yes. Exactly `requests` is sent after that.
struct DescriptionPreview: Sendable {
    var kind: DescriptionRequest.Kind
    var requests: [DescriptionRequest]
    var files: [String]

    init(_ plan: DescriptionPlan, _ kind: DescriptionRequest.Kind, cache: [String: Written]) {
        (self.kind, requests, files) = (kind, plan.requests(cache, kind), kind == .parts ? [] : plan.changedFiles(cache, [kind]))
    }

    var characters: Int { requests.reduce(0) { $0 + $1.text.count + kind.instructions.count } }
    /// Rough, from real requests: code has about 2.2 characters a token. An answered line has about 20 tokens, the parts about 1,500.
    var tokensToSend: Int { characters * 10 / 22 }
    var tokensToWrite: Int { requests.isEmpty ? 0 : kind == .parts ? 1_500 : requests.reduce(0) { $0 + $1.keys.count } * 20 }
    var text: String { kind.instructions + "\n\n" + requests.enumerated().map { "=== Request \($0 + 1) of \(requests.count)\n\n\($1.text)" }.joined(separator: "\n") }
}

extension ProjectOptions {
    func plan(_ graph: Graph, _ plain: Plain? = nil) -> DescriptionPlan {
        DescriptionPlan(graph, plain: plain ?? Plain(graph), interfaces: graph.metadata.language == "swift" ? interfaces() : []) { try? String(contentsOf: root.appending(path: $0), encoding: .utf8) }
    }

    /// Files that can name a screen without being code that ArchLens reads.
    private func interfaces() -> [String] {
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var found: [String] = []
        while let file = files.nextObject() as? URL {
            if excluded.contains(file.lastPathComponent) { files.skipDescendants() }
            else if ["storyboard", "xib", "plist", "h", "pbxproj", "intentdefinition"].contains(file.pathExtension), let text = try? String(contentsOf: file, encoding: .utf8) { found.append(text) }
        }
        return found
    }
}

/// Asks three questions at a time and keeps each answer as it arrives, so a problem halfway loses nothing that was paid for.
/// Call it only when the person has seen what is sent and said yes.
func describe(_ requests: [DescriptionRequest], cache: DescriptionCache, claude: Claude = Claude(timeout: .seconds(600)),
              read: @escaping @Sendable (String, DescriptionRequest) -> [String: Written]? = { DescriptionPlan.read($0, for: $1) }, progress: @Sendable (Int) async -> Void) async throws {
    var waiting = requests[...], done = 0, problem: (any Error)?
    await withTaskGroup(of: Result<[String: Written], any Error>.self) { group in
        func next() {
            guard problem == nil, let request = waiting.popFirst() else { return }
            group.addTask {
                do {
                    let answer = try await claude.answer(to: request.text, instructions: request.kind.instructions, model: request.kind.model)
                    guard let written = read(answer, request) else {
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
        abstract: "Let Claude sort, name and describe the map.",
        discussion: "Shows what would be sent to Anthropic and asks first. Only new and changed code is sent. Uses the claude command and your Claude plan.")

    @OptionGroup var project: ProjectOptions

    @Flag(help: "Show what would be sent, and send nothing.")
    var dryRun = false

    @Option(help: "What Claude does, comma separated: parts (the big parts of the app), pages (names of screens and buttons, and what is not used), texts (a sentence for every file, type and function).")
    var only = "parts,pages,texts"

    private var kinds: [DescriptionRequest.Kind] { only.split(separator: ",").compactMap { DescriptionRequest.Kind(rawValue: $0.trimmingCharacters(in: .whitespaces)) } }
    func validate() throws {
        if kinds.isEmpty || kinds.count != only.split(separator: ",").count { throw ValidationError("--only takes parts, pages and texts.") }
    }

    @Option(help: "Also write the exact text that would be sent to this file.")
    var out: String?

    func run() async throws {
        let cache = DescriptionCache(root: project.root), plan = project.plan(try await project.scan()), known = cache.read()
        let previews = kinds.map { DescriptionPreview(plan, $0, cache: known) }.filter { !$0.requests.isEmpty }, requests = previews.flatMap(\.requests)
        guard !requests.isEmpty else { return print("Every description is up to date. There is nothing to send.") }
        let files = Set(previews.flatMap(\.files)).sorted()
        print("Files (\(files.count)):")
        for file in files { print("  \(file)") }
        if previews.contains(where: { $0.kind == .parts }) { print("And the names and first comments of all types, to sort them.") }
        if !plan.leftOut.isEmpty { print("Never sent, their names say they hold secrets (\(plan.leftOut.count)):") }
        for file in plan.leftOut { print("  \(file)") }
        print("""

            \(previews.reduce(0) { $0 + $1.characters }.formatted()) characters in \(requests.count) request\(requests.count == 1 ? "" : "s").
            Roughly \(previews.reduce(0) { $0 + $1.tokensToSend }.formatted()) tokens to send and \(previews.reduce(0) { $0 + $1.tokensToWrite }.formatted()) for the answers.
            """)
        if let out {
            try Data(previews.map(\.text).joined(separator: "\n\n").utf8).write(to: URL(fileURLWithPath: out), options: .atomic)
            print("The exact text: \(out)")
        }
        guard !dryRun else { return print("Nothing was sent.") }
        guard Claude.isInstalled else { throw Problem("The claude command was not found. Install Claude Code and run claude once to sign in.") }
        print("\nThis goes to Anthropic and counts toward your Claude plan. Send it? [y/N] ", terminator: "")
        fflush(stdout)
        guard ["y", "yes"].contains(readLine()?.trimmingCharacters(in: .whitespaces).lowercased()) else { return print("Nothing was sent.") }
        try await describe(requests, cache: cache, read: { plan.read($0, for: $1) }) { done in
            print("\(done) of \(requests.count)")
            fflush(stdout)
        }
        print("Done. archlens serve shows the new descriptions.")
    }
}
