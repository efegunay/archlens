import ArchLensCore
import Foundation

/// Works from source alone: no build needed, names matched by spelling and scope, not by the compiler.
public struct SwiftSyntaxAnalyzer: Analyzer {
    public let name = "swift-syntax"

    public init() {}

    public func analyze(root: URL, excluding: Set<String>) async throws -> Graph {
        try link(root: root, excluding: excluding).graph(root: root, analyzer: name)
    }

    func link(root: URL, excluding: Set<String>) throws -> Linker {
        try deepMap([root]) { try scan(root: $0, excluding: excluding) }[0]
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
            } else if name.hasSuffix(".swift") || ObjCReader.isSource(name), type == .typeRegular {
                sources.append(path)
                if name == "Package.swift" { manifests.append(path) }
            } else if ProjectTexts.isSource(name), type == .typeRegular {
                written.append(path)
            }
        }

        let modules = try ModuleMap(root: root, manifests: manifests.sorted(), projects: projects.sorted())
        var texts = ProjectTexts()
        for path in written.sorted() { if let data = try? Data(contentsOf: root.appending(path: path)) { texts.add(data, path: path) } }
        let read = Self.memory.read(root, texts)
        let files = try deepMap(sources.sorted()) { [texts] path in
            let source = try Data(contentsOf: root.appending(path: path))
            if let known = read[path], known.source == source { return (path, known) }
            return (path, Memory.File(source: source, facts: ObjCReader.isSource(path) ? ObjCReader.collect(path: path, source: String(decoding: source, as: UTF8.self), texts: texts) : FactCollector.collect(path: path, source: String(decoding: source, as: UTF8.self), texts: texts)))
        }
        Self.memory.keep(Dictionary(uniqueKeysWithValues: files), root, texts)
        var linker = Linker(files: files.map { (facts: $0.1.facts, module: modules.module(of: $0.0)) }, segues: texts.segues)
        linker.link()
        return linker
    }

    private static let memory = Memory()

    /// The files of the last scan: the next one reads only what changed. The facts depend on the project's texts too.
    private final class Memory: @unchecked Sendable {
        struct File { var source: Data, facts: FileFacts }
        private let lock = NSLock()
        private var last: (root: URL, texts: ProjectTexts, files: [String: File])?

        func read(_ root: URL, _ texts: ProjectTexts) -> [String: File] {
            lock.withLock { last?.root == root && last?.texts == texts ? last!.files : [:] }
        }
        func keep(_ files: [String: File], _ root: URL, _ texts: ProjectTexts) { lock.withLock { last = (root, texts, files) } }
    }
}
