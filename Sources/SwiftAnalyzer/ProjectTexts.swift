import Foundation

/// Words on the screen that are not in the Swift code: translated texts and the titles in storyboards.
struct ProjectTexts: Equatable {
    /// English, or the language the app is written in, by key.
    private(set) var strings: [String: String] = [:]
    /// Titles of the controls in `.storyboard` and `.xib` files, by the name of the function they call.
    private(set) var actions: [String: Set<String>] = [:]

    /// The class of each screen in a storyboard that code can ask for by its identifier.
    private(set) var scenes: [String: String] = [:]
    /// Arrows between the screens of a storyboard.
    private(set) var segues: Set<Segue> = []
    /// Objective-C classes, from the headers.
    private(set) var interfaces: [String: ObjCInterface] = [:]

    struct Segue: Hashable {
        var from: String, to: String
        /// `show`, `presentation`, `embed`, `relationship`.
        var kind: String
    }

    static func isSource(_ name: String) -> Bool { ["xcstrings", "strings", "storyboard", "xib", "h"].contains((name as NSString).pathExtension) }

    mutating func add(_ data: Data, path: String) {
        switch (path as NSString).pathExtension {
        case "xcstrings":
            guard let file = try? JSONDecoder().decode(Catalog.self, from: data) else { return }
            for (key, entry) in file.strings { add(entry.localizations?[file.sourceLanguage]?.stringUnit?.value, for: key) }
        case "strings":
            guard ["en.lproj", "Base.lproj"].contains(((path as NSString).deletingLastPathComponent as NSString).lastPathComponent),
                  let table = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return }
            for (key, text) in table { add(text as? String, for: key) }
        case "h":
            for (name, interface) in ObjCReader.interfaces(in: String(decoding: data, as: UTF8.self)) {
                interfaces[name, default: ObjCInterface()].properties.merge(interface.properties) { first, _ in first }
                interfaces[name]!.inherited += interface.inherited.filter { !interfaces[name]!.inherited.contains($0) }
            }
        default:
            let reader = InterfaceReader(), parser = XMLParser(data: data)
            parser.delegate = reader
            parser.parse()
            actions.merge(reader.actions) { $0.union($1) }
            scenes.merge(reader.identifiers) { first, _ in first }
            segues.formUnion(reader.resolved)
        }
    }

    private mutating func add(_ text: String?, for key: String) {
        guard let text, !text.isEmpty, text != key, strings[key] == nil else { return }
        strings[key] = text.replacing(/%(?:\d+\$)?(?:@|l{0,2}[du]|\.?\d*f)/, with: "…")
    }

    private struct Catalog: Decodable {
        struct Entry: Decodable { var localizations: [String: Localization]? }
        struct Localization: Decodable { var stringUnit: Unit? }
        struct Unit: Decodable { var value: String }
        var sourceLanguage: String
        var strings: [String: Entry]
    }
}

private final class InterfaceReader: NSObject, XMLParserDelegate {
    var actions: [String: Set<String>] = [:]
    private(set) var identifiers: [String: String] = [:]
    private var open: [(name: String, title: String?)] = []
    private var classes: [String: String] = [:], arrows: [(from: String, to: String, kind: String)] = [], scene: String?

    /// Between classes of the project. A plain navigation or tab controller is passed through.
    var resolved: Set<ProjectTexts.Segue> {
        var found: Set<ProjectTexts.Segue> = []
        for arrow in arrows {
            guard let from = classes[arrow.from] else { continue }
            var waiting = [arrow.to], seen: Set<String> = []
            while let next = waiting.popLast() {
                guard seen.insert(next).inserted else { continue }
                if let to = classes[next] { found.insert(.init(from: from, to: to, kind: arrow.kind)) } else { waiting += arrows.filter { $0.from == next && $0.kind == "relationship" }.map(\.to) }
            }
        }
        return found
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        if name.hasSuffix("ontroller"), attributes["sceneMemberID"] == "viewController", let id = attributes["id"] {
            scene = id
            if let type = attributes["customClass"] {
                classes[id] = type
                if let identifier = attributes["storyboardIdentifier"] { identifiers[identifier] = type }
            }
        }
        if name == "segue", let scene, let to = attributes["destination"], let kind = attributes["kind"], kind != "unwind" { arrows.append((scene, to, kind)) }
        if name == "action" || name == "segue", let selector = attributes["selector"], let title = open.last(where: { $0.name != "connections" })?.title {
            actions[String(selector.prefix { $0 != ":" }), default: []].insert(title)
        }
        let title = ["button", "buttonCell", "menuItem", "barButtonItem", "state", "popUpButtonCell", "toolbarItem"].contains(name)
            ? attributes["title"] ?? attributes["label"] ?? attributes["systemItem"].map { $0.prefix(1).uppercased() + $0.dropFirst() } : nil
        open.append((name, title.flatMap { $0.contains(where: \.isLetter) ? $0 : nil }))
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let closed = open.popLast(), let parent = open.last, parent.title == nil,
              ["buttonCell", "popUpButtonCell", "state"].contains(closed.name) else { return }
        open[open.count - 1].title = closed.title
    }
}
