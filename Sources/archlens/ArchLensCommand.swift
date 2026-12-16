import ArchLensCore
import ArgumentParser
import Foundation
import PythonAnalyzer
import SwiftAnalyzer

@main
struct ArchLens: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "archlens", abstract: "Maps the architecture of a codebase.", subcommands: [Scan.self, Serve.self, Diff.self, TourCommand.self, FlowCommand.self, Describe.self, Read.self])
}

struct ProjectOptions: ParsableArguments {
    @Argument(help: "The project's directory.", completion: .directory)
    var path = "."

    @Option(help: "Directories to skip, comma separated: names, or paths inside the project. Hidden ones are always skipped.")
    var exclude = "build,.build,DerivedData"

    @Option(help: "The compiler's index (Index.noindex/DataStore). Default: the ones of the project's own builds.",
            completion: .directory)
    var indexStore: String?

    var root: URL { URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL }
    var excluded: Set<String> {
        Set(exclude.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " /")) })
    }

    func scan() async throws -> Graph {
        if indexStore == nil, Language(of: root, excluding: excluded) == .python { return try await PythonAnalyzer().analyze(root: root, excluding: excluded) }
        let stores = indexStore.map { [URL(fileURLWithPath: $0, isDirectory: true)] }
            ?? IndexStoreAnalyzer.discoverStores(root: root)
        let copy = indexStore == nil ? FreshIndex.copy(of: root) : nil
        let analyzer: any Analyzer = stores.isEmpty && copy == nil ? SwiftSyntaxAnalyzer() : try IndexStoreAnalyzer(stores: stores, copy: copy)
        return try await analyzer.analyze(root: root, excluding: excluded)
    }
}

struct Scan: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Scan a Swift or Python project and write its graph as JSON.")

    @OptionGroup var project: ProjectOptions

    @Option(help: "Where to write the graph.")
    var out = "graph.json"

    func run() async throws {
        let start = ContinuousClock.now
        let graph = try await project.scan()

        let output = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try graph.json().write(to: output, options: .atomic)

        print("\(output.path) (\(ContinuousClock.now - start))")
        print("Nodes: \(graph.nodes.count)")
        for kind in Node.Kind.allCases { print("  \(kind.rawValue): \(graph.nodes.count { $0.kind == kind })") }
        print("Edges: \(graph.edges.count)")
        for kind in Edge.Kind.allCases { print("  \(kind.rawValue): \(graph.edges.count { $0.kind == kind })") }
        if graph.metadata.language == "swift" { report(graph.metadata.index) }
        for file in graph.metadata.filesWithSyntaxErrors { print("warning: syntax errors in \(file)") }
    }

    private func report(_ index: IndexInfo?) {
        guard let index else {
            print("No index found: calls and references are matched by name. Build the project once to resolve them.")
            return
        }
        for store in index.stores { print("Index: \(store)") }
        if let built = index.newestIndex, let edited = index.newestSource {
            print("  last build \(built.formatted()), last edit \(edited.formatted())")
        }
        print("  files: \(index.indexedFiles) current, \(index.staleFiles.count) stale, \(index.missingFiles.count) not indexed")
        if !index.staleFiles.isEmpty {
            print("warning: changed since the last build, matched by name until you build again:")
            for file in index.staleFiles { print("  \(file)") }
        }
    }
}
