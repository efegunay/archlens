import Foundation

/// What the code itself shows to be unused. Claude can only leave out something that is in here.
struct Unused: Sendable {
    /// By id for screens, by `id|index` for controls: why nobody needs it.
    private(set) var reasons: [String: String] = [:]

    static let screen = "Nothing else in the project names it.", control = "Its action is empty."

    /// `interfaces`: storyboards, property lists and other files that can name a screen too.
    init(_ graph: Graph, interfaces: [String] = [], source: (String) -> String?) {
        // Only where the rules below were checked. Python, for one, finds much by name while it runs; a new language starts without this too.
        guard graph.metadata.language == "swift" else { return }
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        func isTest(_ node: Node) -> Bool {
            var current: Node? = node
            while let up = current, up.kind != .module { current = up.parent.flatMap { nodes[$0] } }
            return current?.name.hasSuffix("Tests") == true
        }
        func isInside(_ id: String, _ owner: String) -> Bool {
            var current = nodes[id]
            while let up = current { if up.id == owner { return true }; current = up.parent.flatMap { nodes[$0] } }
            return false
        }
        var texts: [String: String] = [:]
        func text(_ path: String) -> String { texts[path] ?? { texts[path] = source(path) ?? ""; return texts[path]! }() }

        for node in graph.nodes where node.taps != nil && !isTest(node) {
            // Only a tap with lines of its own: next to other braces it is not clear which ones are empty.
            let lines = text(node.path).split(separator: "\n", omittingEmptySubsequences: false)
            // "Cancel" closes its alert without any code of its own.
            if node.name.contains(Self.dialog) { continue }
            for (index, tap) in node.taps!.enumerated() where tap.section?.contains(Self.dialog) != true && tap.lines.start >= 1 && tap.lines.end <= lines.count && tap.lines.start <= tap.lines.end {
                let own = lines[(tap.lines.start - 1)..<tap.lines.end].joined(separator: "\n")
                guard own.wholeMatch(of: /[^{}]*\{\s*\}\s*\)?\s*/) != nil, !own.contains(/\.cancel\b/) else { continue }
                let before = lines[max(0, (node.lineRange?.start ?? 1) - 1)..<max(max(0, (node.lineRange?.start ?? 1) - 1), tap.lines.start - 1)].joined(separator: "\n")
                if !Self.isInDialog(before) { reasons["\(node.id)|\(index)"] = Self.control }
            }
        }

        // The links say no first, for nearly every screen; only the rest is searched for by name. A link from outside all types of the same file can be a preview.
        var used: Set<String> = []
        for edge in graph.edges where edge.kind != .contains && !isInside(edge.from, edge.to) && nodes[edge.from].map(isTest) == false && !(nodes[edge.from]?.kind == .file && nodes[edge.from]?.path == nodes[edge.to]?.path) { used.insert(edge.to) }
        let left = graph.nodes.filter { $0.kind == .screen && !used.contains($0.id) && $0.isEntry != true && !isTest($0) }
            // Other projects can use what a package offers.
            .filter { node in
                let name = NSRegularExpression.escapedPattern(for: node.name), offered = try? Regex("\\b(public|open)\\b[^\\n{]*\\b(struct|class)\\s+\(name)\\b")
                return offered.map { !text(node.path).contains($0) } ?? false
            }
        guard !left.isEmpty else { return }
        let all = graph.nodes.filter { $0.kind == .file && !isTest($0) }.map { Self.withoutPreviews(text($0.path)) } + interfaces
        for node in left {
            let name = NSRegularExpression.escapedPattern(for: node.name)
            guard let word = try? Regex("\\b\(name)\\b"), let own = try? Regex("\\b(struct|class|extension)\\s+\(name)\\b|//[^\\n]*") else { continue }
            if !all.contains(where: { Self.has($0, node.name) && $0.replacing(own, with: "").contains(word) }) { reasons[node.id] = Self.screen }
        }
    }

    private nonisolated(unsafe) static let dialog = /(?i)alert|dialog|action ?sheet|confirm/

    /// Whether the code after `text` is still inside the brackets of an alert or another question to the person.
    static func isInDialog(_ text: String) -> Bool {
        var open: [String] = [], words = "", closed = ""    // `closed`: what stood before the last closed bracket, as in `.alert("Sure?") {`.
        for character in text {
            switch character {
            case "{", "(":
                open.append(words.allSatisfy(\.isWhitespace) ? closed : words)
                words = ""; closed = ""
            case "}", ")": closed = open.popLast() ?? ""; words = ""
            case "\n": if !words.allSatisfy(\.isWhitespace) { words = ""; closed = "" }
            default: words.append(character)
            }
        }
        return open.contains { $0.contains(dialog) }
    }

    /// `contains`, about 50 times faster on text of this size.
    private static func has(_ text: String, _ word: String) -> Bool {
        var text = text, word = word
        return text.withUTF8 { text in word.withUTF8 { word in memmem(text.baseAddress, text.count, word.baseAddress, word.count) != nil } }
    }

    /// A preview shows a screen to the developer only.
    static func withoutPreviews(_ text: String) -> String {
        // Most files have none, and the search is slow.
        guard has(text, "Preview") else { return text }
        var text = text, from = text.startIndex
        while let found = text[from...].firstMatch(of: /#Preview\b|\bstruct\s+\w+\s*:\s*PreviewProvider\b/) {
            var depth = 0, end: String.Index?
            for index in text[found.range.upperBound...].indices {
                if text[index] == "{" { depth += 1 }
                if text[index] == "}" { depth -= 1; if depth == 0 { end = text.index(after: index); break } }
            }
            // Braces that do not match: rather call something used that is not.
            guard let end else { break }
            let start = text.distance(from: text.startIndex, to: found.range.lowerBound)
            text.removeSubrange(found.range.lowerBound..<end)
            from = text.index(text.startIndex, offsetBy: start)
        }
        return text
    }
}
