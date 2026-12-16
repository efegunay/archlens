@testable import ArchLensCore
import Foundation
import Testing
@testable import SwiftAnalyzer

private func graph(_ files: [String: String]) async throws -> Graph {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-platform-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    for (path, source) in files {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: url)
    }
    return try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: [])
}

private let app = [
    "App/Base.swift": "import UIKit\nclass BaseController: UITableViewController {}",
    "App/Editor.swift": """
        import UIKit
        class EditorViewController: BaseController {
            let saveButton = UIButton()
            override func viewDidLoad() {
                saveButton.addTarget(self, action: #selector(didTapSaveButton(_:)), for: .touchUpInside)
                navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(close))
                let item = UIBarButtonItem(image: UIImage(systemName: "plus"), style: .plain, target: self, action: #selector(addPage))
                let menu = UIAction(title: NSLocalizedString("menu-title", value: "Share Page", comment: "")) { _ in self.share() }
            }
            @objc func didTapSaveButton(_ sender: Any) { store() }
            @objc func close() {}
            @objc func addPage() { present(PageController(), animated: true) }
            @IBAction func print(_ sender: Any) { share() }
            @IBAction func zoomClicked(_ sender: Any) { }
            func share() { let page = PageController(); navigationController?.pushViewController(page, animated: true) }
            func store() {}
        }
        class PageController: UIViewController {}
        class Loader: NSObject {}
        class Results: NSFetchedResultsController {}
        """,
    "App/AppDelegate.swift": "import UIKit\n@main class AppDelegate: UIResponder, UIApplicationDelegate {}",
    "App/Base.lproj/Main.storyboard": """
        <document><button><state key="normal" title="Print Page"/><connections><action selector="print:" destination="x"/></connections></button>
        <button><buttonCell title="In"/><connections><action selector="zoomClicked:"/></connections></button><menuItem title="Out"><connections><action selector="zoomClicked:"/></connections></menuItem></document>
        """,
]

@Test func findsUIKitScreensAndButtons() async throws {
    let graph = try await graph(app), plain = Plain(graph, readme: nil)
    #expect(Set(graph.nodes.filter { $0.kind == .screen }.map(\.name)) == ["BaseController", "EditorViewController", "PageController"])
    #expect(graph.edges.filter { $0.kind == .navigates }.map(\.to) == ["type:App/PageController"])
    #expect(plain.names["type:App/EditorViewController"] == "Editor")
    #expect(plain.apps.map(\.isApp) == [true])

    let editor = "type:App/EditorViewController", setUp = try #require(graph.nodes.first { $0.name == "viewDidLoad()" })
    #expect(plain.taps[setUp.id] == ["Save", "Done", "Add page", "Share Page"])
    #expect(setUp.taps?[2].hint == .init(trigger: "selector", icon: "plus", action: "addPage()"))
    // The title in the storyboard; two different ones say less than the function's name.
    #expect(graph.nodes.filter { $0.parent == editor && $0.name.contains("_:") && $0.taps != nil }.compactMap { plain.taps[$0.id] } == [["Print Page"], ["Zoom"]])

    let save = try #require(Flow(from: setUp.id, tap: 0, in: graph))
    #expect(save.start.steps.first.map { "\($0)".contains("didTapSaveButton") } == true)
}

@Test func readsTranslatedTitles() async throws {
    let graph = try await graph([
        "App/A.swift": """
            import SwiftUI
            struct Bar: View { var body: some View {
                Button("bar.save") { save() }
                Button { save() } label: { Label("bar.count", systemImage: "star") }
                Button("chevron.up") { save() }
            } }
            """,
        "App/Localizable.xcstrings": #"{"sourceLanguage":"en","version":"1.0","strings":{"bar.save":{"localizations":{"en":{"stringUnit":{"state":"translated","value":"Save"}},"tr":{"stringUnit":{"state":"translated","value":"Kaydet"}}}},"other":{}}}"#,
        "App/en.lproj/Localizable.strings": "\"bar.count\" = \"%1$@ of %d\";",
    ])
    #expect(graph.nodes.first { $0.name == "Bar" }?.taps?.map(\.title) == ["Save", "… of …", nil])
}

@Test func readsManyFilesOfACommitAtOnce() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-batch-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let code = root.appending(path: "App code")
    try FileManager.default.createDirectory(at: code, withIntermediateDirectories: true)
    func run(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-C", root.path, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + arguments
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
    try run("init", "-q")
    // More than a pipe holds, in both directions.
    let paths = (0..<3000).map { "A long enough name to fill the pipe, number \($0).swift" }
    for (index, path) in paths.enumerated() { try Data("let ğ = \(index)\n\n".utf8).write(to: code.appending(path: path)) }
    try run("add", "-A")
    try run("commit", "-q", "-m", "one")
    let git = Git(root: code), found = try git.contents(of: paths + ["None.swift"], at: "HEAD")
    #expect(found.count == 3000 && found[paths[0]] == "let ğ = 0\n\n" && found[paths[2999]] == "let ğ = 2999\n\n")

    try Data("let ğ = 7\ndiff --git a b\n".utf8).write(to: code.appending(path: paths[0]))
    try FileManager.default.removeItem(at: code.appending(path: paths[1]))
    try Data("new".utf8).write(to: code.appending(path: "New.swift"))
    let diffs = try git.diffs(of: [paths[0], paths[1], "New.swift"], since: "HEAD", matching: ["*.swift"])
    #expect(diffs[paths[0]]?.contains("+let ğ = 7\n+diff --git a b") == true)
    #expect(diffs[paths[1]]?.contains("-let ğ = 1\n") == true && diffs[paths[1]]?.hasPrefix("diff --git ") == true)
    #expect(diffs["New.swift"] == "new file New.swift\n+new\n")
    #expect(Git.lineCounts(diffs[paths[0]]!) == [2, 2] && Git.lineCounts(diffs[paths[1]]!) == [0, 2])
    try Data("- a\n\n+ b\n".utf8).write(to: code.appending(path: "New.swift"))
    let new = try git.diffs(of: ["New.swift"], since: "HEAD", matching: ["*.swift"])
    #expect(new["New.swift"] == "new file New.swift\n+- a\n+\n++ b\n" && Git.lineCounts(new["New.swift"]!) == [3, 0])
    // Git's own text for a new file says "new file" too.
    try run("add", "-A")
    let added = try git.diffs(of: ["New.swift"], since: "HEAD", matching: ["*.swift"])
    #expect(Git.lineCounts(added["New.swift"]!) == [3, 0])
    // Windows line breaks, right before the next file.
    try Data("let ğ = 7\r\nlet a = 1\r\n".utf8).write(to: code.appending(path: paths[0]))
    try Data("a\r\nb\r\n".utf8).write(to: code.appending(path: "Other.swift"))
    let windows = try git.diffs(of: [paths[0], paths[1], "Other.swift"], since: "HEAD", matching: ["*.swift"])
    #expect(windows.mapValues(Git.lineCounts) == [paths[0]: [2, 2], paths[1]: [0, 2], "Other.swift": [2, 0]])
}
