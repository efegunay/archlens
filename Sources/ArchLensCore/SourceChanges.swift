import Foundation

/// Finds the declarations whose code differs between a commit and the working tree, in any language.
package enum SourceChanges {
    /// `graph` is a scan of the working tree at `root`. `parts` splits a file's source: the file itself first, then its declarations
    /// in the order of the scan, with these ids (nil for a file that is not in the working tree).
    package static func read(since base: String, git: Git, root: URL, graph: Graph, excluding: Set<String>,
                             parts: @escaping (_ source: String, _ path: String, _ ids: [String]?) -> [Part]) throws -> ChangeSet {
        let files = try git.changedFiles(since: base, matching: graph.metadata.sourcePatterns).filter { path in
            let parts = path.split(separator: "/").map(String.init)
            return !parts.indices.contains { index in
                parts[index].hasPrefix(".") || excluding.contains(parts[index])
                    || excluding.contains(parts[...index].joined(separator: "/"))
            }
        }
        // The scan lists a file's declarations in the collector's order.
        let nodes = Dictionary(grouping: graph.nodes.filter { $0.kind != .module && $0.kind != .file }, by: \.path)

        var old: [Part] = [], new: [Part] = []
        let before = try git.contents(of: files, at: base)
        for (was, now) in try deepMap(files, { path in
            (before[path].map { parts($0, path, nil) } ?? [],
             (try? Data(contentsOf: root.appending(path: path))).map {
                 parts(String(decoding: $0, as: UTF8.self), path, nodes[path]?.map(\.id) ?? [])
             } ?? [])
        }) {
            old += was
            new += now
        }
        return ChangeSet(base: base, commits: try git.commits(since: base), files: files, changes: compare(old, new))
    }

    /// A declaration with its own code, without the declarations inside it.
    package struct Part {
        var change: Change
        var code: [String]
        /// The line of each piece of code.
        var lines: [Int]
        /// The declaration around it, as an index among the file's declarations.
        var parent: Int?

        package init(change: Change, code: [String], lines: [Int], parent: Int?) {
            (self.change, self.code, self.lines, self.parent) = (change, code, lines, parent)
        }
    }

    /// Compares line by line: a word that moved within a line does not matter, and it is fast for long files.
    private static func differing(_ new: Part, from old: Part) -> [Int] {
        func rows(_ part: Part) -> [(line: Int, code: [String])] {
            var rows: [(line: Int, code: [String])] = []
            for (token, line) in zip(part.code, part.lines) {
                if rows.last?.line == line { rows[rows.count - 1].code.append(token) } else { rows.append((line, [token])) }
            }
            return rows
        }
        let before = rows(old), after = rows(new), difference = after.map(\.code).difference(from: before.map(\.code))
        var inserted: Set<Int> = [], removed: Set<Int> = [], lines: Set<Int> = []
        for case .insert(let offset, _, _) in difference { inserted.insert(offset); lines.insert(after[offset].line) }
        for case .remove(let offset, _, _) in difference { removed.insert(offset) }
        // Walks both at once, to find the line that follows each removed one.
        var row = 0
        for offset in before.indices {
            while inserted.contains(row) { row += 1 }
            if removed.contains(offset) { if let next = after.indices.contains(row) ? after[row] : after.last { lines.insert(next.line) } } else { row += 1 }
        }
        return lines.sorted()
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
                change.lines = differing(part, from: old[match])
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
