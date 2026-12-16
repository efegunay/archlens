import Foundation

enum Notebook {
    /// The code of a Jupyter notebook, each line where it is in the file. Commands for Jupyter itself (`%matplotlib`, `!pip`) are left out.
    static func code(_ text: String) -> String {
        guard let whole = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], let cells = whole["cells"] as? [[String: Any]] else { return "" }
        let sources = cells.map { cell -> (lines: [String], isCode: Bool) in
            let lines = cell["source"] as? [String] ?? (cell["source"] as? String)?.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) ?? []
            // `%%bash`: another language.
            let isOther = lines.first?.hasPrefix("%%") == true && lines[0].firstMatch(of: /^%%(time|timeit|capture)\b/) == nil
            return (lines, cell["cell_type"] as? String == "code" && !isOther)
        }
        func plain(_ line: String) -> String {
            let line = line.trimmingCharacters(in: .newlines)
            return line.contains(/^\s*[%!?]/) ? "" : line
        }
        var found: [String] = [], cell = -1, next = 0, isInside = false, seen = 0
        for row in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let row = row.trimmingCharacters(in: .whitespaces)
            var line = ""
            if !isInside {
                if row.contains(/^"source"\s*:/) { (isInside, cell, next) = (row.hasSuffix("["), cell + 1, 0) }
            } else if row == "]" || row == "]," { isInside = false } else if sources.indices.contains(cell), sources[cell].lines.indices.contains(next) {
                if sources[cell].isCode { line = plain(sources[cell].lines[next]) }
                (next, seen) = (next + 1, seen + 1)
            }
            found.append(line)
        }
        // shortcut: a file that is not written one line for each line of code loses its line numbers; map them when such files turn up.
        return (seen == sources.reduce(0) { $0 + $1.lines.count } ? found : sources.filter(\.isCode).flatMap { $0.lines.map(plain) }).joined(separator: "\n")
    }
}
