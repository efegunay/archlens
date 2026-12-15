import ArchLensCore
import ArgumentParser
import Foundation

struct TourCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tour", abstract: "Write a short guide to the project as Markdown.",
        discussion: "Made from the map alone; nothing leaves this Mac.")

    @OptionGroup var project: ProjectOptions

    @Option(help: "Language of the guide.")
    var language = Diff.Language.tr

    @Option(help: "The Markdown file to write. Default: print it.")
    var out: String?

    func run() async throws {
        let graph = try await project.scan()
        let tour = Tour(graph, plain: Plain(graph)).markdown(project: project.root.lastPathComponent, language: language.rawValue)
        guard let out else { return print(tour, terminator: "") }
        let file = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(tour.utf8).write(to: file, options: .atomic)
        print(file.path)
    }
}
