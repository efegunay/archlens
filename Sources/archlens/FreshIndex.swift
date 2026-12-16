import ArchLensCore
import Foundation
import SwiftAnalyzer

/// Keeps the compiler's index up to date without touching the project or its own builds: after an edit it updates a copy and builds that.
/// Building runs the project's scripts, macros and plugins, so only when the person asked for it.
actor FreshIndex {
    struct Status: Encodable {
        var on = false
        var building = false
        /// Why some links can still be guesses.
        var problem: String?
        /// Other than when the page loaded: there are new links to see.
        var ready: String?
    }
    private(set) var status = Status()
    private var watching: Task<Void, any Error>?
    private var running: Process?

    private let project: ProjectOptions
    private let work: URL, copy: URL, built: URL
    /// Packages whose tests do not build on a Mac: not tried again.
    private var failed: Set<String> = []
    private var destinations: [String: String] = [:]

    init(_ project: ProjectOptions) {
        self.project = project
        work = Self.directory(project.root)
        (copy, built) = (work.appending(path: "project"), work.appending(path: "built"))
    }

    private static func directory(_ root: URL) -> URL { DescriptionCache(root: root).file.deletingLastPathComponent().appending(path: "index") }

    /// What was built before, also by an earlier ArchLens. Files that changed since are told apart by their contents.
    static func copy(of root: URL) -> IndexedCopy? {
        let work = directory(root), packages = work.appending(path: "packages")
        let folders = ((try? FileManager.default.contentsOfDirectory(atPath: packages.path)) ?? []).sorted().map { packages.appending(path: $0) }
        let stores = ([work.appending(path: "built/Index.noindex/DataStore")] + folders.flatMap { [$0.appending(path: "out"), $0.appending(path: "debug/index/store")] })
            .filter(IndexStoreAnalyzer.isStore)
        return stores.isEmpty ? nil : IndexedCopy(root: work.appending(path: "project"), stores: stores)
    }

    /// The page's switch was left on: the person said yes to this project.
    private var mark: URL { work.appending(path: "on") }
    nonisolated var isRemembered: Bool { FileManager.default.fileExists(atPath: Self.directory(project.root).appending(path: "on").path) }

    /// `remember`: also the next time ArchLens opens the project.
    func start(remember: Bool) throws {
        if remember {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try Data().write(to: mark)
        }
        guard watching == nil else { return }
        status = Status(on: true)
        watching = Task { try await watch() }
    }

    /// Stops the build and deletes the copy.
    func stop() async throws {
        if let watching {
            watching.cancel()
            running?.terminate()
            _ = await watching.result
            // Two pages can switch it off at once.
            if self.watching == watching { self.watching = nil }
        }
        status = Status()
        try? FileManager.default.removeItem(at: mark)
        guard FileManager.default.fileExists(atPath: work.path) else { return }
        let lock = try lock()
        defer { close(lock) }
        try FileManager.default.removeItem(at: work)
    }

    /// Two builds in one place break each other.
    private func lock() throws -> Int32 {
        let lock = open(work.appending(path: "lock").path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Problem("Another ArchLens is building this project’s copy right now.") }
        return lock
    }

    /// Looks for edits until it is stopped, and builds when they stop for a moment.
    private func watch() async throws {
        var before: Int? = fingerprint(), done: Int?
        while true {
            let now = fingerprint()
            if now == before, now != done {
                done = now
                do { try await refresh() } catch {
                    try Task.checkCancellation()
                    status.problem = error.localizedDescription
                    say("The index could not be updated: \(error.localizedDescription)")
                }
                status.building = false
            }
            before = now
            try await Task.sleep(for: .seconds(3))
        }
    }

    /// Builds only when a file has no exact links.
    private func refresh() async throws {
        guard !(try await waiting()).isEmpty else { status.problem = nil; return }
        try Task.checkCancellation()
        status.building = true
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        let lock = try lock()
        defer { close(lock) }

        let start = ContinuousClock.now
        say("Updating the index from a copy of the project…")
        // By contents and without dates: in the copy a file's date is when it got there, so a later build has seen it.
        let copied = try await run("/usr/bin/rsync", ["-rlpc", "--delete"] + [".git", ".build", "DerivedData", "xcuserdata", "/build"].map { "--exclude=\($0)" } + [project.root.path + "/", copy.path])
        guard copied.status == 0 else { throw Problem("The project could not be copied. \(copied.output.suffix(300))") }

        var problems: [String] = []
        for (arguments, directory) in projects() { problems += try await build(arguments, in: directory) }
        // A scheme does not build the tests of the packages it uses.
        let left = try await waiting()
        for package in packages() where !failed.contains(package) && left.contains(where: { package.isEmpty || $0.hasPrefix(package + "/") }) {
            let name = package.isEmpty ? "package" : package.replacingOccurrences(of: "/", with: "-")
            let result = try await run("/usr/bin/xcrun", ["swift", "build", "--build-tests", "--scratch-path", work.appending(path: "packages/\(name)").path], in: copy.appending(path: package))
            guard result.status != 0 else { continue }
            let found = errors(result.output)
            // Without an error in the project's own code it can never work here, such as a package for iPhone only.
            if found.isEmpty { failed.insert(package) }
            problems += found
        }
        let rest = try await waiting().count
        say("The index is updated (\((ContinuousClock.now - start).formatted(.units(allowed: [.seconds])))). Reload the page to see it." + (rest > 0 ? " \(rest) files still have links by name." : ""))
        status.problem = Set(problems).sorted().first
        status.ready = UUID().uuidString
        for problem in Set(problems).sorted().prefix(5) { say("  \(problem)") }
    }

    /// Files whose links are matched by name.
    private func waiting() async throws -> [String] {
        let graph = try await project.scan()
        return graph.metadata.index.map { $0.staleFiles + $0.missingFiles } ?? graph.nodes.filter { $0.kind == .file && $0.name != "Package.swift" }.map(\.path)
    }

    // MARK: Xcode

    private struct Listing: Decodable { struct Part: Decodable { var schemes: [String]? }; var project: Part?, workspace: Part? }
    private struct Target: Decodable { var buildSettings: [String: String] }

    /// Every scheme, because each has files of its own. Returns the errors in the project's code.
    private func build(_ arguments: [String], in directory: URL) async throws -> [String] {
        let place = "-IDECustomDerivedDataLocation=\(work.path)/listed"
        let listed = try await run("/usr/bin/xcodebuild", arguments + ["-list", "-json", place], in: directory)
        guard let json = Self.json(listed.output), let listing = try? JSONDecoder().decode(Listing.self, from: json) else { return [String(listed.output.suffix(300))] }
        var problems: [String] = []
        for scheme in (listing.workspace ?? listing.project)?.schemes ?? [] {
            let arguments = arguments + ["-scheme", scheme, "-configuration", "Debug", "-derivedDataPath", built.path]
            if destinations[scheme] == nil {
                let shown = try await run("/usr/bin/xcodebuild", arguments + ["-showBuildSettings", "-json"], in: directory)
                let platforms = Self.json(shown.output).flatMap { try? JSONDecoder().decode([Target].self, from: $0) }?.first?.buildSettings["SUPPORTED_PLATFORMS"] ?? ""
                destinations[scheme] = [("macosx", "macOS"), ("iphonesimulator", "iOS Simulator"), ("watchsimulator", "watchOS Simulator"), ("appletvsimulator", "tvOS Simulator"),
                                        ("xrsimulator", "visionOS Simulator")].first { platforms.contains($0.0) }?.1
            }
            guard let platform = destinations[scheme] else { continue }
            let result = try await run("/usr/bin/xcodebuild", arguments + ["-destination", "generic/platform=\(platform)", "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "CODE_SIGNING_ALLOWED=NO",
                                                                         "COMPILER_INDEX_STORE_ENABLE=YES", "-IDEBuildingContinueBuildingAfterErrors=YES", "build-for-testing"], in: directory)
            if result.status != 0 { problems += errors(result.output).isEmpty ? ["\(scheme) does not build."] : errors(result.output) }
        }
        return problems
    }

    private func errors(_ output: String) -> [String] {
        output.split(separator: "\n").filter { $0.contains(": error: ") && $0.hasPrefix(copy.path) }.map { String($0.dropFirst(copy.path.count + 1)) }
    }

    /// Xcode writes warnings around its JSON.
    private static func json(_ output: String) -> Data? {
        let lines = output.split(separator: "\n")
        guard let first = lines.firstIndex(where: { ["{", "["].contains($0) }), let last = lines.lastIndex(where: { ["}", "]"].contains($0) }), first < last else { return nil }
        return Data(lines[first...last].joined(separator: "\n").utf8)
    }

    /// The projects nearest to the top; a workspace stands for the projects in it.
    private func projects() -> [(arguments: [String], directory: URL)] {
        let found = files { $0.hasSuffix(".xcworkspace") || $0.hasSuffix(".xcodeproj") }
        func depth(_ path: String) -> Int { path.split(separator: "/").count }
        let workspaces = found.filter { $0.hasSuffix(".xcworkspace") }, choices = workspaces.isEmpty ? found : workspaces
        return choices.filter { depth($0) == choices.map(depth).min() }.map {
            ([$0.hasSuffix(".xcworkspace") ? "-workspace" : "-project", ($0 as NSString).lastPathComponent], copy.appending(path: $0).deletingLastPathComponent())
        }
    }

    private func packages() -> [String] { files { $0 == "Package.swift" }.map { ($0 as NSString).deletingLastPathComponent } }

    /// Paths in the copy, without what is inside a project or left out of the scan.
    private func files(_ isWanted: (String) -> Bool) -> [String] { Self.walk(copy, project.excluded) { path, _ in isWanted((path as NSString).lastPathComponent) } }

    private static func walk(_ root: URL, _ excluded: Set<String>, _ isWanted: (String, [FileAttributeKey: Any]) -> Bool) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var found: [String] = []
        for case let path as String in walker {
            let name = (path as NSString).lastPathComponent, attributes = walker.fileAttributes ?? [:]
            let isFolder = attributes[.type] as? FileAttributeType == .typeDirectory
            if name.hasPrefix(".") || excluded.contains(name) || excluded.contains(path) { if isFolder { walker.skipDescendants() }; continue }
            if isWanted(path, attributes) { found.append(path) }
            if isFolder, name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcworkspace") || name == "Pods" { walker.skipDescendants() }
        }
        return found.sorted()
    }

    /// Changes when a Swift or Objective-C file or a project does.
    private func fingerprint() -> Int {
        var hasher = Hasher()
        _ = Self.walk(project.root, project.excluded) { path, attributes in
            let isProject = path.hasSuffix(".xcodeproj")
            guard isProject || [".swift", ".m", ".mm", ".h"].contains(where: path.hasSuffix) else { return false }
            let about = isProject ? (try? FileManager.default.attributesOfItem(atPath: project.root.appending(path: path + "/project.pbxproj").path)) ?? [:] : attributes
            hasher.combine(path)
            hasher.combine(about[.modificationDate] as? Date)
            hasher.combine(about[.size] as? Int)
            return false
        }
        return hasher.finalize()
    }

    // MARK: Running

    private func say(_ text: String) { print(text); fflush(stdout) }

    /// With a low priority, so the Mac stays quick. A file instead of a pipe: no deadlock on long output.
    private func run(_ command: String, _ arguments: [String], in directory: URL? = nil) async throws -> (status: Int32, output: String) {
        try Task.checkCancellation()
        let file = work.appending(path: "output.txt")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let output = try FileHandle(forWritingTo: file), process = Process()
        process.executableURL = URL(filePath: "/usr/bin/nice")
        process.arguments = ["-n", "10", command] + arguments
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        let limit = Task { try await Task.sleep(for: .seconds(1800)); process.terminate() }
        defer { limit.cancel() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run(); running = process } catch { process.terminationHandler = nil; done.resume(throwing: error) }
        }
        running = nil
        try Task.checkCancellation()
        return (process.terminationStatus, String(decoding: (try? Data(contentsOf: file)) ?? Data(), as: UTF8.self))
    }
}
