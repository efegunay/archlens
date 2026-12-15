import ArchLensCore
import Foundation
import SwiftParser
import SwiftSyntax

/// Finds the declarations whose code differs between a commit and the working tree.
public enum SwiftChanges {
    /// `graph` is a scan of the working tree at `root`.
    public static func read(since base: String, git: Git, root: URL, graph: Graph, excluding: Set<String>) throws -> ChangeSet {
        let files = try git.changedFiles(since: base, matching: "*.swift").filter { path in
            let parts = path.split(separator: "/").map(String.init)
            return !parts.indices.contains { index in
                parts[index].hasPrefix(".") || excluding.contains(parts[index])
                    || excluding.contains(parts[...index].joined(separator: "/"))
            }
        }
        // The scan lists a file's declarations in the collector's order.
        let nodes = Dictionary(grouping: graph.nodes.filter { $0.kind != .module && $0.kind != .file }, by: \.path)

        var old: [Part] = [], new: [Part] = []
        for path in files {
            if let source = try git.content(of: path, at: base) { old += parts(of: source, path: path, ids: nil) }
            if let data = try? Data(contentsOf: root.appending(path: path)) {
                new += parts(of: String(decoding: data, as: UTF8.self), path: path, ids: nodes[path]?.map(\.id) ?? [])
            }
        }
        return ChangeSet(base: base, commits: try git.commits(since: base), files: files, changes: compare(old, new))
    }

    /// A declaration with its own code, without the declarations inside it.
    private struct Part {
        var change: Change
        var code: [String]
        /// The declaration around it, as an index in the same list.
        var parent: Int?
    }

    private static func parts(of source: String, path: String, ids: [String]?) -> [Part] {
        let facts = FactCollector.collect(path: path, source: source)
        var parser = Parser(source, maximumNestingLevel: 256)
        let tree = SourceFileSyntax.parse(from: &parser)
        let converter = SourceLocationConverter(fileName: path, tree: tree)

        var code = Array(repeating: [String](), count: facts.declarations.count)
        var loose: [String] = []
        for token in tree.tokens(viewMode: .sourceAccurate) where token.tokenKind != .endOfFile {
            let location = converter.location(for: token.positionAfterSkippingLeadingTrivia)
            let position = Position(line: location.line, column: location.column)
            if let index = facts.declarations.lastIndex(where: { $0.start <= position && position < $0.end }) {
                code[index].append(token.text)
            } else {
                loose.append(token.text)
            }
        }
        // Edited between the scan and now: the changes are still right, only their links are missing.
        let known = ids?.count == facts.declarations.count ? ids : nil
        let file = Part(change: Change(status: .modified, id: ids == nil ? nil : "file:\(path)",
                                       name: (path as NSString).lastPathComponent, declaration: "file", path: path, line: 1),
                        code: loose, parent: nil)
        return [file] + facts.declarations.enumerated().map { index, declaration in
            Part(change: Change(status: .modified, id: known?[index],
                                name: (declaration.scope + [declaration.name]).joined(separator: "."),
                                declaration: declaration.keyword, path: path, line: declaration.lines.start),
                 code: code[index], parent: declaration.parent)
        }
    }

    private static func compare(_ old: [Part], _ new: [Part]) -> [Change] {
        var before: [Int?] = Array(repeating: nil, count: new.count)
        var free = Set(old.indices)
        /// Pairs what is left by `key`, in order.
        func pair(_ key: (Part) -> [String]) {
            var waiting = Dictionary(grouping: free.sorted(), by: { key(old[$0]) })
            for index in new.indices where before[index] == nil {
                guard let match = waiting[key(new[index])]?.first else { continue }
                waiting[key(new[index])]?.removeFirst()
                before[index] = match
                free.remove(match)
            }
        }
        func name(_ part: Part) -> [String] { [part.change.declaration, part.change.name] }
        // Unchanged overloads first, so that the rest pair up; then declarations moved to another file.
        pair { [$0.change.path] + name($0) + $0.code }
        pair { [$0.change.path] + name($0) }
        pair { name($0) + $0.code }
        // A changed signature: callers care that it is the same function.
        pair { [$0.change.path, $0.change.declaration, String($0.change.name.prefix { $0 != "(" })] }

        var changes: [Change] = []
        var added: Set<Int> = [], start = 0
        for (index, part) in new.enumerated() {
            if part.change.declaration == "file" { start = index }
            var change = part.change
            if let match = before[index] {
                guard old[match].code != part.code else { continue }
            } else {
                change.status = .added
                added.insert(index)
                // A new type stands for everything in it.
                if let parent = part.parent, added.contains(start + 1 + parent) { continue }
                if change.declaration == "file" { continue }
            }
            changes.append(change)
        }
        start = 0
        for (index, part) in old.enumerated() {
            if part.change.declaration == "file" { start = index }
            guard free.contains(index), part.change.declaration != "file" else { continue }
            if let parent = part.parent, free.contains(start + 1 + parent) { continue }
            var change = part.change
            change.status = .deleted
            changes.append(change)
        }
        return changes.sorted { ($0.path, $0.line, $0.name) < ($1.path, $1.line, $1.name) }
    }
}
