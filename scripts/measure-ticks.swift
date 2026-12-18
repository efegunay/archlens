import Foundation

// measure-ticks <graph.json> <reading.json>... [--list]
// How many steps of Claude's flows the map ticks, by kind of step. The rules are `Comparison`'s own.
// The last line is a control: steps of other flows put in the wrong place. More links must not tick many of those.
// --without=network,callback,answer,updates leaves those links out, to see what each one adds.
struct Answer: Decodable { var reading: Reading }

@main struct Measure {
    static func main() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("--") }
        var graph = try decoder.decode(Graph.self, from: Data(contentsOf: URL(filePath: files.first!)))
        let without = Set(CommandLine.arguments.first { $0.hasPrefix("--without=") }?.dropFirst(10).split(separator: ",").map(String.init) ?? [])
        func isWanted(_ edge: Edge) -> Bool { !without.contains(edge.kind.rawValue) && !without.contains(edge.detail ?? "") }
        graph.edges.removeAll { !isWanted($0) }
        graph.callbacks?.removeAll { !isWanted($0) }
        let root = URL(filePath: graph.metadata.root), nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let modules = Dictionary(graph.nodes.filter { $0.kind == .file }.map { ($0.path, nodes[$0.parent ?? ""]?.name ?? "") }) { first, _ in first }
        var all: [String: (ticked: Int, count: Int)] = [:]
        var wrong = (ticked: 0, count: 0)
        let list = CommandLine.arguments.contains("--list")
        // "only" includes wrong claims by Claude, so it isn't the analyzer's miss count.
        var steps: [Comparison.Verdict: Int] = [:], links: [Comparison.Verdict: Int] = [:]
        var guesses = 0, pairs = 0, uses = 0
        for file in files.dropFirst() {
            let reading = try decoder.decode(Answer.self, from: Data(contentsOf: URL(filePath: file))).reading
            let result = Comparison(reading, graph: graph, leftOutLimit: nil) { try? String(contentsOf: root.appending(path: $0), encoding: .utf8) }
            for check in result.links {
                links[check.verdict, default: 0] += 1
                if check.verdict == .match && check.isGuess == true { guesses += 1 }
            }
            var ticked = 0, count = 0
            for (flow, checks) in zip(reading.flows, result.flows) {
                var last = ""
                for (index, (step, check)) in zip(flow.steps, checks).enumerated() {
                    let module = modules[check.place?.path ?? step.evidence.path] ?? "?"
                    let kind = index == 0 ? "start" : module != last ? "other program" : step.evidence.path == flow.steps[index - 1].evidence.path ? "same file" : "other file"
                    last = module
                    let isTicked = check.verdict == .match
                    steps[check.verdict, default: 0] += 1
                    (ticked, count) = (ticked + (isTicked ? 1 : 0), count + 1)
                    all[kind, default: (0, 0)].count += 1
                    if isTicked { all[kind]!.ticked += 1 }
                    if list {
                        if index == 0 { print("\n# \(flow.trigger)") }
                        let why = check.why.map { " | \($0)" } ?? ""
                        print("\(check.verdict.rawValue) [\(kind)] \(step.evidence.path):\(step.evidence.line ?? 0) \(step.evidence.symbol ?? "-") | \(step.text)\(why)")
                    }
                }
            }
            for pair in result.leftOut {
                pairs += 1
                uses += pair.count
                if list {
                    let location = pair.place.map { " @\($0.path):\($0.line ?? 0)" } ?? ""
                    print("\(pair.from) -> \(pair.to) (\(pair.count)) \(pair.uses)\(location)")
                }
            }
            // Every start of a flow, followed by a step of another flow that this one never comes to.
            var control = reading
            control.flows = []
            for (number, flow) in reading.flows.enumerated() {
                let own = Set(flow.steps.map { $0.evidence.symbol ?? $0.evidence.path })
                for index in flow.steps.indices.dropFirst() {
                    for other in reading.flows.indices where other != number {
                        let steps = reading.flows[other].steps, step = steps[index % steps.count]
                        guard !own.contains(step.evidence.symbol ?? step.evidence.path) else { continue }
                        var made = flow
                        made.steps = Array(flow.steps[..<index]) + [step]
                        control.flows.append(made)
                    }
                }
            }
            for (flow, checks) in zip(control.flows, Comparison(control, graph: graph, source: { try? String(contentsOf: root.appending(path: $0), encoding: .utf8) }).flows) {
                wrong.count += 1
                guard checks.last?.verdict == .match else { continue }
                wrong.ticked += 1
                if list { print("wrong ✓ \(flow.steps.dropLast().last.map { "\($0.evidence.path):\($0.evidence.line ?? 0)" } ?? "") -> \(flow.steps.last!.evidence.path):\(flow.steps.last!.evidence.line ?? 0) \(flow.steps.last!.evidence.symbol ?? "-")") }
            }
            print("\(URL(filePath: file).lastPathComponent): \(ticked) of \(count) steps, \(result.matched) of \(reading.links.count) links")
        }
        for (kind, sum) in all.sorted(by: { $0.key < $1.key }) { print("  \(kind): \(sum.ticked) of \(sum.count)") }
        print("  steps: match \(steps[.match, default: 0]), only \(steps[.only, default: 0]), missing \(steps[.missing, default: 0])")
        print("  links: match \(links[.match, default: 0]) (guess \(guesses)), only \(links[.only, default: 0]), missing \(links[.missing, default: 0])")
        print("  left out: \(pairs) pairs, \(uses) uses")
        print("  all: \(all.values.reduce(0) { $0 + $1.ticked }) of \(all.values.reduce(0) { $0 + $1.count })")
        print("  control, wrong steps: \(wrong.ticked) of \(wrong.count)")
    }
}
