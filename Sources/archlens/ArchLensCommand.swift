import ArchLensCore
import ArgumentParser
import Foundation
import SwiftAnalyzer

@main
struct ArchLens: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "archlens", abstract: "Maps the architecture of a codebase.", subcommands: [Scan.self])
}

struct Scan: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Scan a Swift project and write its graph as JSON.")

    @Argument(help: "The project's directory.", completion: .directory)
    var path: String

    @Option(help: "Where to write the graph.")
    var out = "graph.json"

    @Option(help: "Directories to skip, comma separated: names, or paths inside the project. Hidden ones are always skipped.")
    var exclude = "build,.build,DerivedData"

    func run() throws {
        let start = ContinuousClock.now
        let excluded = Set(exclude.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " /")) })
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let graph = try SwiftSyntaxAnalyzer().analyze(root: root, excluding: excluded)

        let output = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try graph.json().write(to: output, options: .atomic)

        print("\(output.path) (\(ContinuousClock.now - start))")
        print("Nodes: \(graph.nodes.count)")
        for kind in Node.Kind.allCases { print("  \(kind.rawValue): \(graph.nodes.count { $0.kind == kind })") }
        print("Edges: \(graph.edges.count)")
        for kind in Edge.Kind.allCases { print("  \(kind.rawValue): \(graph.edges.count { $0.kind == kind })") }
        for file in graph.metadata.filesWithSyntaxErrors { print("warning: syntax errors in \(file)") }
    }
}
