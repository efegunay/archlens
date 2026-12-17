/// What runs just by showing a screen, and which of it is real: a server, the camera, another program.
public struct Risk: Sendable {
    /// Not here: files, settings and the Keychain, which the pictures have of their own or cannot reach, and what the screen shows itself.
    private static let real: Set<Effect.Kind> = [.network, .process, .system]
    /// Functions that UIKit, AppKit and SwiftUI call to show something.
    private static let shown: Set<String> = ["init", "loadView", "viewDidLoad", "viewWillAppear", "viewIsAppearing", "viewDidAppear", "viewWillLayoutSubviews",
        "viewDidLayoutSubviews", "awakeFromNib", "didMoveToWindow", "didMoveToSuperview", "viewDidMoveToWindow", "layoutSubviews", "layout", "draw", "windowDidLoad",
        "makeUIView", "updateUIView", "makeNSView", "updateNSView", "makeUIViewController", "updateUIViewController", "makeNSViewController", "updateNSViewController", "makeCoordinator"]

    /// Does nothing until something else starts the connection, and that is found by itself.
    private static func needsMore(_ what: String) -> Bool {
        ["NWConnection.send", "NWConnection.receive", "URLSessionWebSocketTask.send", "URLSessionWebSocketTask.receive"].contains { what.hasPrefix($0) }
    }

    private let nodes: [String: Node]
    private let edges: [String: [Edge]]
    private let children: [String: [Node]]
    private let extensions: [String: [String]]

    public init(_ graph: Graph) {
        nodes = Dictionary(graph.nodes.map { ($0.id, $0) }) { first, _ in first }
        edges = Dictionary(grouping: graph.edges.filter { $0.kind != .contains && $0.kind != .network }, by: \.from)
        children = Dictionary(grouping: graph.nodes.filter { $0.parent != nil }) { $0.parent! }
        extensions = Dictionary(grouping: graph.edges.filter { $0.detail == "extension" }, by: \.to).mapValues { $0.map(\.from) }
    }

    /// The first real thing that showing `id` starts, or nil. `also` are types whose values it gets.
    /// Follows everything outside the actions of its buttons, so it can skip a screen that would be fine.
    public func start(of id: String, also: [String] = []) -> (effect: Effect, node: Node)? {
        var waiting = [id] + also, seen = Set(waiting), next = 0
        func add(_ id: String) { if seen.insert(id).inserted { waiting.append(id) } }
        while next < waiting.count {
            guard let node = nodes[waiting[next]] else { next += 1; continue }
            next += 1
            let taps = node.taps?.map(\.lines) ?? []
            func runs(_ line: Int?) -> Bool { !taps.contains { tap in line.map { tap.start <= $0 && $0 <= tap.end } ?? false } }
            if let effect = node.effects?.first(where: { Self.real.contains($0.kind) && !Self.needsMore($0.what) && runs($0.line) }) { return (effect, node) }
            let isType = node.kind != .function
            if isType {
                (extensions[node.id] ?? []).forEach(add)
                for child in children[node.id] ?? [] where child.kind == .function && Self.shown.contains(String(child.name.prefix { $0 != "(" })) { add(child.id) }
            }
            for edge in edges[node.id] ?? [] where edge.detail != "extension" {
                guard let target = nodes[edge.to], edge.line == nil || edge.lines.contains(where: runs) else { continue }
                switch edge.kind {
                // A function that is only mentioned is for later: a button’s action.
                case .calls: add(target.id)
                // Opens later.
                case .navigates: continue
                case .inherits where target.declaration == "protocol": continue
                default: if target.kind != .function && target.declaration != "protocol" { add(target.id) }
                }
            }
        }
        return nil
    }
}
