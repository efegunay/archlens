import Foundation

/// Turns a source tree into a graph. One per source of truth (SwiftSyntax now, Index Store next).
public protocol Analyzer: Sendable {
    var name: String { get }
    /// `excluding`: directory names, or paths relative to `root`, that are not entered.
    func analyze(root: URL, excluding: Set<String>) throws -> Graph
}
