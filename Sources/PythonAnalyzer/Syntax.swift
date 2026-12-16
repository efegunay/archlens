import Foundation
import TreeSitter
import TreeSitterPython

/// A parsed file. Its nodes are only valid while it is.
final class PythonTree {
    fileprivate let bytes: [UInt8]
    private let tree: OpaquePointer

    init(_ source: String) {
        bytes = Array(source.utf8)
        let parser = ts_parser_new()!
        defer { ts_parser_delete(parser) }
        precondition(ts_parser_set_language(parser, tree_sitter_python()), "The grammar does not fit the parser.")
        tree = bytes.withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { ts_parser_parse_string(parser, nil, $0.baseAddress, UInt32($0.count)) }
        }!
    }

    deinit { ts_tree_delete(tree) }

    var root: Syntax { Syntax(node: ts_tree_root_node(tree), tree: self) }
    var hasErrors: Bool { ts_node_has_error(ts_tree_root_node(tree)) }
}

struct Syntax {
    fileprivate let node: TSNode
    fileprivate unowned let tree: PythonTree

    var type: String { String(cString: ts_node_type(node)) }
    var text: String { String(decoding: tree.bytes[Int(start)..<Int(end)], as: UTF8.self) }
    var start: UInt32 { ts_node_start_byte(node) }
    var end: UInt32 { ts_node_end_byte(node) }
    /// 1-based.
    var line: Int { Int(ts_node_start_point(node).row) + 1 }
    var endLine: Int { Int(ts_node_end_point(node).row) + 1 }

    /// With the keywords and signs.
    var all: [Syntax] { (0..<ts_node_child_count(node)).map { Syntax(node: ts_node_child(node, $0), tree: tree) } }
    var children: [Syntax] { (0..<ts_node_named_child_count(node)).map { Syntax(node: ts_node_named_child(node, $0), tree: tree) } }

    subscript(field: String) -> Syntax? {
        let found = ts_node_child_by_field_name(node, field, UInt32(field.utf8.count))
        return ts_node_is_null(found) ? nil : Syntax(node: found, tree: tree)
    }
}
