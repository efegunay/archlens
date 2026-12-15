import Foundation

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
        try log(base == Self.emptyTree ? "HEAD" : "\(base)..HEAD", "--", ".")
    }

    /// The last commits, newest first. Of a merge only the side it was merged into.
    public func recent(_ count: Int) throws -> [Commit] { try log("--first-parent", "-n", "\(count)", "HEAD") }

    private func log(_ arguments: String...) throws -> [Commit] {
        let format = "%h%x1f%an%x1f%s%x1f%(trailers:key=Co-Authored-By,valueonly,separator=%x1e)"
        return try text(["log", "--format=" + format] + arguments).split(separator: "\n").map { line in
            let parts = line.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            return Commit(id: parts[0], author: parts[1], subject: parts[2],
                          coAuthors: parts[3].split(separator: "\u{1e}").map {
                              $0.prefix { $0 != "<" }.trimmingCharacters(in: .whitespaces)
                          })
        }
    }

    /// Files that differ between `base` and the working tree, new untracked ones included.
    public func changedFiles(since base: String, matching pattern: String) throws -> [String] {
        let tracked = try text("diff", "--name-only", "--no-renames", "--no-ext-diff", "--relative", "-z", base, "--", pattern)
        let untracked = try text("ls-files", "--others", "--exclude-standard", "-z", "--", pattern)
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
    public func diffs(of paths: Set<String>, since base: String) throws -> [String: String] {
        let options = ["--no-renames", "--no-ext-diff", "--relative", base, "--", "*.swift"]
        let names = try text(["diff", "--name-only", "-z"] + options).split(separator: "\0").map(String.init)
        // Every other line of a diff starts with a space, a sign or another word.
        let blocks = try ("\n" + text(["diff", "--no-color", "--no-textconv"] + options)).components(separatedBy: "\ndiff --git ").dropFirst()
        guard names.count == blocks.count else { throw Failure(message: "The files changed while they were read. Try again.") }
        let tracked = Dictionary(uniqueKeysWithValues: zip(names, blocks))
        return try Dictionary(uniqueKeysWithValues: paths.map { path in
            if let diff = tracked[path] { return (path, "diff --git " + diff + (diff.hasSuffix("\n") ? "" : "\n")) }
            let new = try String(decoding: Data(contentsOf: root.appending(path: path)), as: UTF8.self)
            return (path, "new file \(path)\n" + new.split(separator: "\n", omittingEmptySubsequences: false).map { "+\($0)\n" }.joined())
        })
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
