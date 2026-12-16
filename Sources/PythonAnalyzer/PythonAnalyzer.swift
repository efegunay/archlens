import ArchLensCore
import Foundation

/// Works from source alone: no Python needed. Follows imports, and the classes of variables where the source says them.
public struct PythonAnalyzer: Analyzer {
    public let name = "tree-sitter"

    public init() {}

    /// Directories with other people's code, or made by tools.
    static let skipped: Set<String> = ["node_modules", "site-packages", "__pycache__", "__pypackages__"]

    public func analyze(root: URL, excluding: Set<String>) async throws -> Graph {
        let all = try Self.files(in: root, excluding: excluding), paths = all.filter { $0.hasSuffix(".py") || $0.hasSuffix(".ipynb") }
        let files = try deepMap(paths) { path in
            let text = String(decoding: try Data(contentsOf: root.appending(path: path)), as: UTF8.self)
            return FactCollector.collect(path: path, tree: PythonTree(path.hasSuffix(".ipynb") ? Notebook.code(text) : text))
        }
        // GitHub's schedules are in a hidden folder.
        let actions = ((try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: ".github/workflows").path)) ?? []).sorted().map { ".github/workflows/" + $0 }
        let starters = (all + actions).filter { Starter.isOne(($0 as NSString).lastPathComponent) }.flatMap { path -> [Starter] in
            let file = root.appending(path: path)
            // A large one holds data, not commands.
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 200_000, let data = try? Data(contentsOf: file) else { return [] }
            return Starter.find(in: String(decoding: data, as: UTF8.self), path: path)
        }
        var linker = Linker(files, commands: Self.commands(in: root), starters: starters)
        linker.link()
        var graph = Graph(metadata: Metadata(root: root.path, language: "python", analyzer: name, filesWithSyntaxErrors: files.filter(\.hasErrors).map(\.path)),
                     nodes: linker.nodes, edges: linker.edges)
        // A list that every program takes from and puts back into carries no work.
        let queues = linker.queues.filter { !linker.pools.contains($0.name) }
        graph.queues = queues.isEmpty ? nil : queues
        return graph
    }

    /// Commands that installing the project gives: `[project.scripts]`, Poetry's, and `console_scripts`.
    static func commands(in root: URL) -> [(name: String, module: [String], function: String)] {
        ["pyproject.toml", "setup.cfg", "setup.py"].flatMap { file -> [(name: String, module: [String], function: String)] in
            guard let text = try? String(contentsOf: root.appending(path: file), encoding: .utf8) else { return [] }
            let start = text.range(of: file == "pyproject.toml" ? "(?m)^\\[(project|tool\\.poetry)\\.scripts\\]" : "console_scripts", options: .regularExpression)
            guard let start else { return [] }
            let rest = text[start.upperBound...], end = file == "setup.py" ? rest.firstIndex(of: "]") : rest.range(of: "\n[")?.lowerBound
            return rest[..<(end ?? rest.endIndex)].matches(of: /([\w.\-]+)["']?\s*=\s*["']?([\w.]+):(\w+)/).map { (String($0.1), $0.2.split(separator: ".").map(String.init), String($0.3)) }
        }
    }

    /// The Python files of a project and those that can start them, without its virtual environments.
    static func files(in root: URL, excluding: Set<String>) throws -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: root.path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: root.path])
        }
        var found: [String] = []
        for case let path as String in walker {
            let name = (path as NSString).lastPathComponent, type = walker.fileAttributes?[.type] as? FileAttributeType
            if type == .typeDirectory {
                if name.hasPrefix(".") || excluding.contains(name) || excluding.contains(path) || skipped.contains(name)
                    || FileManager.default.fileExists(atPath: root.appending(path: path + "/pyvenv.cfg").path) { walker.skipDescendants() }
            } else if type == .typeRegular, name.hasSuffix(".py") || name.hasSuffix(".ipynb") || Starter.isOne(name), !name.hasPrefix("."), !excluding.contains(name), !excluding.contains(path) {
                found.append(path)
            }
        }
        return found.sorted()
    }
}

/// Finds the functions and classes whose code differs between a commit and the working tree.
public enum PythonChanges {
    /// `graph` is a scan of the working tree at `root`.
    public static func read(since base: String, git: Git, root: URL, graph: Graph, excluding: Set<String>) throws -> ChangeSet {
        try SourceChanges.read(since: base, git: git, root: root, graph: graph, excluding: excluding.union(PythonAnalyzer.skipped), parts: parts)
    }

    private static func parts(of source: String, path: String, ids: [String]?) -> [SourceChanges.Part] {
        let tree = PythonTree(source), declarations = FactCollector.collect(path: path, tree: tree).declarations
        var code = Array(repeating: [String](), count: declarations.count + 1), lines = Array(repeating: [Int](), count: declarations.count + 1)
        /// The last one is the file's own code.
        func add(_ text: String, _ line: Int, at byte: UInt32) {
            let place = declarations.lastIndex { $0.bytes.contains(byte) } ?? declarations.count
            code[place].append(text)
            lines[place].append(line)
        }
        func walk(_ node: Syntax) {
            if node.type == "comment" || node.type == "line_continuation" || isDoc(node) { return }
            let parts = node.all
            // Spaces in a text count; what is inside `{}` is in it too.
            if parts.isEmpty || node.type == "string" { if node.end > node.start { add(node.text, node.line, at: node.start) }; return }
            // Moving a line in or out of an `if` changes only its indentation.
            let isBlock = node.type == "block"
            if isBlock { add("{", node.line, at: node.start) }
            parts.forEach(walk)
            if isBlock { add("}", node.endLine, at: node.start) }
        }
        walk(tree.root)
        // Edited between the scan and now: the changes are still right, only their links are missing.
        let known = ids?.count == declarations.count ? ids : nil
        let file = SourceChanges.Part(change: Change(status: .modified, id: ids == nil ? nil : "file:\(path)", name: (path as NSString).lastPathComponent,
                                                     declaration: "file", path: path, line: 1), code: code.last!, lines: lines.last!, parent: nil)
        return [file] + declarations.enumerated().map { index, declaration in
            SourceChanges.Part(change: Change(status: .modified, id: known?[index], name: (declaration.scope + [declaration.shownName]).joined(separator: "."),
                                              declaration: declaration.isClass ? "class" : "def", path: path, line: declaration.lines.start),
                               code: code[index], lines: lines[index], parent: declaration.parent)
        }
    }
}
