import ArchLensCore
import ArgumentParser
import Foundation

/// What Claude told about a project and what it took. Kept outside the project: ArchLens never writes into it.
struct ReadingRecord: Codable, Sendable {
    var version = ReadingPlan.version
    var level: Reading.Level
    var date: Date
    var seconds: Double
    /// The code as it was then.
    var hashes: [String: String]
    /// Files whose code was sent, in the last run.
    var sent: [String]
    /// Characters of their code.
    var characters: Int
    /// Everything that was sent: the map goes along with each request.
    var sentCharacters: Int
    var requests: Int
    /// Nil when the command did not say.
    var tokensIn: Int?
    var tokensOut: Int?
    /// Only the files that changed were read again.
    var isUpdate: Bool
    var reading: Reading
}

struct ReadingCache: Sendable {
    let file: URL

    init(root: URL, in directory: URL = .cachesDirectory.appending(path: "ArchLens")) {
        file = DescriptionCache(root: root, in: directory).file.deletingLastPathComponent().appending(path: "reading.json")
    }

    /// Nil when there is none, or it was made in another way.
    func read() -> ReadingRecord? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(ReadingRecord.self, from: Data(contentsOf: file))).flatMap { $0.version == ReadingPlan.version ? $0 : nil }
    }
    func write(_ record: ReadingRecord) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        (encoder.outputFormatting, encoder.dateEncodingStrategy) = (.sortedKeys, .iso8601)
        try encoder.encode(record).write(to: file, options: .atomic)
    }
}

/// Reads a file of the project by its path. A link that leads out of the project is not followed.
func projectSource(_ root: URL) -> @Sendable (String) -> String? {
    let home = root.resolvingSymlinksInPath().path + "/"
    return { path in
        let file = root.appending(path: path).resolvingSymlinksInPath()
        return file.path.hasPrefix(home) ? try? String(contentsOf: file, encoding: .utf8) : nil
    }
}

/// What would be sent, to look at before saying yes.
struct ReadingOffer: Sendable {
    let level: Reading.Level
    let plan: ReadingPlan
    let talk: ReadingTalk
    /// Only these files changed since the last time. Nil for a first reading.
    let changed: [String]?
    let deleted: [String]

    init(_ graph: Graph, root: URL, old: ReadingRecord?, level: Reading.Level = .map) {
        let source = projectSource(root), plan = ReadingPlan(graph, source: source)
        let changes = old.map { plan.changes(since: $0.hashes) }
        // When most of it is new, the old story does not help.
        let update = changes.flatMap { $0.changed.count * 2 <= plan.files.count ? $0 : nil }
        (self.level, self.plan, changed, deleted) = (level, plan, update?.changed, update?.deleted ?? [])
        talk = ReadingTalk(plan, old: update == nil ? nil : old.map { ($0.reading, $0.hashes) }, source: source)
    }

    /// Nothing changed since the last time.
    var isUpToDate: Bool { changed?.isEmpty == true && deleted.isEmpty }
    /// What the first request sends, exactly.
    var text: String { ReadingPlan.instructions + "\n\n" + talk.text }
}

/// Sends `offer`, and the files Claude asks for while they fit its budget. Call it only when the person has seen it and said yes.
func read(_ offer: ReadingOffer, cache: ReadingCache, claude: Claude = Claude(timeout: .seconds(1200)), progress: @Sendable (String) async -> Void) async throws {
    let start = ContinuousClock.now
    var talk = offer.talk, requests = 0, sentCharacters = 0, tokens: (into: Int, out: Int)?
    await progress(offer.changed == nil ? "Claude is reading the map." : "Claude is reading what changed.")
    while true {
        let report = try await claude.report(to: talk.text, instructions: ReadingPlan.instructions)
        requests += 1
        sentCharacters += talk.text.count + ReadingPlan.instructions.count
        if let usage = report.usage {
            let into = (usage.input_tokens ?? 0) + (usage.cache_creation_input_tokens ?? 0) + (usage.cache_read_input_tokens ?? 0)
            tokens = ((tokens?.into ?? 0) + into, (tokens?.out ?? 0) + (usage.output_tokens ?? 0))
        }
        let before = talk.sent.count
        guard case .done(let reading) = try talk.take(report.result ?? "") else {
            let count = talk.sent.count - before
            await progress(count > 0 ? "Claude asked for \(count) file\(count == 1 ? "" : "s") and is reading \(count == 1 ? "it" : "them")." : "Claude is writing the map.")
            continue
        }
        let time = (ContinuousClock.now - start).components
        return try cache.write(ReadingRecord(level: offer.level, date: .now, seconds: Double(time.seconds), hashes: offer.plan.hashes, sent: talk.sent, characters: talk.characters,
                                             sentCharacters: sentCharacters, requests: requests, tokensIn: tokens?.into, tokensOut: tokens?.out, isUpdate: offer.changed != nil, reading: reading))
    }
}

extension Reading.Level: ExpressibleByArgument {}

struct Read: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Let Claude read the code and draw the map. ArchLens checks every link.",
        discussion: "Shows what would be sent to Anthropic and asks first. Level 1 sends ArchLens's map and the files Claude asks for, up to a limit. Uses the claude command and your Claude plan.")

    @OptionGroup var project: ProjectOptions

    @Option(help: "How much Claude reads. 1: the map, and the files it needs. 2 and 3 are coming.")
    var level = Reading.Level.map

    @Flag(help: "Show what would be sent, and send nothing.")
    var dryRun = false

    @Option(help: "Also write the exact text of the first request to this file.")
    var out: String?

    func validate() throws {
        guard level.isReady else { throw ValidationError("Level \(level.rawValue) is coming. Use --level 1.") }
    }

    func run() async throws {
        let cache = ReadingCache(root: project.root), graph = try await project.scan(), offer = ReadingOffer(graph, root: project.root, old: cache.read(), level: level), plan = offer.plan
        guard !offer.isUpToDate else { return print("Nothing changed since Claude read it. There is nothing to send.") }
        if let changed = offer.changed { print("Only what changed (\(changed.count + offer.deleted.count)):\n" + (changed + offer.deleted).map { "  \($0)" }.joined(separator: "\n")) }
        print("""
            First: \(offer.text.count.formatted()) characters, \(offer.changed == nil ? "ArchLens's map of \(plan.files.count.formatted()) files, without their code" : "the last result and the code of the changed files").
            Then: the files Claude asks for, at most \((plan.budget - offer.talk.characters).formatted()) characters of the \(plan.characters.formatted()) in this project.
            At most \(ReadingTalk.mostRequests) requests. Each one sends everything before it again.
            """)
        if !plan.leftOut.isEmpty { print("Never sent, their names say they hold secrets (\(plan.leftOut.count)):\n" + plan.leftOut.map { "  \($0)" }.joined(separator: "\n")) }
        if let out {
            try Data(offer.text.utf8).write(to: URL(fileURLWithPath: out), options: .atomic)
            print("The exact text: \(out)")
        }
        guard !dryRun else { return print("Nothing was sent.") }
        guard Claude.isInstalled else { throw Problem("The claude command was not found. Install Claude Code and run claude once to sign in.") }
        print("\nThis goes to Anthropic and counts toward your Claude plan. Send it? [y/N] ", terminator: "")
        fflush(stdout)
        guard ["y", "yes"].contains(readLine()?.trimmingCharacters(in: .whitespaces).lowercased()) else { return print("Nothing was sent.") }
        try await read(offer, cache: cache) { text in
            print(text)
            fflush(stdout)
        }
        guard let record = cache.read() else { throw Problem("The result could not be kept.") }
        let result = Comparison(record.reading, graph: graph, source: projectSource(project.root)), steps = result.flows.joined()
        print("""

            Done in \(Int(record.seconds)) seconds, \(record.requests) requests.
            \(result.matched) of \(result.links.count) links match, \(steps.count { $0.verdict == .match }) of \(steps.count) steps.
            Code sent: \(record.characters.formatted()) characters in \(record.sent.count) files. Everything together: \(record.sentCharacters.formatted()) characters.
            """ + (record.tokensIn.map { "\nTokens: \($0.formatted()) in, \((record.tokensOut ?? 0).formatted()) out." } ?? ""))
        for file in record.sent { print("  \(file)") }
        print("archlens serve shows it: choose “Claude reads the code” on the left.")
    }
}
