import ArchLensCore
import ArgumentParser
import Foundation

struct FlowCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "flow", abstract: "Follow a button or function through the code, as Markdown.",
        discussion: "Shows what it calls, step by step, and where that reaches the network, files, other apps or state.")

    @OptionGroup var project: ProjectOptions

    @Argument(help: "A button's text, a function (save, Store.save(_:)), a screen, or a place (Home.swift:42). Default: list the buttons.")
    var symbol: String?

    @Option(help: "How many calls deep to follow.")
    var depth = 6

    @Option(help: "Language of the text.")
    var language = Diff.Language.tr

    @Option(help: "The Markdown file to write. Default: print it.")
    var out: String?

    func validate() throws {
        if depth < 1 { throw ValidationError("--depth must be 1 or more.") }
    }

    func run() async throws {
        let graph = try await project.scan()
        let starts: [(id: String, tap: Int?)] = if let symbol {
            graph.flowStarts(matching: symbol)
        } else {
            graph.nodes.flatMap { node in (node.taps ?? []).indices.map { (node.id, $0) } }
        }
        guard starts.count == 1, symbol != nil, let flow = Flow(from: starts[0].id, tap: starts[0].tap, in: graph, depth: depth) else {
            if let symbol, starts.isEmpty { throw Problem("Nothing here is called \(symbol). Leave the name out to list the buttons.") }
            let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
            if symbol != nil { print("\(starts.count) places match. Use one of these:") }
            for start in starts {
                guard let node = nodes[start.id] else { continue }
                let tap = start.tap.flatMap { node.taps?[$0] }
                // A function has to be named by its id when the name is shared.
                print(tap.map { "\(node.path):\($0.lines.start)  \($0.title.map { "“\($0)” in " } ?? "")\(nodes.label(node.id))" } ?? "\(node.id)  \(node.path):\(node.lineRange?.start ?? 1)")
            }
            return
        }
        let text = flow.markdown(language: language.rawValue)
        guard let out else { return print(text, terminator: "") }
        let file = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file, options: .atomic)
        print(file.path)
    }
}
