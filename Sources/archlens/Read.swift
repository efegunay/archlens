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

    /// The notes of levels 2 and 3, also when it was stopped halfway.
    let notesFile: URL
    let level: Reading.Level

    /// Level 2 and 3 share the notes, and what the person left out.
    static func other(of cache: ReadingCache) -> ReadingCache { ReadingCache(folder: cache.file.deletingLastPathComponent(), level: cache.level == .team ? .alone : .team) }
    init(root: URL, level: Reading.Level = .map, in directory: URL = .cachesDirectory.appending(path: "ArchLens")) {
        self.init(folder: DescriptionCache(root: root, in: directory).file.deletingLastPathComponent(), level: level)
    }
    private init(folder: URL, level: Reading.Level) {
        self.level = level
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

/// What level 2 or 3 would send, to look at before saying yes. ArchLens's links stay out: the graph only gives the list of files, and for a team who reads which.
struct AloneOffer: Sendable {
    /// Claudes at the same time, for a team.
    static let helpers = 5

    let level: Reading.Level
    let plan: ReadingPlan
    let notes: Notes
    /// One for level 2.
    let pieces: [Notes.Piece]
    let helpers: Int
    let skipping: [String]
    let hasResult: Bool
    /// The result is about exactly this code.
    let isUpToDate: Bool

    /// `skipping`: nil leaves out the same as the last time. `fresh` reads files again that have notes.
    init(_ graph: Graph, root: URL, cache: ReadingCache, skipping: [String]? = nil, helpers: Int = Self.helpers, fresh: Bool = false) {
        let source = projectSource(root), old = cache.read()
        level = cache.level
        self.skipping = skipping ?? old?.skipped ?? ReadingCache.other(of: cache).read()?.skipped ?? []
        plan = ReadingPlan(graph, withMap: false, skipping: self.skipping, source: source)
        notes = Notes(files: plan.files, hashes: plan.hashes, known: fresh ? [:] : cache.notes(), source: source)
        pieces = level == .team ? Self.split(graph, notes) : [Notes.Piece(name: "", files: notes.files.keys.sorted())]
        self.helpers = level == .team ? helpers : 1
        hasResult = old != nil
        isUpToDate = !fresh && old?.hashes == plan.hashes
    }

    /// The same with other pieces.
    init(_ offer: AloneOffer, pieces: [Notes.Piece]) {
        (level, plan, notes, self.pieces, helpers, skipping, hasResult, isUpToDate) = (offer.level, offer.plan, offer.notes, pieces, offer.helpers, offer.skipping, offer.hasResult, offer.isUpToDate)
    }

    /// By ArchLens's parts: a file belongs to the part with most of its lines.
    static func split(_ graph: Graph, _ notes: Notes) -> [Notes.Piece] {
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) }), plain = Plain(graph)
        let apps = Dictionary(plain.apps.map { ($0.id, $0.name) }) { first, _ in first }
        var lines: [String: [Int: Int]] = [:]
        for (index, part) in plain.parts.enumerated() {
            for node in part.types.compactMap({ nodes[$0] }) { lines[node.path, default: [:]][index, default: 0] += (node.lineRange.map { $0.end - $0.start } ?? 0) + 1 }
        }
        let partOf = lines.mapValues { $0.max { ($0.value, $1.key) < ($1.value, $0.key) }!.key }, files = Dictionary(grouping: partOf.keys, by: { partOf[$0]! })
        return notes.pieces(plain.parts.enumerated().map { index, part in ((part.app.flatMap { apps[$0] } ?? "Shared") + ": " + part.name, files[index] ?? []) })
    }

    var estimate: Notes.Estimate { notes.estimate(pieces, helpers: helpers) }
    /// The first request, exactly.
    var text: String { pieces.lazy.compactMap { notes.batches(of: $0).first }.first.map { Notes.instructions + "\n\n" + notes.request($0).text } ?? Notes.storyInstructions + "\n\n" + notes.story() }
}

/// Where a reading is.
struct ReadingProgress: Encodable, Sendable {
    /// One Claude of a team.
    struct Piece: Encodable, Sendable {
        enum State: String, Encodable { case waiting, reading, done, failed }
        var name: String
        var files: Int
        /// Files with notes.
        var read: Int
        /// Uses of other files that it wrote down.
        var links = 0
        var state = State.waiting
        /// The first file of what it reads now.
        var now: String?
    }
    var running = false
    var level = Reading.Level.map
    var text = ""
    /// Requests that are done, of `total`. Zero when nobody knows how many there will be.
    var done = 0
    var total = 0
    /// Only for a team.
    var pieces: [Piece]?
    /// When it should be ready, in seconds since 1970.
    var ends: Double?
    var problem: String?
}

/// What the Claudes of one reading share.
private actor Reader {
    let offer: AloneOffer, cache: ReadingCache, claude: Claude, show: @Sendable (ReadingProgress) async -> Void
    private(set) var notes: Notes
    private(set) var progress: ReadingProgress
    private(set) var requests = 0, sentCharacters = 0, codeCharacters = 0, sent: [String] = [], tokens: (into: Int, out: Int)?, cost: Double?
    private(set) var problem: (any Error)?
    /// The plan is used up, or the notes cannot be kept: another request would be wasted.
    private(set) var isOver = false

    init(_ offer: AloneOffer, cache: ReadingCache, claude: Claude, show: @escaping @Sendable (ReadingProgress) async -> Void) {
        (self.offer, self.cache, self.claude, self.show, notes) = (offer, cache, claude, show, offer.notes)
        let estimate = offer.estimate
        progress = ReadingProgress(running: true, level: offer.level, total: estimate.requests, ends: Date.now.timeIntervalSince1970 + Double(estimate.seconds))
        if offer.level == .team {
            progress.pieces = offer.pieces.map { piece in
                let left = offer.notes.batches(of: piece).joined().count
                return ReadingProgress.Piece(name: piece.name, files: piece.files.count, read: piece.files.count - left, links: Self.links(piece, offer.notes), state: left == 0 ? .done : .waiting)
            }
        }
    }
    private static func links(_ piece: Notes.Piece, _ notes: Notes) -> Int { piece.files.reduce(0) { $0 + (notes.known[$1]?.uses.count ?? 0) } }

    func ask(_ text: String, _ instructions: String) async throws -> String {
        try Task.checkCancellation()
        let report = try await claude.report(to: text, instructions: instructions)
        requests += 1
        sentCharacters += text.count + instructions.count
        if let usage = report.usage { tokens = ((tokens?.into ?? 0) + usage.into, (tokens?.out ?? 0) + (usage.output_tokens ?? 0)) }
        if let more = report.total_cost_usd { cost = (cost ?? 0) + more }
        return report.result ?? ""
    }
    func sentCode(_ request: Notes.Request) {
        sent += request.hashes.keys.filter { !sent.contains($0) }.sorted()
        codeCharacters += request.characters
    }
    func keep(_ written: [String: FileNote]) throws {
        notes.add(written)
        do { try cache.add(written) } catch { isOver = true; throw error }
    }
    func say(_ text: String, done: Int? = nil) async {
        progress.text = text
        if let done { progress.done = done }
        await show(progress)
    }
    func begin(_ index: Int, _ batch: [String]) async {
        progress.pieces?[index].state = .reading
        progress.pieces?[index].now = batch[0]
        if let count = progress.pieces?.count(where: { $0.state == .reading }) { progress.text = count == 1 ? "One Claude is reading" : "\(count) Claudes are reading" }
        await show(progress)
    }
    func end(_ index: Int, isLast: Bool) async {
        let piece = offer.pieces[index]
        progress.done += 1
        progress.pieces?[index].read = piece.files.count { notes.known[$0] != nil }
        progress.pieces?[index].links = Self.links(piece, notes)
        if isLast { progress.pieces?[index].state = .done; progress.pieces?[index].now = nil }
        await show(progress)
    }
    func fail(_ index: Int, _ error: any Error) async {
        if problem == nil { problem = error }
        if Claude.isLimit(error.localizedDescription) { isOver = true }
        progress.pieces?[index].state = .failed
        await show(progress)
    }
}

/// Claude reads all code, piece by piece: alone, or as a team with some pieces at the same time. Then one Claude tells the project from the notes.
/// Keeps the notes of each request as they arrive, so a problem or a stop loses only the running ones. Call it only when the person has seen `offer` and said yes.
func readAlone(_ offer: AloneOffer, cache: ReadingCache, claude: Claude = Claude(timeout: .seconds(1200)), progress: @escaping @Sendable (ReadingProgress) async -> Void) async throws {
    let start = ContinuousClock.now, reader = Reader(offer, cache: cache, claude: claude, show: progress), unread = offer.notes.unread.count

    @Sendable func read(_ index: Int) async {
        // Its own copy: it knows its own notes, and the ones from before.
        var notes = offer.notes
        let batches = notes.batches(of: offer.pieces[index])
        do {
            for (number, batch) in batches.enumerated() {
                guard await !reader.isOver else { return }
                let folder = batch[0].contains("/") ? (batch[0] as NSString).deletingLastPathComponent : "the first folder"
                if offer.level == .alone { await reader.say("Reading part \(number + 1) of \(batches.count): \(folder)") }
                await reader.begin(index, batch)
                var left = batch, problem: String?
                for attempt in 0...1 {
                    let request = notes.request(left, problem: problem)
                    guard !request.hashes.isEmpty else { break }
                    let answer = try await reader.ask(request.text, Notes.instructions)
                    await reader.sentCode(request)
                    do {
                        left = try notes.take(answer, for: request)
                        try await reader.keep(notes.known.filter { request.hashes[$0.key] != nil })
                        guard !left.isEmpty else { break }
                        problem = "There are no usable notes for \(left.count) files."
                    } catch let error as Reading.Invalid { problem = error.localizedDescription }
                    if attempt == 1 { throw Problem("Claude’s notes about \(folder) could not be used: \(problem ?? "")") }
                }
                await reader.end(index, isLast: number == batches.count - 1)
            }
        } catch { await reader.fail(index, error) }
    }

    do {
        // The largest first. A problem in one piece does not stop the others.
        var waiting = offer.pieces.indices.filter { !offer.notes.batches(of: offer.pieces[$0]).isEmpty }.sorted { offer.notes.batches(of: offer.pieces[$0]).count > offer.notes.batches(of: offer.pieces[$1]).count }[...]
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<offer.helpers { if let index = waiting.popFirst() { group.addTask { await read(index) } } }
            while await group.next() != nil { if !Task.isCancelled, await !reader.isOver, let index = waiting.popFirst() { group.addTask { await read(index) } } }
        }
        try Task.checkCancellation()
        if let problem = await reader.problem { throw problem }

        await reader.say("Putting the notes together", done: offer.estimate.requests - 1)
        let notes = await reader.notes
        var problem: String?, reading: Reading?
        for attempt in 0...1 where reading == nil {
            do { reading = try Reading(answer: try await reader.ask(notes.story(problem: problem), Notes.storyInstructions)) } catch let error as Reading.Invalid {
                problem = error.localizedDescription
                if attempt == 1 { throw Problem("Claude’s answer could not be used: \(error.localizedDescription)") }
            }
        }
        // What was really read: a file can change while Claude reads the others.
        let hashes = offer.plan.hashes.merging(notes.known.compactMapValues(\.hash)) { $1 }, tokens = await reader.tokens
        try cache.write(ReadingRecord(level: offer.level, date: .now, seconds: Double((ContinuousClock.now - start).components.seconds), hashes: hashes, sent: await reader.sent, characters: await reader.codeCharacters,
                                      sentCharacters: await reader.sentCharacters, requests: await reader.requests, tokensIn: tokens?.into, tokensOut: tokens?.out, cost: await reader.cost, skipped: offer.skipping,
                                      isUpdate: offer.hasResult && unread * 2 <= offer.plan.files.count, reading: reading!))
    } catch {
        let notes = await reader.notes, all = notes.files.values.count { $0 > 0 }, kept = all - notes.unread.count
        let why = error is CancellationError ? "Stopped." : Claude.isLimit(error.localizedDescription) ? "Your Claude plan’s limit is reached. \(error.localizedDescription)" : error.localizedDescription
        throw Problem(why + (kept > 0 ? " The notes about \(kept) of \(all) files are kept: start again to go on from there." : ""))
    }
}

extension Reading.Level: ExpressibleByArgument {}

struct Read: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Let Claude read the code and draw the map. ArchLens checks every link.",
        discussion: "Shows what would be sent to Anthropic and asks first. Level 1 sends ArchLens's map and the files Claude asks for, up to a limit. Level 2 sends all code in pieces, without the map. Level 3 does that with several Claudes at the same time. Uses the claude command and your Claude plan.")

    @OptionGroup var project: ProjectOptions

    @Option(help: "How much Claude reads. 1: the map, and the files it needs. 2: all code, without the map. 3: the same with a team, faster.")
    var level = Reading.Level.map

    @Option(help: ArgumentHelp("Levels 2 and 3: do not send this file, or this folder with a slash at the end. Can be repeated.", valueName: "path"))
    var skip: [String] = []

    @Option(help: "Level 3: how many Claudes read at the same time, 1 to 8.")
    var helpers = AloneOffer.helpers

    @Flag(help: "Levels 2 and 3: read every file again, also the ones Claude has notes about.")
    var fresh = false

    @Flag(help: "Show what would be sent, and send nothing.")
    var dryRun = false

    @Option(help: "Also write the exact text of the first request to this file.")
    var out: String?

    func validate() throws {
        guard skip.isEmpty && !fresh || level != .map else { throw ValidationError("--skip and --fresh are for levels 2 and 3.") }
        guard (1...8).contains(helpers) else { throw ValidationError("--helpers goes from 1 to 8.") }
    }

    func run() async throws {
        let cache = ReadingCache(root: project.root, level: level), graph = try await project.scan()
        if level != .map { return try await runAlone(cache, graph) }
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
        let offer = AloneOffer(graph, root: project.root, cache: cache, skipping: skip.isEmpty ? nil : skip, helpers: helpers, fresh: fresh), estimate = offer.estimate, batches = offer.pieces.flatMap { offer.notes.batches(of: $0) }
        guard !offer.isUpToDate else { return print("Nothing changed since Claude read it. There is nothing to send.") }
        if level == .team { print("\(offer.pieces.count) pieces, \(min(helpers, offer.pieces.count)) at the same time:\n" + offer.pieces.map { "  \($0.name), \($0.files.count) files" }.joined(separator: "\n")) }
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
            print(step.text + (step.total > 0 ? " (\(step.done) of \(step.total) requests done)" : ""))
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
