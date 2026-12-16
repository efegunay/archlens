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
    /// What it would have cost through the API, in dollars, as the command says.
    var cost: Double?
    /// Files and folders that the person left out. Only level 2.
    var skipped: [String]?
    /// Only the files that changed were read again.
    var isUpdate: Bool
    var reading: Reading
}

struct ReadingCache: Sendable {
    let file: URL

    /// The notes of level 2, also when it was stopped halfway.
    let notesFile: URL

    init(root: URL, level: Reading.Level = .map, in directory: URL = .cachesDirectory.appending(path: "ArchLens")) {
        let folder = DescriptionCache(root: root, in: directory).file.deletingLastPathComponent()
        file = folder.appending(path: level == .map ? "reading.json" : "reading-\(level.rawValue).json")
        notesFile = folder.appending(path: "notes.json")
    }

    private struct NoteBook: Codable { var version = Notes.version, notes: [String: FileNote] }
    /// By path. Empty when there are none, or they were made in another way.
    func notes() -> [String: FileNote] {
        (try? JSONDecoder().decode(NoteBook.self, from: Data(contentsOf: notesFile))).flatMap { $0.version == Notes.version ? $0.notes : nil } ?? [:]
    }
    /// Notes of other files stay, such as the ones left out this time.
    func add(_ notes: [String: FileNote]) throws {
        try FileManager.default.createDirectory(at: notesFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(NoteBook(notes: self.notes().merging(notes) { $1 })).write(to: notesFile, options: .atomic)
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
    var talk = offer.talk, requests = 0, sentCharacters = 0, tokens: (into: Int, out: Int)?, cost: Double?
    await progress(offer.changed == nil ? "Claude is reading the map." : "Claude is reading what changed.")
    while true {
        let report = try await claude.report(to: talk.text, instructions: ReadingPlan.instructions)
        requests += 1
        sentCharacters += talk.text.count + ReadingPlan.instructions.count
        if let usage = report.usage {
            tokens = ((tokens?.into ?? 0) + usage.into, (tokens?.out ?? 0) + (usage.output_tokens ?? 0))
        }
        if let more = report.total_cost_usd { cost = (cost ?? 0) + more }
        let before = talk.sent.count
        guard case .done(let reading) = try talk.take(report.result ?? "") else {
            let count = talk.sent.count - before
            await progress(count > 0 ? "Claude asked for \(count) file\(count == 1 ? "" : "s") and is reading \(count == 1 ? "it" : "them")." : "Claude is writing the map.")
            continue
        }
        let time = (ContinuousClock.now - start).components
        return try cache.write(ReadingRecord(level: offer.level, date: .now, seconds: Double(time.seconds), hashes: offer.plan.hashes, sent: talk.sent, characters: talk.characters,
                                             sentCharacters: sentCharacters, requests: requests, tokensIn: tokens?.into, tokensOut: tokens?.out, cost: cost, isUpdate: offer.changed != nil, reading: reading))
    }
}

/// What level 2 would send, to look at before saying yes. ArchLens's links stay out: from the graph only the list of files is used.
struct AloneOffer: Sendable {
    let plan: ReadingPlan
    let notes: Notes
    let skipping: [String]
    let hasResult: Bool
    /// The result is about exactly this code.
    let isUpToDate: Bool

    /// `skipping`: nil leaves out the same as the last time.
    init(_ graph: Graph, root: URL, cache: ReadingCache, skipping: [String]? = nil) {
        let source = projectSource(root), old = cache.read()
        self.skipping = skipping ?? old?.skipped ?? []
        plan = ReadingPlan(graph, withMap: false, skipping: self.skipping, source: source)
        notes = Notes(files: plan.files, hashes: plan.hashes, known: cache.notes(), source: source)
        hasResult = old != nil
        isUpToDate = old?.hashes == plan.hashes
    }

    /// The first request, exactly.
    var text: String { notes.batches.first.map { Notes.instructions + "\n\n" + notes.request($0).text } ?? Notes.storyInstructions + "\n\n" + notes.story() }
}

/// Where a reading is.
struct ReadingProgress: Encodable, Sendable {
    var running = false
    var level = Reading.Level.map
    var text = ""
    /// Requests that are done, of `total`. Zero when nobody knows how many there will be.
    var done = 0
    var total = 0
    var problem: String?
}

/// One Claude reads all code, batch by batch, then tells the project from its notes. Keeps the notes of each batch as it arrives,
/// so a problem or a stop loses only the running request. Call it only when the person has seen `offer` and said yes.
func readAlone(_ offer: AloneOffer, cache: ReadingCache, claude: Claude = Claude(timeout: .seconds(1200)), progress: @Sendable (ReadingProgress) async -> Void) async throws {
    let start = ContinuousClock.now, batches = offer.notes.batches, isUpdate = offer.hasResult && batches.joined().count * 2 <= offer.plan.files.count
    var notes = offer.notes, requests = 0, sentCharacters = 0, codeCharacters = 0, sent: [String] = [], tokens: (into: Int, out: Int)?, cost: Double?

    func ask(_ text: String, _ instructions: String) async throws -> String {
        try Task.checkCancellation()
        let report = try await claude.report(to: text, instructions: instructions)
        requests += 1
        sentCharacters += text.count + instructions.count
        if let usage = report.usage { tokens = ((tokens?.into ?? 0) + usage.into, (tokens?.out ?? 0) + (usage.output_tokens ?? 0)) }
        if let more = report.total_cost_usd { cost = (cost ?? 0) + more }
        return report.result ?? ""
    }
    func show(_ text: String, _ done: Int) async { await progress(ReadingProgress(running: true, level: .alone, text: text, done: done, total: batches.count + 1)) }
    do {
        for (index, batch) in batches.enumerated() {
            let folder = batch[0].contains("/") ? (batch[0] as NSString).deletingLastPathComponent : "the first folder"
            await show("Reading part \(index + 1) of \(batches.count): \(folder)", index)
            var left = batch, problem: String?
            for attempt in 0...1 {
                let request = notes.request(left, problem: problem)
                guard !request.hashes.isEmpty else { break }
                let answer = try await ask(request.text, Notes.instructions)
                sent += request.hashes.keys.filter { !sent.contains($0) }.sorted()
                codeCharacters += request.characters
                do {
                    left = try notes.take(answer, for: request)
                    try cache.add(notes.known)
                    guard !left.isEmpty else { break }
                    problem = "There are no usable notes for \(left.count) files."
                } catch let error as Reading.Invalid { problem = error.localizedDescription }
                if attempt == 1 { throw Problem("Claude’s notes about \(folder) could not be used: \(problem ?? "")") }
            }
        }
        await show("Putting the notes together", batches.count)
        var problem: String?, reading: Reading?
        for attempt in 0...1 where reading == nil {
            do { reading = try Reading(answer: try await ask(notes.story(problem: problem), Notes.storyInstructions)) } catch let error as Reading.Invalid {
                problem = error.localizedDescription
                if attempt == 1 { throw Problem("Claude’s answer could not be used: \(error.localizedDescription)") }
            }
        }
        // What was really read: a file can change while Claude reads the others.
        let hashes = offer.plan.hashes.merging(notes.known.compactMapValues(\.hash)) { $1 }
        try cache.write(ReadingRecord(level: .alone, date: .now, seconds: Double((ContinuousClock.now - start).components.seconds), hashes: hashes, sent: sent, characters: codeCharacters,
                                      sentCharacters: sentCharacters, requests: requests, tokensIn: tokens?.into, tokensOut: tokens?.out, cost: cost, skipped: offer.skipping, isUpdate: isUpdate, reading: reading!))
    } catch {
        let all = notes.files.values.count { $0 > 0 }, kept = all - notes.unread.count
        let why = error is CancellationError ? "Stopped." : Claude.isLimit(error.localizedDescription) ? "Your Claude plan’s limit is reached. \(error.localizedDescription)" : error.localizedDescription
        throw Problem(why + (kept > 0 ? " The notes about \(kept) of \(all) files are kept: start again to go on from there." : ""))
    }
}

extension Reading.Level: ExpressibleByArgument {}

struct Read: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Let Claude read the code and draw the map. ArchLens checks every link.",
        discussion: "Shows what would be sent to Anthropic and asks first. Level 1 sends ArchLens's map and the files Claude asks for, up to a limit. Level 2 sends all code in pieces, without the map. Uses the claude command and your Claude plan.")

    @OptionGroup var project: ProjectOptions

    @Option(help: "How much Claude reads. 1: the map, and the files it needs. 2: all code, without the map. 3 is coming.")
    var level = Reading.Level.map

    @Option(help: ArgumentHelp("Level 2: do not send this file, or this folder with a slash at the end. Can be repeated.", valueName: "path"))
    var skip: [String] = []

    @Flag(help: "Show what would be sent, and send nothing.")
    var dryRun = false

    @Option(help: "Also write the exact text of the first request to this file.")
    var out: String?

    func validate() throws {
        guard level.isReady else { throw ValidationError("Level \(level.rawValue) is coming. Use --level 1 or 2.") }
        guard skip.isEmpty || level == .alone else { throw ValidationError("--skip is for level 2.") }
    }

    func run() async throws {
        let cache = ReadingCache(root: project.root, level: level), graph = try await project.scan()
        if level == .alone { return try await runAlone(cache, graph) }
        let offer = ReadingOffer(graph, root: project.root, old: cache.read(), level: level), plan = offer.plan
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
        guard try isAllowed() else { return print("Nothing was sent.") }
        try await read(offer, cache: cache) { text in
            print(text)
            fflush(stdout)
        }
        try show(cache, graph)
    }

    private func isAllowed() throws -> Bool {
        guard !dryRun else { return false }
        guard Claude.isInstalled else { throw Problem("The claude command was not found. Install Claude Code and run claude once to sign in.") }
        print("\nThis goes to Anthropic and counts toward your Claude plan. Send it? [y/N] ", terminator: "")
        fflush(stdout)
        return ["y", "yes"].contains(readLine()?.trimmingCharacters(in: .whitespaces).lowercased())
    }

    private func runAlone(_ cache: ReadingCache, _ graph: Graph) async throws {
        let offer = AloneOffer(graph, root: project.root, cache: cache, skipping: skip.isEmpty ? nil : skip), estimate = offer.notes.estimate, batches = offer.notes.batches
        guard !offer.isUpToDate else { return print("Nothing changed since Claude read it. There is nothing to send.") }
        for (index, batch) in batches.enumerated() { print("Part \(index + 1) of \(batches.count):\n" + batch.map { "  \($0)" }.joined(separator: "\n")) }
        print("""
            \(batches.joined().count) of \(offer.plan.files.count) files are sent, \(estimate.characters.formatted()) characters of code, in \(estimate.requests) requests. ArchLens's links are not sent.
            Roughly \(max(1, estimate.seconds / 60)) minutes, \(estimate.tokensIn.formatted()) tokens to send and \(estimate.tokensOut.formatted()) for the answers.
            """)
        for (why, paths) in [("Never sent, their names say they hold secrets", offer.plan.leftOut), ("Too long to send", offer.notes.tooLarge), ("Left out by you", offer.plan.skipped)] where !paths.isEmpty {
            print("\(why) (\(paths.count)):\n" + paths.map { "  \($0)" }.joined(separator: "\n"))
        }
        if let out {
            try Data(offer.text.utf8).write(to: URL(fileURLWithPath: out), options: .atomic)
            print("The exact text of the first request: \(out)")
        }
        guard try isAllowed() else { return print("Nothing was sent.") }
        try await readAlone(offer, cache: cache) { step in
            print(step.text)
            fflush(stdout)
        }
        try show(cache, graph)
    }

    private func show(_ cache: ReadingCache, _ graph: Graph) throws {
        guard let record = cache.read() else { throw Problem("The result could not be kept.") }
        let result = Comparison(record.reading, graph: graph, source: projectSource(project.root)), steps = result.flows.joined()
        print("""

            Done in \(Int(record.seconds)) seconds, \(record.requests) requests.
            \(result.matched) of \(result.links.count) links match, \(steps.count { $0.verdict == .match }) of \(steps.count) steps.
            Code sent: \(record.characters.formatted()) characters in \(record.sent.count) files. Everything together: \(record.sentCharacters.formatted()) characters.
            """ + (record.tokensIn.map { "\nTokens: \($0.formatted()) in, \((record.tokensOut ?? 0).formatted()) out." } ?? "")
            + (record.cost.map { "\nThrough the API this would cost $\(String(format: "%.2f", $0))." } ?? ""))
        for file in record.sent { print("  \(file)") }
        print("archlens serve shows it: choose “Claude reads the code” on the left.")
    }
}
