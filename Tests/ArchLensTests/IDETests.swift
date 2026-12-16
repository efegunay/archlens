import Foundation
import Testing
@testable import archlens

@Test func opensALineInEachKindOfIDE() {
    let root = URL(filePath: "/My App"), file = URL(filePath: "/My App/A b.swift"), app = URL(filePath: "/X.app")
    func command(_ kind: IDE.Kind, _ line: Int? = 12) -> [String] { IDE(id: "", name: "", kind: kind, app: app).command(file, line: line, root: root) }
    #expect(command(.xcode) == ["/usr/bin/xed", "--line", "12", "/My App/A b.swift"])
    #expect(command(.code("code")) == ["/X.app/Contents/Resources/app/bin/code", "/My App", "--goto", "/My App/A b.swift:12"])
    #expect(command(.code("code"), nil).last == "/My App/A b.swift")
    #expect(command(.zed) == ["/X.app/Contents/MacOS/cli", "/My App", "/My App/A b.swift:12"])
    #expect(command(.jetBrains("pycharm")) == ["/usr/bin/open", "-b", "", "pycharm://open?file=/My%20App/A%20b.swift&line=12"])
    #expect(!IDE.installed(for: "swift").isEmpty)
}
