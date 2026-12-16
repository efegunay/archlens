import ArchLensCore
import ArgumentParser
import Foundation
import PythonAnalyzer
import SwiftAnalyzer

struct ChangeOptions: ParsableArguments {
    @Option(help: "Show the changes since this commit, uncommitted ones included. Default: since before the last commit.")
    var since: String?

    @Flag(help: "Show uncommitted changes only.")
    var workingTree = false

    @Option(help: "How many steps to follow from a change to the code that uses it.")
    var depth = 3

    func validate() throws {
        if since != nil, workingTree { throw ValidationError("Use --since or --working-tree, not both.") }
        if depth < 1 { throw ValidationError("--depth must be 1 or more.") }
    }

    func base(in git: Git) throws -> String {
        if let since { return try git.commit(since) }
        return try workingTree ? git.commit("HEAD") : git.beforeLastCommit()
    }

    func impact(on graph: Graph, project: ProjectOptions) throws -> Impact {
        let git = Git(root: project.root)
        let read = graph.metadata.language == "python" ? PythonChanges.read : SwiftChanges.read
        let changes = try read(base(in: git), git, project.root, graph, project.excluded)
        return Impact(of: changes, in: graph, depth: depth)
    }
}

struct Diff: AsyncParsableCommand {
    enum Language: String, ExpressibleByArgument, CaseIterable { case en, tr }

    static let configuration = CommandConfiguration(
        abstract: "Show what changed and what it can affect.",
        discussion: "Comments and formatting do not count as changes. The repository is only read.")

    @OptionGroup var project: ProjectOptions
    @OptionGroup var changes: ChangeOptions

    @Option(help: "Language of the summary.")
    var language = Language.tr

    @Flag(help: "Let Claude explain the changes, through the claude command. Sends the changed lines and the list of affected code to Anthropic and uses your Claude plan.")
    var summarize = false

    @Option(help: "Also write everything as JSON to this file.")
    var out: String?

    func run() async throws {
        let graph = try await project.scan()
        let impact = try changes.impact(on: graph, project: project)
        if let out {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            try encoder.encode(impact).write(to: URL(fileURLWithPath: out), options: .atomic)
        }

        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        for commit in impact.changeSet.commits {
            print("\(commit.id) \(commit.subject)" + (commit.coAuthors.isEmpty ? "" : " (with \(commit.coAuthors.joined(separator: ", ")))"))
        }
        print("\n\(impact.summary[language.rawValue] ?? "")")

        section("Changed", impact.changeSet.changes) { change in
            let mark = switch change.status { case .added: "+"; case .modified: "~"; case .deleted: "-" }
            return "\(mark) \(change.declaration == "extension" ? "extension " : "")\(change.name)  \(change.path):\(change.line)"
        }
        section("Screens", impact.screens) { screen in
            "\(nodes[screen.id]?.name ?? screen.id)  \(screen.distance == 0 ? "changed" : "\(screen.distance) step\(screen.distance == 1 ? "" : "s") away")"
        }
        func describe(_ affected: Impact.Affected) -> String {
            let path = affected.path.reversed().map { nodes.label($0) }.joined(separator: " uses ")
            return path + (affected.confirmed ? "" : "  (by name)")
        }
        section("Can be affected", impact.affected.filter { !$0.isTest }, describe)
        let tests = Dictionary(grouping: impact.affected.filter(\.isTest), by: { nodes[$0.id]?.path ?? "" })
        section("Test files that use it", tests.sorted { ($1.value.count, $0.key) < ($0.value.count, $1.key) }) { path, uses in
            "\(path)  (\(uses.count))"
        }

        if summarize { try await explain(impact, in: graph) }
    }

    private func explain(_ impact: Impact, in graph: Graph) async throws {
        guard let request = try SummaryRequest(impact, graph: graph, git: Git(root: project.root)) else {
            return print("\nThere is nothing for Claude to explain.")
        }
        section("Changed lines sent to Claude", request.files) { $0 }
        section("Too large to send", request.leftOut) { $0 }
        print("\nAsking Claude (\(request.text.count.formatted()) characters)…")
        fflush(stdout)
        print("\n" + (try await Claude().answer(to: request.text, instructions: request.instructions[language.rawValue]!)))
    }

    private func section<Item>(_ title: String, _ items: [Item], _ line: (Item) -> String) {
        guard !items.isEmpty else { return }
        print("\n\(title) (\(items.count))")
        for item in items.prefix(25) { print("  \(line(item))") }
        if items.count > 25 { print("  and \(items.count - 25) more (--out writes all)") }
    }
}
