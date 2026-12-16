import Foundation

/// What happened to a project lately, to choose a commit from.
public struct History: Encodable, Sendable {
    public struct Entry: Encodable, Sendable {
        public var id: String
        public var author: String
        /// ISO 8601, with the author's time zone.
        public var date: String
        public var subject: String
        /// Written with Claude, as the author or a `Co-Authored-By` says.
        public var ai: Bool
        /// Only the files of the project, when it is a part of a repository.
        public var files: [String]
    }

    /// A branch with commits that `HEAD` does not have.
    public struct Branch: Encodable, Sendable {
        public var name: String
        public var tip: String
        /// The entry it starts from.
        public var base: String
        public var count: Int
        public var author: String
        public var date: String
        public var subject: String
        /// The entry that brought its work in as one commit.
        public var mergedAs: String?
    }

    /// Newest first. Of a merge only the side it was merged into.
    public var commits: [Entry]
    /// What the oldest of them is compared with.
    public var before: String
    public var branches: [Branch]
}

/// Reads a repository; never writes to it.
public struct Git: Sendable {
    public struct Failure: LocalizedError {
        var message: String
        public var errorDescription: String? { message }
    }

    private let root: URL
    /// What a repository's first commit is compared with.
    private static let emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

    public init(root: URL) { self.root = root }

    /// The full id of `name`, such as a branch or `HEAD~3`.
    public func commit(_ name: String) throws -> String {
        if name == Self.emptyTree { return name }
        // `--end-of-options`: a name that starts with a dash is not an option.
        do {
            return try text("rev-parse", "--verify", "--quiet", "--end-of-options", name + "^{commit}")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } catch let failure as Failure where failure.message.isEmpty {
            throw Failure(message: "There is no commit called \(name).")
        }
    }

    /// The commit before the last one, or nothing at all when there is only one.
    public func beforeLastCommit() throws -> String {
        _ = try commit("HEAD")
        return (try? commit("HEAD^")) ?? Self.emptyTree
    }

    public func commits(since base: String) throws -> [Commit] {
        let format = "%h%x1f%an%x1f%s%x1f%(trailers:key=Co-Authored-By,valueonly,separator=%x1e)"
        return try text("log", "--format=" + format, base == Self.emptyTree ? "HEAD" : "\(base)..HEAD", "--", ".").split(separator: "\n").map { line in
            let parts = line.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            return Commit(id: parts[0], author: parts[1], subject: parts[2],
                          coAuthors: parts[3].split(separator: "\u{1e}").map {
                              $0.prefix { $0 != "<" }.trimmingCharacters(in: .whitespaces)
                          })
        }
    }

    /// The last commits, and the branches that start from one of them.
    public func history(_ count: Int) throws -> History {
        let format = "%x1d%h%x1f%an%x1f%aI%x1f%s%x1f%(trailers:key=Co-Authored-By,valueonly,separator=%x1e)"
        let commits = try text("-c", "core.quotePath=false", "log", "--first-parent", "--name-only", "--no-renames", "--relative", "-n", "\(count)", "--format=" + format, "HEAD")
            .split(separator: "\u{1d}").map { block in
                let lines = block.split(separator: "\n").map(String.init)
                let parts = lines[0].split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
                return History.Entry(id: parts[0], author: parts[1], date: parts[2], subject: parts[3],
                                     ai: (parts[1] + parts[4]).localizedCaseInsensitiveContains("claude"), files: Array(lines.dropFirst()))
            }
        guard let oldest = commits.last?.id else { throw Failure(message: "There are no commits yet.") }
        return History(commits: commits, before: (try? commit(oldest + "^")) ?? Self.emptyTree, branches: try branches(from: commits))
    }

    private func branches(from commits: [History.Entry]) throws -> [History.Branch] {
        let upstream = try? text("rev-parse", "--symbolic-full-name", "@{upstream}").trimmingCharacters(in: .whitespacesAndNewlines)
        // shortcut: the 40 newest, three git processes each; read all in one when a project needs more.
        let refs = try text("for-each-ref", "--contains=" + commits[commits.count - 1].id, "--no-merged=HEAD", "--sort=-committerdate", "--count=40",
                            "--format=%(refname)%1f%(objectname)%1f%(symref)", "refs/heads", "refs/remotes")
        // The same branch here and on the server is one.
        var seen: Set<String> = []
        return try refs.split(separator: "\n").map { $0.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init) }
            .filter { $0[2].isEmpty && $0[0] != upstream }
            .sorted { $0[0].hasPrefix("refs/heads/") && !$1[0].hasPrefix("refs/heads/") }
            .compactMap { ref in
                guard seen.insert(ref[1]).inserted else { return nil }
                let base = try text("merge-base", "HEAD", ref[1])
                guard let start = commits.firstIndex(where: { base.hasPrefix($0.id) }) else { return nil }
                let own = try text("log", "--format=%h%x1f%an%x1f%aI%x1f%s", "HEAD..\(ref[1])").split(separator: "\n")
                    .map { $0.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init) }
                let subjects = Set(own.map { $0[3] })
                let files = Set(try text("-c", "core.quotePath=false", "diff", "--name-only", "--no-renames", "--no-ext-diff", "--relative", "HEAD...\(ref[1])").split(separator: "\n").map(String.init))
                // A squash merge keeps a subject and adds the number of the pull request. One without all files took only a part of the branch.
                let merged = commits[..<start].first { subjects.contains($0.subject.replacing(/\ \(#\d+\)$/, with: "")) && files.isSubset(of: $0.files) }
                return History.Branch(name: ref[0].split(separator: "/").dropFirst(ref[0].hasPrefix("refs/heads/") ? 2 : 3).joined(separator: "/"),
                                      tip: own[0][0], base: commits[start].id, count: own.count, author: own[0][1], date: own[0][2], subject: own[0][3], mergedAs: merged?.id)
            }
    }

    /// Files that differ between `base` and the working tree, new untracked ones included.
    public func changedFiles(since base: String, matching patterns: [String]) throws -> [String] {
        let tracked = try text(["diff", "--name-only", "--no-renames", "--no-ext-diff", "--relative", "-z", base, "--"] + patterns)
        let untracked = try text(["ls-files", "--others", "--exclude-standard", "-z", "--"] + patterns)
        return (tracked + untracked).split(separator: "\0").map(String.init)
    }

    /// The contents of `paths` at `commit`, without the ones that did not exist. One process for all: a change can touch thousands of files.
    public func contents(of paths: [String], at commit: String) throws -> [String: String] {
        guard commit != Self.emptyTree else { return [:] }
        // A name with a line break would shift every answer after it.
        let paths = paths.filter { !$0.contains("\n") }
        let output = try data(["cat-file", "--batch"], input: Data(paths.map { "\(commit):./\($0)\n" }.joined().utf8))
        var found: [String: String] = [:], place = output.startIndex
        for path in paths {
            // `<id> blob <size>`, a line break, the content, a line break; or `<name> missing`.
            guard let end = output[place...].firstIndex(of: 10) else { break }
            let header = String(decoding: output[place..<end], as: UTF8.self).split(separator: " ")
            place = end + 1
            guard header.last != "missing", let size = header.last.flatMap({ Int($0) }), output.endIndex - place >= size else { continue }
            if header.dropLast().last == "blob" { found[path] = String(decoding: output[place..<place + size], as: UTF8.self) }
            place += size + 1
        }
        return found
    }

    /// The changed lines of each file. A file git does not track yet is all new.
    public func diffs(of paths: Set<String>, since base: String, matching patterns: [String]) throws -> [String: String] {
        let options = ["--no-renames", "--no-ext-diff", "--relative", base, "--"] + patterns
        let names = try text(["diff", "--name-only", "-z"] + options).split(separator: "\0").map(String.init)
        // Swift reads a Windows line break as one character, which is not a "\n".
        func unix(_ text: String) -> String { text.replacingOccurrences(of: "\r\n", with: "\n") }
        // Every other line of a diff starts with a space, a sign or another word.
        let blocks = try ("\n" + unix(text(["diff", "--no-color", "--no-textconv"] + options))).components(separatedBy: "\ndiff --git ").dropFirst()
        guard names.count == blocks.count else { throw Failure(message: "The files changed while they were read. Try again.") }
        let tracked = Dictionary(uniqueKeysWithValues: zip(names, blocks))
        return try Dictionary(uniqueKeysWithValues: paths.map { path in
            if let diff = tracked[path] { return (path, "diff --git " + diff + (diff.hasSuffix("\n") ? "" : "\n")) }
            let new = try unix(String(decoding: Data(contentsOf: root.appending(path: path)), as: UTF8.self))
            // The line break at the end does not start another line.
            return (path, "new file \(path)\n" + new.split(separator: "\n", omittingEmptySubsequences: false).dropLast(new.hasSuffix("\n") ? 1 : 0).map { "+\($0)\n" }.joined())
        })
    }

    /// How many lines a diff from `diffs` adds and removes.
    public static func lineCounts(_ diff: String) -> [Int] {
        // What comes before the first place also has lines with these signs. A file git does not track has no places.
        let isNew = diff.hasPrefix("new file "), lines = diff.split(separator: "\n").drop { !isNew && !$0.hasPrefix("@@ ") }
        return [lines.count { $0.hasPrefix("+") }, lines.count { $0.hasPrefix("-") }]
    }

    private func text(_ arguments: String...) throws -> String { try text(arguments) }

    private func text(_ arguments: [String]) throws -> String { String(decoding: try data(arguments), as: UTF8.self) }

    private func data(_ arguments: [String], input: Data? = nil) throws -> Data {
        let process = Process(), output = Pipe(), errors = Pipe(), given = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-C", root.path] + arguments
        // Without it, `git diff` may rewrite the repository's index.
        process.environment = ProcessInfo.processInfo.environment.merging(["GIT_OPTIONAL_LOCKS": "0"]) { $1 }
        process.standardOutput = output
        process.standardError = errors
        if input != nil {
            process.standardInput = given
            // A git that stops early is an error to report, not a signal that ends this program.
            _ = fcntl(given.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }
        try process.run()
        // On its own thread: git answers while it still reads, and both pipes are small.
        if let input { Thread.detachNewThread { try? given.fileHandleForWriting.write(contentsOf: input); try? given.fileHandleForWriting.close() } }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(message: message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }
}
