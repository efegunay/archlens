import Foundation
import IndexStore

/// What the compiler recorded about the project's files, from one or more index stores.
struct IndexReader {
    struct Occurrence {
        var usr: String
        var name: String
        var position: Position
        var roles: IndexStoreSymbolRoles
        var isConstructor: Bool
        /// USRs this definition overrides or implements.
        var overrides: [String]
    }

    enum Status { case current, stale, missing }

    private struct Unit {
        var store: Int
        var date: Date
        var record: String
    }

    private let stores: [IndexStore]
    private var units: [String: [Unit]] = [:]
    private(set) var newestUnit: Date?

    /// `paths` are relative to `root`; units of other files are ignored.
    init(stores urls: [URL], root: URL, paths: Set<String>) async throws {
        let library = try await IndexStoreLibrary.at(dylibPath: try Self.libraryPath())
        stores = try urls.map { try library.indexStore(at: $0) }
        // The compiler may have seen the project through a symlink (/tmp) or its target (/private/tmp).
        let prefixes = Set([root.path, Self.realPath(root.path)]).map { $0 + "/" }

        for (index, store) in stores.enumerated() {
            for name in store.unitNames(sorted: true).map({ $0.string }) {
                // A build running right now can remove a unit between the listing and the read.
                guard let unit = try? store.unit(named: name), unit.hasMainFile, !unit.isSystemUnit else { continue }
                let file = unit.mainFile.string
                guard let path = prefixes.lazy.filter({ file.hasPrefix($0) })
                    .map({ String(file.dropFirst($0.count)) }).first(where: paths.contains) else { continue }
                let records = unit.dependencies.compactMap { dependency -> String? in
                    dependency.kind == .record && dependency.filePath.string == file ? dependency.name.string : nil
                }
                let date = unit.modificationDate
                newestUnit = max(newestUnit ?? date, date)
                for record in records { units[path, default: []].append(Unit(store: index, date: date, record: record)) }
            }
        }
    }

    func status(of path: String, modified: Date) -> Status {
        guard let units = units[path] else { return .missing }
        return units.contains { $0.date >= modified } ? .current : .stale
    }

    /// What the last build saw, for a file that has changed since.
    func staleOccurrences(in path: String) throws -> [Occurrence] {
        guard let last = units[path]?.map(\.date).max() else { return [] }
        return try occurrences(in: path, since: last)
    }

    /// Every build since `modified`: together the platforms cover the `#if os()` branches.
    func occurrences(in path: String, since modified: Date) throws -> [Occurrence] {
        var seen: Set<String> = []
        return try (units[path] ?? []).filter { $0.date >= modified && seen.insert($0.record).inserted }
            .flatMap { unit in
                try stores[unit.store].record(named: unit.record).occurrences.map { occurrence in
                    let position = occurrence.position
                    return Occurrence(
                        usr: occurrence.symbol.usr.string, name: occurrence.symbol.name.string,
                        position: Position(line: position.line, column: position.column), roles: occurrence.roles,
                        isConstructor: occurrence.symbol.kind == .constructor,
                        overrides: occurrence.relations.compactMap {
                            $0.roles.contains(.overrideOf) ? $0.symbol.usr.string : nil
                        })
                }
            }
    }

    // MARK: Finding stores

    /// Stores in the project's build directories, and those Xcode keeps in DerivedData for its projects.
    static func discover(root: URL, derivedData: URL = URL.libraryDirectory.appending(path: "Developer/Xcode/DerivedData"))
        -> [URL] {
        var found: [URL] = []
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            if isStore(url) {
                found.append(url)
                walker?.skipDescendants()
            } else if [".git", "checkouts", "SourcePackages", "node_modules"].contains(url.lastPathComponent) {
                walker?.skipDescendants()
            }
        }
        // By the project's path, not the folder's name: worktrees of one project share the name.
        let prefixes = Set([root.path, realPath(root.path)]).map { $0 + "/" }
        for folder in (try? FileManager.default.contentsOfDirectory(at: derivedData, includingPropertiesForKeys: nil)) ?? [] {
            let store = folder.appending(path: "Index.noindex/DataStore")
            guard isStore(store), let info = NSDictionary(contentsOf: folder.appending(path: "info.plist")),
                  let workspace = info["WorkspacePath"] as? String,
                  prefixes.contains(where: workspace.hasPrefix) else { continue }
            found.append(store)
        }
        return found
    }

    static func isStore(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path + "/v5/units") }

    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The library of the active toolchain: it reads the format its own compiler writes.
    private static func libraryPath() throws -> URL {
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = ["--find", "swift"]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let swift = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let library = URL(filePath: swift).deletingLastPathComponent().appending(path: "../lib/libIndexStore.dylib")
        guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: library.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: library.path])
        }
        return library.standardizedFileURL
    }
}
