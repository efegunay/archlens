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

    /// The content of `path` at `commit`; nil when it did not exist.
    public func content(of path: String, at commit: String) throws -> String? {
        guard try !text("ls-tree", "-z", "--name-only", commit, "--", path).isEmpty else { return nil }
        return try text("show", "--no-textconv", "\(commit):./\(path)")
    }

    /// The changed lines of one file. A file git does not track yet is all new.
    public func diff(of path: String, since base: String) throws -> String {
        let diff = try text("diff", "--no-color", "--no-renames", "--no-ext-diff", "--no-textconv", "--relative", base, "--", path)
        guard diff.isEmpty else { return diff }
        let new = try String(decoding: Data(contentsOf: root.appending(path: path)), as: UTF8.self)
        return "new file \(path)\n" + new.split(separator: "\n", omittingEmptySubsequences: false).map { "+\($0)\n" }.joined()
    }

    private func text(_ arguments: String...) throws -> String { try text(arguments) }

    private func text(_ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-C", root.path] + arguments
        // Without it, `git diff` may rewrite the repository's index.
        process.environment = ProcessInfo.processInfo.environment.merging(["GIT_OPTIONAL_LOCKS": "0"]) { $1 }
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(message: message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(decoding: data, as: UTF8.self)
    }
}
