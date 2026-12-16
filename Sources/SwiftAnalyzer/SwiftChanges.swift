import ArchLensCore
import Foundation
import SwiftParser
import SwiftSyntax

/// Finds the declarations whose code differs between a commit and the working tree.
public enum SwiftChanges {
    /// `graph` is a scan of the working tree at `root`.
    public static func read(since base: String, git: Git, root: URL, graph: Graph, excluding: Set<String>) throws -> ChangeSet {
        try SourceChanges.read(since: base, git: git, root: root, graph: graph, excluding: excluding, parts: parts)
    }

    private static func parts(of source: String, path: String, ids: [String]?) -> [SourceChanges.Part] {
        let facts = FactCollector.collect(path: path, source: source)
        var parser = Parser(source, maximumNestingLevel: 256)
        let tree = SourceFileSyntax.parse(from: &parser)
        let converter = SourceLocationConverter(fileName: path, tree: tree)

        var code = Array(repeating: [String](), count: facts.declarations.count)
        var loose: [String] = [], looseLines: [Int] = [], lines = Array(repeating: [Int](), count: facts.declarations.count)
        for token in tree.tokens(viewMode: .sourceAccurate) where token.tokenKind != .endOfFile {
            let location = converter.location(for: token.positionAfterSkippingLeadingTrivia)
            let position = Position(line: location.line, column: location.column)
            if let index = facts.declarations.lastIndex(where: { $0.start <= position && position < $0.end }) {
                code[index].append(token.text)
                lines[index].append(location.line)
            } else {
                loose.append(token.text)
                looseLines.append(location.line)
            }
        }
        // Edited between the scan and now: the changes are still right, only their links are missing.
        let known = ids?.count == facts.declarations.count ? ids : nil
        let file = SourceChanges.Part(change: Change(status: .modified, id: ids == nil ? nil : "file:\(path)",
                                       name: (path as NSString).lastPathComponent, declaration: "file", path: path, line: 1),
                        code: loose, lines: looseLines, parent: nil)
        return [file] + facts.declarations.enumerated().map { index, declaration in
            SourceChanges.Part(change: Change(status: .modified, id: known?[index],
                                name: (declaration.scope + [declaration.name]).joined(separator: "."),
                                declaration: declaration.keyword, path: path, line: declaration.lines.start),
                 code: code[index], lines: lines[index], parent: declaration.parent)
        }
    }
}
