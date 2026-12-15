import ArchLensCore
import CryptoKit
import Foundation
import SwiftAnalyzer

/// The pictures of one project's screens, and what is known about them. Outside the project, like Claude's texts.
struct ScreenPictures: Codable, Sendable {
    struct Control: Codable, Sendable { var label: String, x: Double, y: Double, width: Double, height: Double }
    struct Picture: Codable, Sendable { var file: String, width: Double, height: Double, controls: [Control] }
    private struct About: Decodable { var width: Double, height: Double, controls: [Control] }

    var made: Date?
    /// By the screen's node.
    var pictures: [String: Picture] = [:]
    /// Why a screen has none.
    var without: [String: String] = [:]
    /// The person's own list.
    var skipped: [String] = []

    static func directory(_ root: URL) -> URL { DescriptionCache(root: root).file.deletingLastPathComponent().appending(path: "screens") }
    static func read(_ root: URL) -> Self {
        (try? JSONDecoder().decode(Self.self, from: Data(contentsOf: directory(root).appending(path: "screens.json")))) ?? .init()
    }
    func write(_ root: URL) throws {
        try FileManager.default.createDirectory(at: Self.directory(root), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.directory(root).appending(path: "screens.json"), options: .atomic)
    }

    /// Takes what the harness wrote for screen `index`.
    mutating func take(_ index: Int, for node: String, from out: URL, to directory: URL) throws {
        let about = try JSONDecoder().decode(About.self, from: Data(contentsOf: out.appending(path: "\(index).json"))), file = "\(UUID().uuidString).png"
        try FileManager.default.moveItem(at: out.appending(path: "\(index).png"), to: directory.appending(path: file))
        pictures[node] = Picture(file: file, width: about.width, height: about.height, controls: about.controls)
    }
}

/// Which screens can be drawn, found by reading only: nothing is copied, built or run.
struct ScreenPlan: Sendable {
    struct App: Sendable { var module: String, entry: String, main: Range<Int>?, samples: [Sample], environment: [Sample] }
    var apps: [App] = []
    /// By node: why not.
    var without: [String: String] = [:]
    /// Left out because showing them starts something real.
    var real: [String: String] = [:]
    var screens: [String] { apps.flatMap { $0.samples.map(\.node) } }

    init(_ graph: Graph, root: URL, skipped: Set<String> = []) {
        let maker = SampleMaker(graph, root: root), risk = Risk(graph), names = Plain(graph).names
        without = maker.missing
        func danger(_ sample: Sample) -> String? {
            risk.start(of: sample.node, also: sample.types.sorted()).map { found in
                let what = switch found.effect.kind { case .network: "uses the network"; case .process: "runs a program"; default: "controls the system" }
                return "\(found.node.kind == .function ? found.node.name : names[found.node.id] ?? found.node.name) \(what) (\(found.effect.what), \((found.node.path as NSString).lastPathComponent):\(found.effect.line))"
            }
        }
        var samples: [Sample] = []
        for sample in maker.samples {
            if let found = danger(sample) { real[sample.node] = found } else if !skipped.contains(sample.node) { samples.append(sample) }
        }
        let environment = maker.environment.filter { danger($0) == nil }

        // A screen of a package is drawn by the first app that uses it.
        var imports: [String: Set<String>] = [:]
        for file in graph.nodes where file.kind == .file { imports[String((file.parent ?? "").dropFirst(7)), default: []].formUnion(file.imports ?? []) }
        let notApps = ["Widget", "Intent", "ParsableCommand", "Extension"]
        var taken: Set<String> = []
        for entry in maker.entries where !entry.inherited.contains(where: { name in notApps.contains { name.contains($0) } }) {
            var reached = [entry.module], next = 0
            while next < reached.count {
                for name in (imports[reached[next]] ?? []).sorted() { if let module = imports.keys.first(where: { importName($0) == name }), !reached.contains(module) { reached.append(module) } }
                next += 1
            }
            let own = samples.filter { reached.contains($0.module) && !taken.contains($0.node) }
            guard !own.isEmpty else { continue }
            taken.formUnion(own.map(\.node))
            apps.append(App(module: entry.module, entry: entry.path, main: entry.main, samples: own, environment: environment.filter { reached.contains($0.module) }))
        }
        for sample in samples where !taken.contains(sample.node) { without[sample.node] = "ArchLens found no app that uses it." }
    }
}

/// Xcode and SwiftPM turn "My App" into `My_App`.
private func importName(_ module: String) -> String { String(module.map { $0.isLetter || $0.isNumber ? $0 : "_" }) }

/// Builds a copy of the project with a start of our own that shows one screen after another, and takes the pictures.
/// Runs the project's code: call it only when the person has read what it does and said yes.
actor ScreenMaker {
    private let root: URL
    private let work: URL
    private var running: Process?
    private var isStopped = false
    private let progress: @Sendable (String) async -> Void

    init(root: URL, progress: @escaping @Sendable (String) async -> Void) {
        (self.root, self.progress) = (root, progress)
        work = ScreenPictures.directory(root).deletingLastPathComponent().appending(path: "copy-\(UUID().uuidString.prefix(8))")
    }

    func stop() {
        isStopped = true
        running?.terminate()
    }

    /// `pictures` in: the ones there are, and the person's list. Out: the new ones. The copy is gone in any case.
    func make(_ plan: ScreenPlan, skipped: [String]) async throws -> ScreenPictures {
        defer { try? FileManager.default.removeItem(at: work) }
        let copy = work.appending(path: "project"), store = ScreenPictures.directory(root)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        // Left by an ArchLens that was closed while it worked.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: work.deletingLastPathComponent().path)) ?? [] where name.hasPrefix("copy-") {
            let old = work.deletingLastPathComponent().appending(path: name), changed = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if old != work, let changed, changed < Date(timeIntervalSinceNow: -7200) { try? FileManager.default.removeItem(at: old) }
        }
        await progress("Copying the project…")
        let copied = try await run("/usr/bin/rsync", ["-a", "--exclude=.git", "--exclude=.build", "--exclude=DerivedData", "--exclude=xcuserdata", "--exclude=/build", root.path + "/", copy.path])
        guard copied.status == 0 else { throw Problem("The project could not be copied: \(copied.output.suffix(300))") }

        let old = ScreenPictures.read(root)
        var made = ScreenPictures(made: Date(), without: plan.without.merging(plan.real) { $1 }, skipped: skipped), problems: [String] = []
        for app in plan.apps {
            do { try await draw(app, copy: copy, store: store, into: &made) } catch let problem as Problem {
                if isStopped { throw Problem("Stopped. The pictures from before are still there.") }
                problems.append("\(app.module): \(problem.localizedDescription)")
                for sample in app.samples where made.pictures[sample.node] == nil { made.without[sample.node] = "\(app.module) could not be built or started." }
            }
        }
        guard !made.pictures.isEmpty else { throw Problem(problems.isEmpty ? "No screen could be drawn." : problems.joined(separator: "\n")) }
        try made.write(root)
        for picture in old.pictures.values { try? FileManager.default.removeItem(at: store.appending(path: picture.file)) }
        if !problems.isEmpty { await progress("problem " + problems.joined(separator: "\n")) }
        return made
    }

    // MARK: One app

    private struct Build { var arguments: [String], directory: URL, isPhone: Bool, isPad: Bool, product: URL, executable: URL, isPackage: Bool }

    private func draw(_ app: ScreenPlan.App, copy: URL, store: URL, into made: inout ScreenPictures) async throws {
        await progress("\(app.module): finding out how it is built…")
        var build = try await settings(app, copy: copy)
        var samples = Dictionary(uniqueKeysWithValues: app.samples.enumerated().map { ($0.offset, $0.element) })
        var environment = Dictionary(uniqueKeysWithValues: app.environment.enumerated().map { (100_000 + $0.offset, $0.element) })
        let originals = try Dictionary(uniqueKeysWithValues: Set(app.samples.map(\.path) + app.environment.map(\.path) + [app.entry]).map { path in
            (path, try String(contentsOf: copy.appending(path: path), encoding: .utf8))
        })

        // What was guessed wrong does not compile: leave it out and try again.
        var round = 1
        while true {
            await progress("\(app.module): building\(round > 1 ? ", try \(round)" : "")… This can take a few minutes.")
            for (path, text) in Self.injected(originals, app: app, samples: samples, environment: environment, isPhone: build.isPhone) {
                let file = copy.appending(path: path)
                // A link to a file outside would change the real one.
                guard file.resolvingSymlinksInPath().path.hasPrefix(copy.resolvingSymlinksInPath().path + "/") else { throw Problem("\(path) is a link to a place outside the project.") }
                try text.write(to: file, atomically: true, encoding: .utf8)
            }
            let result = try await run(build.isPackage ? "/usr/bin/xcrun" : "/usr/bin/xcodebuild", build.arguments + (build.isPackage ? [] : ["build"]), in: build.directory, timeout: 1800)
            if result.status == 0 { break }
            var wrong: [Int: String] = [:]
            for match in result.output.matches(of: /ArchLensShot(\d+)\.swift:\d+:\d+: error: ([^\n]+)/) { if let index = Int(match.1), wrong[index] == nil { wrong[index] = String(match.2) } }
            wrong = wrong.filter { samples[$0.key] != nil || environment[$0.key] != nil }
            guard !wrong.isEmpty, round < 10 else {
                let errors = result.output.split(separator: "\n").filter { $0.contains("error:") }.prefix(3).map { $0.replacingOccurrences(of: copy.path + "/", with: "") }
                throw Problem("The copy does not build. \(errors.isEmpty ? "Build the project in Xcode first." : errors.joined(separator: " "))")
            }
            for (index, reason) in wrong {
                if let sample = samples.removeValue(forKey: index) { made.without[sample.node] = "The made-up values do not fit: \(reason)" }
                environment[index] = nil
            }
            guard !samples.isEmpty else { throw Problem("ArchLens could not make values for any of its screens.") }
            round += 1
        }

        let out = work.appending(path: "out-\(app.module.hashValue.magnitude)")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var phone: String?
        if build.isPhone {
            await progress("\(app.module): starting a simulator of its own…")
            phone = try await install(&build)
        }
        let indexes = samples.keys.sorted()
        var from = 0
        while let first = indexes.first(where: { $0 >= from }) {
            let said = try await launch(build, phone: phone, out: out, from: first) { [progress] done in
                await progress("\(app.module): drawing \(min(indexes.firstIndex { $0 > done } ?? indexes.count, indexes.count)) of \(indexes.count) screens…")
            }
            let log = Self.read(out), last = log.last { $0.hasPrefix("start ") }.flatMap { Int($0.dropFirst(6)) }
            if log.last == "done" { break }
            // It stopped in this one: go on with the next.
            let stopped = max(last ?? first, first)
            if let sample = samples[stopped], !log.contains("ok \(stopped)"), !log.contains("empty \(stopped)") { 
                let reason = said.firstMatch(of: /Fatal error: ([^\n]+)/).map { ": \($0.1.prefix(200))" } ?? "."
                if ProcessInfo.processInfo.environment["ARCHLENS_DEBUG"] != nil { print("\(sample.name)\n\(said.suffix(3000))") }
                made.without[sample.node] = "It stops when it is shown alone with made-up values\(reason)"
            }
            from = stopped + 1
        }
        if let phone { _ = try? await run("/usr/bin/xcrun", ["simctl", "shutdown", phone]) }
        let log = Set(Self.read(out))
        for (index, sample) in samples {
            if log.contains("ok \(index)") { try made.take(index, for: sample.node, from: out, to: store) }
            else if made.without[sample.node] == nil { made.without[sample.node] = "It shows nothing with made-up values." }
        }
    }

    private static func read(_ out: URL) -> [String] {
        ((try? String(contentsOf: out.appending(path: "log.txt"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Each sample goes to the end of its view's own file. `#sourceLocation` tells from an error which one it was.
    static func injected(_ originals: [String: String], app: ScreenPlan.App, samples: [Int: Sample], environment: [Int: Sample], isPhone: Bool) -> [String: String] {
        var files = originals
        func marked(_ index: Int, _ code: String) -> String { "\n#sourceLocation(file: \"ArchLensShot\(index).swift\", line: 1)\n\(code)\n#sourceLocation()\n" }
        for (index, sample) in samples.sorted(by: { $0.key < $1.key }) {
            let available = sample.attributes.isEmpty ? "" : sample.attributes + " "
            // In an extension also what is private to the type is there.
            files[sample.path]! += sample.isGeneric ? marked(index, "\(available)@MainActor public func archLensShot\(index)() -> Any { \(sample.code) }")
                : marked(index, "\(available)extension \(sample.name) { @MainActor static func archLensMake\(index)() -> Any { \(sample.code) } }\n\(available)@MainActor public func archLensShot\(index)() -> Any { \(sample.name).archLensMake\(index)() }")
        }
        for (index, sample) in environment.sorted(by: { $0.key < $1.key }) {
            files[sample.path]! += "\nimport SwiftUI" + marked(index, "@MainActor private let archLensValue\(index) = \(sample.code)\n@MainActor public func archLensShot\(index)(_ view: AnyView) -> AnyView { AnyView(view.\(sample.isObservable ? "environment" : "environmentObject")(archLensValue\(index))) }")
        }
        var entry = files[app.entry]!
        if let main = app.main {
            let bytes = Array(originals[app.entry]!.utf8), added = entry.dropFirst(originals[app.entry]!.count)
            entry = String(decoding: bytes[..<main.lowerBound] + bytes[main.upperBound...], as: UTF8.self) + added
        } else {
            entry = "ArchLensEntry.main()\n"
        }
        for module in Set((samples.values.map(\.module) + environment.values.map(\.module))).sorted() where module != app.module { entry += "\nimport \(importName(module))" }
        entry += app.main == nil ? (isPhone ? ScreenHarness.phone : ScreenHarness.mac).replacingOccurrences(of: "@main ", with: "") : isPhone ? ScreenHarness.phone : ScreenHarness.mac
        entry += "\n@MainActor func archLensShots() -> [(Int, () -> Any)] {\n    var shots: [(Int, () -> Any)] = []"
        for index in samples.keys.sorted() { entry += marked(index, "    shots.append((\(index), { archLensShot\(index)() }))") }
        entry += "\n    return shots\n}\n@MainActor func archLensEnvironment(_ view: AnyView) -> AnyView {\n    var view = view\n"
        for index in environment.keys.sorted() { entry += marked(index, "    view = archLensShot\(index)(view)") }
        files[app.entry] = entry + "\n    return view\n}\n"
        return files
    }

    // MARK: Xcode

    private struct Listing: Decodable { struct Part: Decodable { var schemes: [String]? }; var project: Part?, workspace: Part? }
    private struct Target: Decodable { var target: String, buildSettings: [String: String] }

    /// Asked in the copy: Xcode can write into a project when it only reads it.
    private func settings(_ app: ScreenPlan.App, copy: URL) async throws -> Build {
        var choices: [(arguments: [String], directory: URL)] = [], directory = copy.appending(path: app.entry).deletingLastPathComponent()
        while directory.path.hasPrefix(copy.path) {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
            // Pods and several projects need the workspace.
            for name in names where name.hasSuffix(".xcworkspace") { choices.append((["-workspace", name], directory)) }
            for name in names where name.hasSuffix(".xcodeproj") { choices.append((["-project", name], directory)) }
            if names.contains("Package.swift"), !names.contains(where: { $0.hasSuffix(".xcodeproj") }) { choices.append(([], directory)) }
            directory.deleteLastPathComponent()
        }
        for (path, isFolder) in (try? FileManager.default.contentsOfDirectory(at: copy, includingPropertiesForKeys: nil))?.map({ ($0, $0.hasDirectoryPath) }) ?? [] where isFolder {
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: path.path)) ?? []).sorted() where name.hasSuffix(".xcodeproj") && !choices.contains(where: { $0.directory == path }) { choices.append((["-project", name], path)) }
        }
        let data = ["-derivedDataPath", work.appending(path: "built").path]
        var problem = "ArchLens found no Xcode project or package for it."
        for choice in choices {
            if choice.arguments.isEmpty {
                // shortcut: a package makes a Mac program here, use a scheme when a package makes iPhone apps.
                let built = work.appending(path: "built").path
                return Build(arguments: ["swift", "build", "--product", app.module, "--scratch-path", built], directory: choice.directory, isPhone: false, isPad: false,
                             product: work, executable: work.appending(path: "built/debug/\(app.module)"), isPackage: true)
            }
            let listed = try await run("/usr/bin/xcodebuild", choice.arguments + ["-list", "-json", "-IDECustomDerivedDataLocation=\(work.path)/listed"], in: choice.directory, timeout: 900)
            guard let json = Self.json(listed.output), let listing = try? JSONDecoder().decode(Listing.self, from: json) else { problem = String(listed.output.suffix(300)); continue }
            let schemes = (listing.workspace ?? listing.project)?.schemes ?? []
            func rank(_ name: String) -> Int { name == app.module ? 0 : name.hasPrefix(app.module) ? 1 : 2 }
            for scheme in schemes.sorted(by: { (rank($0), $0) < (rank($1), $1) }).prefix(6) {
                let arguments = choice.arguments + ["-scheme", scheme, "-configuration", "Debug"] + data
                let shown = try await run("/usr/bin/xcodebuild", arguments + ["-showBuildSettings", "-json"], in: choice.directory, timeout: 900)
                guard let json = Self.json(shown.output), let target = (try? JSONDecoder().decode([Target].self, from: json))?.first(where: { $0.target == app.module }) else { continue }
                let platforms = target.buildSettings["SUPPORTED_PLATFORMS"] ?? "", isPhone = !platforms.contains("macosx")
                guard !isPhone || platforms.contains("iphonesimulator") else { throw Problem("Pictures work for Mac, iPhone and iPad apps only.") }
                let flags = isPhone ? ["-destination", "generic/platform=iOS Simulator"] : ["-destination", "platform=macOS,arch=arm64"]
                let products = work.appending(path: "built/Build/Products/Debug\(isPhone ? "-iphonesimulator" : "")"), wrapper = target.buildSettings["WRAPPER_NAME"]
                return Build(arguments: arguments + flags + ["ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES", "CODE_SIGNING_ALLOWED=NO", "COMPILER_INDEX_STORE_ENABLE=NO"], directory: choice.directory, isPhone: isPhone,
                             isPad: target.buildSettings["TARGETED_DEVICE_FAMILY"] == "2", product: products.appending(path: wrapper ?? ""),
                             executable: products.appending(path: target.buildSettings["EXECUTABLE_PATH"] ?? app.module), isPackage: false)
            }
            problem = "No scheme builds \(app.module)."
        }
        throw Problem(problem)
    }

    /// Xcode writes warnings before its JSON.
    private static func json(_ output: String) -> Data? {
        var lines = output.split(separator: "\n", omittingEmptySubsequences: false)[...]
        while let line = lines.first, !["{", "["].contains(line.trimmingCharacters(in: .whitespaces)) { lines.removeFirst() }
        while let line = lines.last, !["}", "]"].contains(line.trimmingCharacters(in: .whitespaces)) { lines.removeLast() }
        return lines.isEmpty ? nil : Data(lines.joined(separator: "\n").utf8)
    }

    // MARK: Running

    private struct Devices: Decodable { struct Device: Decodable { var name: String, udid: String, isAvailable: Bool? }; var devices: [String: [Device]] }
    private struct Runtimes: Decodable { struct Runtime: Decodable { struct Kind: Decodable { var name: String, identifier: String, productFamily: String }; var identifier: String, version: String, platform: String?, isAvailable: Bool, supportedDeviceTypes: [Kind] }; var runtimes: [Runtime] }
    private static let bundle = "archlens.screens"

    /// A simulator only for this, so nothing in the person's own ones changes.
    private func install(_ build: inout Build) async throws -> String {
        func simctl(_ arguments: [String]) async throws -> String {
            let result = try await run("/usr/bin/xcrun", ["simctl"] + arguments, timeout: 600)
            guard result.status == 0 else { throw Problem("The simulator did not start: \(result.output.suffix(300))") }
            return result.output
        }
        // Only the app itself, under another name, and without its own first screen.
        for name in ["PlugIns", "Extensions", "Watch", "AppClips"] { try? FileManager.default.removeItem(at: build.product.appending(path: name)) }
        let plist = build.product.appending(path: "Info.plist")
        guard var info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any] else { throw Problem("The app has no Info.plist.") }
        for key in info.keys where key.hasPrefix("UIMainStoryboardFile") || key.hasPrefix("NSExtension") { info[key] = nil }
        info["CFBundleIdentifier"] = Self.bundle
        info["UIApplicationSceneManifest"] = ["UIApplicationSupportsMultipleScenes": false]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)

        let name = "ArchLens \(build.isPad ? "iPad" : "iPhone")"
        let devices = try JSONDecoder().decode(Devices.self, from: Data(try await simctl(["list", "devices", "-j"]).utf8)).devices.values.flatMap { $0 }
        let phone: String
        if let device = devices.first(where: { $0.name == name && $0.isAvailable != false }) { phone = device.udid } else {
            let runtimes = try JSONDecoder().decode(Runtimes.self, from: Data(try await simctl(["list", "runtimes", "-j"]).utf8)).runtimes.filter { $0.isAvailable && $0.identifier.contains("iOS") }
            guard let runtime = runtimes.max(by: { $0.version.compare($1.version, options: .numeric) == .orderedAscending }),
                  let kind = runtime.supportedDeviceTypes.filter({ $0.productFamily == (build.isPad ? "iPad" : "iPhone") }).max(by: { ($0.name.hasSuffix("Pro") ? 1 : 0, $0.name) < ($1.name.hasSuffix("Pro") ? 1 : 0, $1.name) })
            else { throw Problem("Xcode has no iOS simulator. Add one in Xcode’s settings, under Components.") }
            phone = try await simctl(["create", name, kind.identifier, runtime.identifier]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await simctl(["bootstatus", phone, "-b"])
        _ = try? await simctl(["uninstall", phone, Self.bundle])
        _ = try await simctl(["install", phone, build.product.path])
        return phone
    }

    /// Runs the app until it has drawn everything, stops, or does nothing for a while.
    private func launch(_ build: Build, phone: String?, out: URL, from: Int, drawn: @escaping @Sendable (Int) async -> Void) async throws -> String {
        let home = work.appending(path: "home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let watch = Task {
            var seen = -1, since = ContinuousClock.now
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                let log = Self.read(out)
                if log.count != seen { (seen, since) = (log.count, .now); if let last = log.last(where: { $0.hasPrefix("start ") }), let index = Int(last.dropFirst(6)) { await drawn(index) } }
                if ContinuousClock.now - since > .seconds(25) { self.endRunning(); return }
            }
        }
        defer { watch.cancel() }
        if let phone {
            let said = try await run("/usr/bin/xcrun", ["simctl", "launch", "--console", "--terminate-running-process", phone, Self.bundle],
                              environment: ["SIMCTL_CHILD_ARCHLENS_OUT": out.path, "SIMCTL_CHILD_ARCHLENS_FROM": "\(from)"], timeout: 1200)
            _ = try? await run("/usr/bin/xcrun", ["simctl", "terminate", phone, Self.bundle])
            return said.output
        } else {
            // No network, no other programs, no Keychain, and nothing of the person's files.
            let user = FileManager.default.homeDirectoryForCurrentUser.path, place = Self.real(work)
            let rules = """
                (version 1)(allow default)(deny network*)(deny appleevent-send)(deny process-exec*)(allow process-exec* (subpath "\(place)/built"))(deny process-fork)
                (deny device-camera)(deny device-microphone)(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd.xpc") (global-name "com.apple.tccd") (global-name "com.apple.tccd.system"))
                (deny file-read-data (subpath "\(user)"))(deny file-write*)(allow file-read* (subpath "\(place)"))
                (allow file-write* (subpath "\(place)/home") (subpath "\(place)/\(out.lastPathComponent)") (subpath "/private/var/folders") (literal "/dev/null") (literal "/dev/dtracehelper"))
                """
            return try await run("/usr/bin/sandbox-exec", ["-p", rules, build.executable.path.replacingOccurrences(of: work.path, with: place)],
                              environment: ["ARCHLENS_OUT": "\(place)/\(out.lastPathComponent)", "ARCHLENS_FROM": "\(from)", "HOME": home.path, "CFFIXED_USER_HOME": home.path], timeout: 1200).output
        }
    }

    /// The sandbox compares with the real path. Foundation’s own function leaves out `/private`.
    private static func real(_ url: URL) -> String {
        guard let path = realpath(url.path, nil) else { return url.path }
        defer { free(path) }
        return String(cString: path)
    }

    private func endRunning() { running?.terminate() }

    /// A file instead of a pipe: no deadlock on long output.
    private func run(_ command: String, _ arguments: [String], in directory: URL? = nil, environment: [String: String] = [:], timeout: Int = 600) async throws -> (status: Int32, output: String) {
        guard !isStopped else { throw Problem("Stopped.") }
        let file = work.appending(path: "output-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try FileHandle(forWritingTo: file), process = Process()
        process.executableURL = URL(filePath: command)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        let limit = Task { try await Task.sleep(for: .seconds(timeout)); process.terminate() }
        defer { limit.cancel() }
        running = process
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch { process.terminationHandler = nil; done.resume(throwing: error) }
        }
        guard !isStopped else { throw Problem("Stopped.") }
        return (process.terminationStatus, String(decoding: (try? Data(contentsOf: file)) ?? Data(), as: UTF8.self))
    }
}
