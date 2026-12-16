import Foundation

/// Works on several items at once, and gives the results in their order.
/// The parser recurses deeply: the 512 KB stack of a background thread is too small.
package func deepMap<Item, Result>(_ items: [Item], _ work: @escaping (Item) throws -> Result) throws -> [Result] {
    guard !items.isEmpty else { return [] }
    nonisolated(unsafe) let items = items
    nonisolated(unsafe) var results = [Swift.Result<Result, any Error>?](repeating: nil, count: items.count)
    let lock = NSLock(), done = DispatchGroup()
    nonisolated(unsafe) var next = 0
    nonisolated(unsafe) let work = work
    for _ in 0..<min(items.count, ProcessInfo.processInfo.activeProcessorCount) {
        done.enter()
        let thread = Thread {
            while let index = lock.withLock({ next < items.count ? (next, next += 1).0 : nil }) {
                let result = Swift.Result { try work(items[index]) }
                lock.withLock { results[index] = result }
            }
            done.leave()
        }
        thread.stackSize = 256 << 20
        thread.start()
    }
    done.wait()
    return try results.map { try $0!.get() }
}
