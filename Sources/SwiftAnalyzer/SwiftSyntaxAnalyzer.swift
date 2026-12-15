import ArchLensCore
import Foundation

/// Works from source alone: no build needed, names matched by spelling and scope, not by the compiler.
public struct SwiftSyntaxAnalyzer: Analyzer {
    public let name = "swift-syntax"

    public init() {}

    // shortcut: one file at a time, use several of these threads if scans get slow.
    public func analyze(root: URL, excluding: Set<String>) async throws -> Graph {
        try link(root: root, excluding: excluding).graph(root: root, analyzer: name)
    }

    func link(root: URL, excluding: Set<String>) throws -> Linker {
        // The parser recurses deeply: the 512 KB stack of a background thread is too small.
        nonisolated(unsafe) var result: Result<Linker, any Error>!
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            result = Result { try scan(root: root, excluding: excluding) }
            done.signal()
        }
        thread.stackSize = 256 << 20
        thread.start()
        done.wait()
        return try result.get()
    }

    private func scan(root: URL, excluding: Set<String>) throws -> Linker {
        guard let walker = FileManager.default.enumerator(atPath: root.path),
              (try root.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: root.path])
        }
        var sources: [String] = [], manifests: [String] = [], projects: [String] = [], written: [String] = []
        for case let path as String in walker {
            let name = (path as NSString).lastPathComponent
            let type = walker.fileAttributes?[.type] as? FileAttributeType
            if name.hasPrefix(".") || excluding.contains(name) || excluding.contains(path) {
                // On a file (.DS_Store) this would skip the rest of its directory.
                if type == .typeDirectory { walker.skipDescendants() }
            } else if type == .typeDirectory, name.hasSuffix(".xcodeproj") {
                projects.append(path)
                walker.skipDescendants()
            } else if name.hasSuffix(".swift"), type == .typeRegular {
                sources.append(path)
                if name == "Package.swift" { manifests.append(path) }
            } else if ProjectTexts.isSource(name), type == .typeRegular {
                written.append(path)
            }
        }

        let modules = try ModuleMap(root: root, manifests: manifests.sorted(), projects: projects.sorted())
        var texts = ProjectTexts()
        for path in written.sorted() { if let data = try? Data(contentsOf: root.appending(path: path)) { texts.add(data, path: path) } }
        let files = try sources.sorted().map { path in
            let source = String(decoding: try Data(contentsOf: root.appending(path: path)), as: UTF8.self)
            return (facts: FactCollector.collect(path: path, source: source, texts: texts), module: modules.module(of: path))
        }
        var linker = Linker(files: files)
        linker.link()
        return linker
    }
}
