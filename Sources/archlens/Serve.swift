import ArchLensCore
import ArgumentParser
import Foundation
import Network

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Open a Swift or Python project's map in the browser.",
        discussion: "Only this Mac can reach the map. Reloading the page scans the project again.")

    @OptionGroup var project: ProjectOptions
    @OptionGroup var changes: ChangeOptions

    @Option(help: "The port on 127.0.0.1.")
    var port: UInt16 = 4170

    @Flag(help: "Print the address without opening the browser.")
    var noOpen = false

    @Flag(help: "Build a copy of the project in the background after each edit, so that links stay exact. Runs the project's build scripts: only for projects you trust.")
    var freshIndex = false

    func validate() throws {
        if freshIndex, project.indexStore != nil { throw ValidationError("Use --fresh-index or --index-store, not both.") }
    }

    func run() async throws {
        let language = try await project.scan().metadata.language    // A wrong path or index fails here, not in the browser.
        if changes.since != nil { _ = try changes.base(in: Git(root: project.root)) }
        let project = project, changes = changes
        let shown = Shown(), drawing = Drawing(), cache = DescriptionCache(root: project.root), readings = Reading.Level.allCases.map { ReadingCache(root: project.root, level: $0) }
        // With an index of the person's own choice, the copy would not be used. Python has no build.
        let fresh = project.indexStore == nil && language == "swift" ? FreshIndex(project) : nil
        let server = MapServer(port: port, map: { since in
            let git = Git(root: project.root)
            var changes = changes
            if let since { (changes.since, changes.workingTree) = (since, false) }
            let graph = try await project.scan()
            // Without a repository the rest of the map still works; the page says why changes are missing.
            let found = Result { [changes] in
                let impact = try changes.impact(on: graph, project: project)
                return (impact, try SummaryRequest(impact, graph: graph, git: git))
            }
            let (impact, request) = (try? found.get()) ?? (nil, nil)
            let diffs = impact.flatMap { try? git.diffs(of: Set($0.changeSet.changes.map(\.path)), since: $0.changeSet.base, matching: graph.metadata.sourcePatterns) } ?? [:]
            await shown.set(graph, changes: impact?.changeSet, diffs: diffs)
            let readme = ["README.md", "Readme.md", "readme.md"].lazy.compactMap { try? String(contentsOf: project.root.appending(path: $0), encoding: .utf8) }.first
            let plain = Plain(graph, readme: readme), plan = project.plan(graph, plain), written = cache.read()
            return try MapData(graph: graph, plain: plain, better: plan.better(written), undescribed: plan.changedFiles(written).count, tour: Tour(graph, plain: plain), impact: impact, impactError: found.failure?.localizedDescription,
                               lineCounts: diffs.mapValues(Git.lineCounts), request: request, requestID: await shown.set(request),
                               history: try? git.history(30),
                               uncommitted: (try? !git.changedFiles(since: "HEAD", matching: graph.metadata.sourcePatterns).isEmpty) ?? false, pictures: .read(project.root), ides: IDE.installed(for: language),
                               reading: ReadingPage(graph, root: project.root, caches: readings)).json()
        }, summary: { id, language in
            guard let request = await shown.request(id), let instructions = request.instructions[language] else {
                throw Problem("The page was loaded again since. Reload it to see what would be sent now.")
            }
            return try await Claude().answer(to: request.text, instructions: instructions)
        }, flow: { id, tap in
            guard let graph = await shown.graph, let flow = Flow(from: id, tap: tap, in: graph, changes: await shown.changes) else {
                throw Problem("This is not in the project any more. Reload the page.")
            }
            return try JSONEncoder().encode(flow)
        }, open: { path, line, id in
            let file = try sourceFile(path, in: await shown.graph, root: project.root), installed = IDE.installed(for: language)
            guard let ide = id == nil ? installed.first : installed.first(where: { $0.id == id }) else { throw Problem("This IDE is not installed any more. Reload the page.") }
            try await ide.open(file, line: line, root: project.root)
        }, told: { id, tap, title, place in
            guard let graph = await shown.graph, let flow = Flow(from: id, tap: tap, in: graph) else { throw Problem("This is not in the project any more. Reload the page.") }
            guard let telling = Telling(flow, title: title, place: place, in: graph, source: { try? String(contentsOf: project.root.appending(path: $0), encoding: .utf8) }) else { return try JSONEncoder().encode(ToldAnswer()) }
            if let known = cache.read()[telling.key]?.answer.flatMap(telling.read) { return try JSONEncoder().encode(ToldAnswer(told: known)) }
            return try JSONEncoder().encode(ToldAnswer(id: await shown.offer(telling), text: Telling.instructions + "\n\n" + telling.text))
        }, tell: { id in
            guard let telling = await shown.accept(telling: id) else { throw Problem("The page is old. Reload it to see what would be sent now.") }
            let answer = try await Claude().answer(to: telling.text, instructions: Telling.instructions, model: "opus")
            guard let told = telling.read(answer) else { throw Problem("Claude’s answer could not be read. Try again.") }
            try cache.add([telling.key: Written(answer: answer)])
            return try JSONEncoder().encode(ToldAnswer(told: told))
        }, descriptions: { action, id, kinds in
            switch action {
            case "preview":
                // From the files as they are now, not as they were when the page loaded.
                let plan = project.plan(try await project.scan())
                return try JSONEncoder().encode(DescriptionOffer(id: await shown.offer(plan, cache: cache.read()), await shown.previews, leftOut: plan.leftOut))
            case "start":
                guard let (plan, requests) = await shown.accept(id, Set(kinds.compactMap(DescriptionRequest.Kind.init))) else {
                    throw Problem("This was already started, or the page is old. Reload it to see what would be sent now.")
                }
                Task {
                    let found: (any Error)?
                    do {
                        try await describe(requests, cache: cache, read: { plan.read($0, for: $1) }) { await shown.describing(done: $0) }
                        found = nil
                    } catch { found = error }
                    let written = cache.read()
                    await shown.described(plan.better(written), undescribed: plan.changedFiles(written).count, problem: found?.localizedDescription)
                }
                return try JSONEncoder().encode(await shown.progress)
            default:
                return try JSONEncoder().encode(await shown.progress)
            }
        }, reading: { action, id, level, skipped in
            switch action {
            case "preview" where level == 2 || level == 3:
                let cache = readings[level - 1], offer = AloneOffer(try await project.scan(), root: project.root, cache: cache, skipping: skipped)
                return try JSONEncoder().encode(AlonePreview(id: await shown.offer(offer.level) { try await readAlone(offer, cache: cache) { await shown.reading($0) } }, offer))
            case "preview":
                let offer = ReadingOffer(try await project.scan(), root: project.root, old: readings[0].read())
                return try JSONEncoder().encode(ReadingPreview(id: await shown.offer(.map) { try await read(offer, cache: readings[0]) { await shown.reading(ReadingProgress(running: true, text: $0)) } }, offer))
            case "start":
                guard await shown.startReading(id) else { throw Problem("This was already started, or the page is old. Reload it to see what would be sent now.") }
            case "stop": await shown.stopReading()
            default: break
            }
            return try JSONEncoder().encode(await shown.readingProgress)
        }, screens: { action, id, skipped in
            switch action {
            case "preview":
                let plan = ScreenPlan(try await project.scan(), root: project.root)
                return try JSONEncoder().encode(ScreenOffer(id: await drawing.offer(), plan, skipped: ScreenPictures.read(project.root).skipped))
            case "start":
                guard let maker = await drawing.accept(id, root: project.root) else {
                    throw Problem("This was already started, or the page is old. Reload it to see what would run now.")
                }
                Task {
                    let found: (any Error)?
                    do {
                        let plan = ScreenPlan(try await project.scan(), root: project.root, skipped: Set(skipped))
                        guard !plan.apps.isEmpty else { throw Problem("There is no screen left to draw.") }
                        _ = try await maker.make(plan, skipped: skipped)
                        found = nil
                    } catch { found = error }
                    await drawing.end(found?.localizedDescription, .read(project.root))
                }
            case "stop": await drawing.stop()
            default: break
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601     // As in the map.
            return try encoder.encode(await drawing.progress)
        }, picture: { name in
            // Only a picture that ArchLens made.
            guard ScreenPictures.read(project.root).pictures.values.contains(where: { $0.file == name }) else { return nil }
            return try? Data(contentsOf: ScreenPictures.directory(project.root).appending(path: name))
        }, code: { path in
            try Data(contentsOf: sourceFile(path, in: await shown.graph, root: project.root))
        }, diff: { path in
            guard let diff = await shown.diffs[path] else { throw Problem("The changes of \(path) could not be read. Reload the page.") }
            return Data(diff.utf8)
        }, index: { action in
            guard let fresh else { throw Problem(language == "swift" ? "Not available with --index-store." : "Only for Swift projects.") }
            switch action {
            case "on": try await fresh.start(remember: true)
            case "off": try await fresh.stop()
            default: break
            }
            return try JSONEncoder().encode(await fresh.status)
        })
        try await server.start()

        let address = "http://127.0.0.1:\(port)"
        print("\(address) (Control-C stops it)")
        fflush(stdout)
        if !noOpen { try Process.run(URL(filePath: "/usr/bin/open"), arguments: [address]) }
        if let fresh, freshIndex || fresh.isRemembered { try await fresh.start(remember: false) }
        while true { try await Task.sleep(for: .seconds(3600)) }
    }
}

/// What the last loaded page shows. Of the text for Claude, exactly that is sent, and only by its button.
/// The id is random, so another web page cannot ask for it.
private actor Shown {
    private(set) var graph: Graph?
    private(set) var changes: ChangeSet?
    /// Git's text for each changed file, from the same moment as the map.
    private(set) var diffs: [String: String] = [:]
    private var current: (id: String, request: SummaryRequest)?

    func set(_ graph: Graph, changes: ChangeSet?, diffs: [String: String]) { (self.graph, self.changes, self.diffs) = (graph, changes, diffs) }
    func set(_ request: SummaryRequest?) -> String? {
        current = request.map { (UUID().uuidString, $0) }
        return current?.id
    }
    func request(_ id: String) -> SummaryRequest? { current?.id == id ? current?.request : nil }

    // The same for descriptions: only what was looked at is sent, and only once.
    private var offered: (id: String, plan: DescriptionPlan)?
    private(set) var previews: [DescriptionPreview] = []
    private(set) var progress = DescriptionProgress()

    func offer(_ plan: DescriptionPlan, cache: [String: Written]) -> String {
        let id = UUID().uuidString
        (offered, previews) = ((id, plan), DescriptionRequest.Kind.allCases.map { DescriptionPreview(plan, $0, cache: cache) })
        return id
    }
    func accept(_ id: String?, _ kinds: Set<DescriptionRequest.Kind>) -> (DescriptionPlan, [DescriptionRequest])? {
        let requests = previews.filter { kinds.contains($0.kind) }.flatMap(\.requests)
        guard !progress.running, let offered, offered.id == id, !requests.isEmpty else { return nil }
        (self.offered, previews) = (nil, [])
        progress = DescriptionProgress(running: true, total: requests.count)
        return (offered.plan, requests)
    }
    // And for the stories of flows, one by one.
    private var tellings: [String: Telling] = [:]
    func offer(_ telling: Telling) -> String {
        let id = UUID().uuidString
        tellings[id] = telling
        return id
    }
    func accept(telling id: String) -> Telling? { tellings.removeValue(forKey: id) }

    // And for the code that Claude reads.
    private var offeredReading: (id: String, level: Reading.Level, run: @Sendable () async throws -> Void)?
    private var readingTask: Task<Void, Never>?
    private(set) var readingProgress = ReadingProgress()

    /// `run` sends exactly what the person looks at.
    func offer(_ level: Reading.Level, run: @escaping @Sendable () async throws -> Void) -> String {
        let id = UUID().uuidString
        offeredReading = (id, level, run)
        return id
    }
    func startReading(_ id: String?) -> Bool {
        guard !readingProgress.running, let offeredReading, offeredReading.id == id else { return false }
        self.offeredReading = nil
        readingProgress = ReadingProgress(running: true, level: offeredReading.level, text: "Starting…")
        readingTask = Task {
            do {
                try await offeredReading.run()
                endReading(nil)
            } catch { endReading(error is CancellationError ? "Stopped." : error.localizedDescription) }
        }
        return true
    }
    func stopReading() {
        guard readingProgress.running else { return }
        readingProgress.text = "Stopping…"
        readingTask?.cancel()
    }
    func reading(_ progress: ReadingProgress) { if readingTask?.isCancelled != true { readingProgress = progress } }
    private func endReading(_ problem: String?) { readingProgress = ReadingProgress(level: readingProgress.level, problem: problem) }

    func describing(done: Int) { progress.done = done }
    func described(_ better: Better, undescribed: Int, problem: String?) {
        progress = DescriptionProgress(running: false, done: progress.done, total: progress.total, problem: problem, better: better, undescribed: undescribed)
    }
}

/// The pictures being made. The id is random, so another web page cannot start it.
private actor Drawing {
    private var offered: String?
    private var maker: ScreenMaker?
    private(set) var progress = ScreenProgress()

    func offer() -> String {
        let id = UUID().uuidString
        offered = id
        return id
    }
    func accept(_ id: String?, root: URL) -> ScreenMaker? {
        guard !progress.running, let offered, offered == id else { return nil }
        self.offered = nil
        progress = ScreenProgress(running: true, text: "Reading the project…")
        let maker = ScreenMaker(root: root) { text in await self.show(text) }
        self.maker = maker
        return maker
    }
    func stop() async { await maker?.stop() }
    private func show(_ text: String) {
        if text.hasPrefix("problem ") { progress.problem = String(text.dropFirst(8)) } else { progress.text = text }
    }
    func end(_ problem: String?, _ pictures: ScreenPictures) {
        progress = ScreenProgress(problem: problem ?? progress.problem, pictures: pictures)
        maker = nil
    }
}

private struct ScreenProgress: Encodable {
    var running = false
    var text = ""
    var problem: String?
    /// When it stopped: what there is now.
    var pictures: ScreenPictures?
}

/// What the page shows before anything is copied, built or run.
private struct ScreenOffer: Encodable {
    struct App: Encodable { var name: String, screens: [String] }
    var id: String
    var apps: [App]
    var real: [String: String]
    var without: [String: String]
    var skipped: [String]

    init(id: String, _ plan: ScreenPlan, skipped: [String]) {
        (self.id, real, without, self.skipped) = (id, plan.real, plan.without, skipped)
        apps = plan.apps.map { App(name: $0.module, screens: $0.samples.map(\.node)) }
    }
}

private struct DescriptionProgress: Encodable {
    var running = false
    var done = 0
    var total = 0
    var problem: String?
    /// When it stopped: what there is now.
    var better: Better?
    var undescribed: Int?
}

/// What the page shows before Claude reads anything.
private struct ReadingPreview: Encodable {
    var id: String
    /// The first request, exactly.
    var text: String
    /// Characters of code that can follow it, when Claude asks for them.
    var budget: Int
    var requests = ReadingTalk.mostRequests
    var leftOut: [String]
    /// Nil for a first reading.
    var changed: [String]?
    var isUpToDate: Bool
    var hasClaude = Claude.isInstalled

    init(id: String, _ offer: ReadingOffer) {
        (self.id, text, leftOut, isUpToDate) = (id, offer.text, offer.plan.leftOut, offer.isUpToDate)
        (budget, changed) = (offer.plan.budget - offer.talk.characters, offer.changed.map { $0 + offer.deleted })
    }
}

/// The same for levels 2 and 3.
private struct AlonePreview: Encodable {
    struct File: Encodable {
        var path: String
        var characters: Int
        /// `send`, `known` when Claude has notes about it, `skipped` by the person, or `long`.
        var state: String
    }
    var id: String
    var text: String
    /// Every file that can be sent, also the ones left out by the person.
    var files: [File]
    var estimate: Notes.Estimate
    /// Who reads what, for a team.
    var pieces: [Piece]
    var helpers: Int
    struct Piece: Encodable { var name: String, files: Int, characters: Int }
    var leftOut: [String]
    var isUpToDate: Bool
    var hasClaude = Claude.isInstalled

    init(id: String, _ offer: AloneOffer) {
        (self.id, text, leftOut, isUpToDate, estimate) = (id, offer.text, offer.plan.leftOut, offer.isUpToDate, offer.estimate)
        helpers = min(offer.helpers, offer.pieces.count)
        pieces = offer.level == .team ? offer.pieces.map { piece in Piece(name: piece.name, files: piece.files.count, characters: piece.files.reduce(0) { $0 + (offer.plan.files[$1] ?? 0) }) } : []
        let unread = Set(offer.notes.unread), long = Set(offer.notes.tooLarge)
        files = (offer.plan.files.map { File(path: $0.key, characters: $0.value, state: long.contains($0.key) ? "long" : unread.contains($0.key) ? "send" : "known") }
            + offer.plan.skipped.map { File(path: $0, characters: 0, state: "skipped") }).sorted { $0.path < $1.path }
    }
}

/// Claude's maps with ArchLens's ticks, as the code is now, and how large a reading would be.
struct ReadingPage: Encodable {
    /// All code of the project without tests, and the part of it that level 1 can send.
    var characters: Int
    var budget: Int
    var files: Int
    /// Levels 2 and 3 from the start.
    var alone: Notes.Estimate
    var team: Notes.Estimate
    var levels: [Int: Result] = [:]

    struct Result: Encodable {
        var record: ReadingRecord
        var checks: Comparison
        /// Files that are different since Claude read them.
        var stale: Int
    }

    init(_ graph: Graph, root: URL, caches: [ReadingCache]) {
        let source = projectSource(root), plan = ReadingPlan(graph, withMap: false, source: source)
        (characters, budget, files) = (plan.characters, plan.budget, plan.files.count)
        let notes = Notes(files: plan.files, hashes: plan.hashes, known: [:], source: source)
        (alone, team) = (notes.estimate(), notes.estimate(AloneOffer.split(graph, notes), helpers: AloneOffer.helpers))
        for record in caches.compactMap({ $0.read() }) {
            let skipped = record.skipped ?? [], now = skipped.isEmpty ? plan : ReadingPlan(graph, withMap: false, skipping: skipped, source: source), changes = now.changes(since: record.hashes)
            levels[record.level.rawValue] = Result(record: record, checks: Comparison(record.reading, graph: graph, source: source), stale: changes.changed.count + changes.deleted.count)
        }
    }
}

/// What the page shows before anything is sent.
private struct DescriptionOffer: Encodable {
    struct Kind: Encodable { var kind: DescriptionRequest.Kind, files: [String], characters: Int, tokensToSend: Int, tokensToWrite: Int, requests: Int, text: String }
    var id: String
    var kinds: [Kind]
    var leftOut: [String]
    var hasClaude = Claude.isInstalled

    init(id: String, _ previews: [DescriptionPreview], leftOut: [String]) {
        (self.id, self.leftOut) = (id, leftOut)
        kinds = previews.map { Kind(kind: $0.kind, files: $0.files, characters: $0.characters, tokensToSend: $0.tokensToSend, tokensToWrite: $0.tokensToWrite, requests: $0.requests.count, text: $0.requests.isEmpty ? "" : $0.text) }
    }
}

/// The story of a flow when Claude wrote it before, else what would be sent for it. Neither for a flow that is too small.
private struct ToldAnswer: Encodable {
    var told: Told?
    var id: String?
    var text: String?
    var hasClaude = Claude.isInstalled
}

/// Where `path` is on this Mac. Only a file of the map: the page cannot open anything else.
func sourceFile(_ path: String, in graph: Graph?, root: URL) throws -> URL {
    guard graph?.nodes.contains(where: { $0.kind == .file && $0.path == path }) == true else {
        throw Problem("\(path) is not in the project any more. Reload the page.")
    }
    return root.appending(path: path)
}

/// Everything the page shows.
private struct MapData: Encodable {
    var graph: Graph
    var plain: Plain
    /// Claude's texts, when there are any. The page's switch chooses.
    var better: Better
    /// Files with code that Claude has not described.
    var undescribed: Int
    var tour: Tour
    var impact: Impact?
    var impactError: String?
    /// The lines added and removed in each changed file.
    var lineCounts: [String: [Int]]
    var request: SummaryRequest?
    var requestID: String?
    /// To choose what to compare with.
    var history: History?
    var uncommitted: Bool
    var pictures: ScreenPictures
    var ides: [IDE]
    var reading: ReadingPage
    /// In the order to show them.
    var effectKinds = Effect.Kind.allCases
    var effectWords = Dictionary(uniqueKeysWithValues: Effect.Kind.allCases.map { ($0.rawValue, $0.words) })

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { error } else { nil }
    }
}

/// Serves the page and its data to this Mac only.
struct MapServer: Sendable {
    let port: UInt16
    /// Called for every load of the page, with the commit to compare with when the person chose one.
    let map: @Sendable (String?) async throws -> Data
    /// Called when the person asks Claude for a summary, with the request's id and the language.
    let summary: @Sendable (String, String) async throws -> String
    /// What runs after a function, or after one of a declaration's taps.
    let flow: @Sendable (String, Int?) async throws -> Data
    /// Opens a file of the project at a line, in the IDE with this id.
    let open: @Sendable (String, Int?, String?) async throws -> Void
    /// Claude's story of a flow, or what would be sent for it: the flow's id and tap, and what the page calls it and its screen.
    var told: @Sendable (String, Int?, String, String) async throws -> Data = { _, _, _, _ in throw Problem("Not available") }
    /// Asks Claude for it, with the id of what was looked at.
    var tell: @Sendable (String) async throws -> Data = { _ in throw Problem("Not available") }
    /// Claude's descriptions: `preview`, `start` with the preview's id and the kinds, or `progress`.
    var descriptions: @Sendable (String, String?, [String]) async throws -> Data = { _, _, _ in throw Problem("Not available") }
    /// The code read by Claude: `preview`, `start` with the preview's id, `stop` or `progress`. With the level and what to leave out; nil is the same as the last time.
    var reading: @Sendable (String, String?, Int, [String]?) async throws -> Data = { _, _, _, _ in throw Problem("Not available") }
    /// Pictures of the screens: `preview`, `start` with the preview's id and the screens to leave out, `stop` or `progress`.
    var screens: @Sendable (String, String?, [String]) async throws -> Data = { _, _, _ in throw Problem("Not available") }
    var picture: @Sendable (String) async -> Data? = { _ in nil }
    /// The text of a file of the project.
    var code: @Sendable (String) async throws -> Data = { _ in throw Problem("Not available") }
    /// What was removed and added in a changed file.
    var diff: @Sendable (String) async throws -> Data = { _ in throw Problem("Not available") }
    /// The links that are kept exact: `on`, `off` or `status`.
    var index: @Sendable (String) async throws -> Data = { _ in throw Problem("Not available") }

    func start() async throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            receive(from: connection, buffer: Data())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.resume()
                case .failed(let error), .waiting(let error):
                    continuation.resume(throwing: ValidationError("Port \(port) is not available (\(error.localizedDescription)). Choose another with --port."))
                default: return
                }
                listener.stateUpdateHandler = nil
            }
            listener.start(queue: .global())
        }
    }

    private func receive(from connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
            let buffer = buffer + (data ?? Data())
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                Task {
                    let response = await respond(to: String(decoding: buffer, as: UTF8.self))
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                }
            } else if isComplete || error != nil || buffer.count > 65_536 {
                connection.cancel()
            } else {
                receive(from: connection, buffer: buffer)
            }
        }
    }

    func respond(to request: String) async -> Data {
        let lines = request.components(separatedBy: "\r\n")
        func header(_ name: String) -> String? {
            lines.dropFirst().first { $0.lowercased().hasPrefix(name + ":") }?
                .dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces).lowercased()
        }
        let host = header("host")
        // A web page can point its own name at 127.0.0.1 and read the answer; its name gives it away.
        guard let host, ["127.0.0.1:\(port)", "localhost:\(port)"].contains(host) else {
            return Self.response("403 Forbidden", "text/plain", Data("Unknown host".utf8))
        }
        let target = lines[0].split(separator: " ").prefix(2).joined(separator: " ")
        let query = URLComponents(string: String(target.drop { $0 != "/" }))?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        switch target.prefix(while: { $0 != "?" }) {
        case "GET /":
            return Self.response("200 OK", "text/html", Data(PackageResources.index_html))
        case "GET /map.json":
            do {
                return Self.response("200 OK", "application/json", try await map(value("since")))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case "GET /symbol.png":
            guard let image = value("name").flatMap(symbolImage) else { return Self.response("404 Not Found", "text/plain", Data("Not an Apple symbol".utf8)) }
            return Self.response("200 OK", "image/png", image, cache: "private, max-age=86400")
        case "GET /flow.json":
            guard let id = value("id") else {
                return Self.response("404 Not Found", "text/plain", Data("Not found".utf8))
            }
            do {
                return Self.response("200 OK", "application/json", try await flow(id, value("tap").flatMap(Int.init)))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case "GET /descriptions/preview", "GET /descriptions/progress", "POST /descriptions/start":
            let isStart = target.hasPrefix("POST")
            guard !isStart || header("origin") == "http://\(host)" else { return Self.response("403 Forbidden", "text/plain", Data("Unknown page".utf8)) }
            do {
                return Self.response("200 OK", "application/json", try await descriptions(isStart ? "start" : target.hasSuffix("preview") ? "preview" : "progress", value("id"), query.filter { $0.name == "kind" }.compactMap(\.value)))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case "GET /told", "POST /tell":
            guard target.hasPrefix("GET") || header("origin") == "http://\(host)" else { return Self.response("403 Forbidden", "text/plain", Data("Unknown page".utf8)) }
            guard let id = value("id") else { return Self.response("404 Not Found", "text/plain", Data("Not found".utf8)) }
            do {
                return Self.response("200 OK", "application/json", try await target.hasPrefix("GET") ? told(id, value("tap").flatMap(Int.init), value("title") ?? "", value("place") ?? "") : tell(id))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case "GET /reading/preview", "GET /reading/progress", "POST /reading/start", "POST /reading/stop":
            guard target.hasPrefix("GET") || header("origin") == "http://\(host)" else { return Self.response("403 Forbidden", "text/plain", Data("Unknown page".utf8)) }
            do {
                let action = String(target.prefix { $0 != "?" }.split(separator: "/").last ?? "")
                // `skip=` alone: the person leaves out nothing any more.
                let skipped = value("skip") == nil ? nil : query.filter { $0.name == "skip" }.compactMap(\.value).filter { !$0.isEmpty }
                return Self.response("200 OK", "application/json", try await reading(action, value("id"), value("level").flatMap(Int.init) ?? 1, skipped))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case "GET /screen.png":
            guard let name = value("name"), let image = await picture(name) else { return Self.response("404 Not Found", "text/plain", Data("Not found".utf8)) }
            return Self.response("200 OK", "image/png", value("small") == nil ? image : smallImage(image) ?? image, cache: "private, max-age=86400")
        case "GET /code", "GET /diff":
            guard let path = value("path") else { return Self.response("404 Not Found", "text/plain", Data("Not found".utf8)) }
            do {
                return Self.response("200 OK", "text/plain", try await (target.hasPrefix("GET /code") ? code : diff)(path))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case "GET /screens/preview", "GET /screens/progress", "POST /screens/start", "POST /screens/stop":
            guard target.hasPrefix("GET") || header("origin") == "http://\(host)" else { return Self.response("403 Forbidden", "text/plain", Data("Unknown page".utf8)) }
            do {
                let action = String(target.prefix { $0 != "?" }.split(separator: "/").last ?? "")
                return Self.response("200 OK", "application/json", try await screens(action, value("id"), query.filter { $0.name == "skip" }.compactMap(\.value)))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case "GET /index/status", "POST /index/on", "POST /index/off":
            guard target.hasPrefix("GET") || header("origin") == "http://\(host)" else { return Self.response("403 Forbidden", "text/plain", Data("Unknown page".utf8)) }
            do {
                return Self.response("200 OK", "application/json", try await index(String(target.split(separator: "/").last ?? "")))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case "POST /open":
            // Any web page can send this request; the browser says which one did.
            guard header("origin") == "http://\(host)" else { return Self.response("403 Forbidden", "text/plain", Data("Unknown page".utf8)) }
            guard let path = value("path") else { return Self.response("404 Not Found", "text/plain", Data("Not found".utf8)) }
            do {
                try await open(path, value("line").flatMap(Int.init), value("ide"))
                return Self.response("200 OK", "text/plain", Data())
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        case _ where target.hasPrefix("POST /summary/"):
            let parts = target.split(separator: "/").map(String.init)   // "POST ", "summary", id, language
            guard parts.count == 4 else { return Self.response("404 Not Found", "text/plain", Data("Not found".utf8)) }
            do {
                return Self.response("200 OK", "text/plain", Data(try await summary(parts[2], parts[3]).utf8))
            } catch {
                return Self.response("500 Internal Server Error", "text/plain", Data(error.localizedDescription.utf8))
            }
        default:
            return Self.response("404 Not Found", "text/plain", Data("Not found".utf8))
        }
    }

    private static func response(_ status: String, _ type: String, _ body: Data, cache: String = "no-store") -> Data {
        let policy = "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:"
        return Data("""
            HTTP/1.1 \(status)\r
            Content-Type: \(type)\(type.hasPrefix("image") ? "" : "; charset=utf-8")\r
            Content-Length: \(body.count)\r
            Content-Security-Policy: \(policy)\r
            X-Content-Type-Options: nosniff\r
            Cache-Control: \(cache)\r
            Connection: close\r
            \r\n
            """.utf8) + body
    }
}
