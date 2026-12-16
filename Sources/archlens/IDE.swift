import AppKit

/// An app on this Mac that opens code.
struct IDE: Encodable {
    enum Kind { case xcode, code(String), zed, jetBrains(String) }

    var id: String
    var name: String
    var kind: Kind
    var app = URL(filePath: "/")

    private enum CodingKeys: CodingKey { case id, name }

    /// By bundle identifier, in the order to show them.
    /// shortcut: a fixed list, add a line when someone uses another IDE.
    private static let known = [
        IDE(id: "com.apple.dt.Xcode", name: "Xcode", kind: .xcode),
        IDE(id: "com.microsoft.VSCode", name: "VS Code", kind: .code("code")),
        IDE(id: "com.todesktop.230313mzl4w4u92", name: "Cursor", kind: .code("cursor")),
        IDE(id: "com.exafunction.windsurf", name: "Windsurf", kind: .code("windsurf")),
        IDE(id: "com.google.antigravity-ide", name: "Antigravity IDE", kind: .code("antigravity-ide")),
        IDE(id: "dev.zed.Zed", name: "Zed", kind: .zed),
        IDE(id: "com.jetbrains.pycharm", name: "PyCharm", kind: .jetBrains("pycharm")),
        IDE(id: "com.jetbrains.pycharm.ce", name: "PyCharm CE", kind: .jetBrains("pycharm")),
        IDE(id: "com.jetbrains.intellij", name: "IntelliJ IDEA", kind: .jetBrains("idea")),
        IDE(id: "com.jetbrains.intellij.ce", name: "IntelliJ IDEA CE", kind: .jetBrains("idea")),
        IDE(id: "com.jetbrains.WebStorm", name: "WebStorm", kind: .jetBrains("webstorm")),
        IDE(id: "com.jetbrains.CLion", name: "CLion", kind: .jetBrains("clion")),
        IDE(id: "com.jetbrains.goland", name: "GoLand", kind: .jetBrains("goland")),
        IDE(id: "com.jetbrains.PhpStorm", name: "PhpStorm", kind: .jetBrains("phpstorm")),
        IDE(id: "com.jetbrains.rubymine", name: "RubyMine", kind: .jetBrains("rubymine")),
        IDE(id: "com.jetbrains.rider", name: "Rider", kind: .jetBrains("rider")),
        IDE(id: "com.jetbrains.rustrover", name: "RustRover", kind: .jetBrains("rustrover")),
    ]

    /// The installed ones, the best for the language first. Never empty: without any, Xcode says what is missing.
    static func installed(for language: String) -> [IDE] {
        let found = known.compactMap { ide -> IDE? in
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ide.id) else { return nil }
            var ide = ide
            ide.app = app
            return ide
        }
        let best = language == "python" ? ["com.jetbrains.pycharm", "com.jetbrains.pycharm.ce", "com.microsoft.VSCode"] : ["com.apple.dt.Xcode"]
        let first = best.compactMap { id in found.first { $0.id == id } }
        return found.isEmpty ? [known[0]] : first + found.filter { !best.contains($0.id) }
    }

    /// What to run to show `file` at `line`.
    func command(_ file: URL, line: Int?, root: URL) -> [String] {
        let place = file.path + (line.map { ":\($0)" } ?? "")
        return switch kind {
        case .xcode: ["/usr/bin/xed"] + (line.map { ["--line", "\($0)"] } ?? []) + [file.path]
        case .code(let name): [app.appending(path: "Contents/Resources/app/bin/\(name)").path, root.path, "--goto", place]
        case .zed: [app.appending(path: "Contents/MacOS/cli").path, root.path, place]
        // Its command line would leave a second process behind while the app is open.
        case .jetBrains(let scheme): ["/usr/bin/open", "-b", id, "\(scheme)://open?file=\(file.path.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "/._-"))) ?? "")" + (line.map { "&line=\($0)" } ?? "")]
        }
    }

    func open(_ file: URL, line: Int?, root: URL) async throws {
        let command = command(file, line: line, root: root), process = Process()
        process.executableURL = URL(filePath: command[0])
        process.arguments = Array(command.dropFirst())
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch {
                process.terminationHandler = nil
                done.resume(throwing: error)
            }
        }
        guard process.terminationStatus == 0 else {
            throw Problem("\(name) could not open \(file.lastPathComponent). Check that \(name) is installed and has been opened once.")
        }
    }
}
