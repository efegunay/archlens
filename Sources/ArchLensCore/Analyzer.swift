import Foundation

/// Turns a source tree into a graph. One per source of truth (SwiftSyntax, Index Store).
public protocol Analyzer: Sendable {
    var name: String { get }
    /// `excluding`: directory names, or paths relative to `root`, that are not entered.
    func analyze(root: URL, excluding: Set<String>) async throws -> Graph
}
