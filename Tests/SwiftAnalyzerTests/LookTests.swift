@testable import ArchLensCore
import Foundation
import Testing
@testable import SwiftAnalyzer

private func taps(_ source: String) async throws -> [Tap] {
    let root = FileManager.default.temporaryDirectory.appending(path: "archlens-look-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appending(path: "App"), withIntermediateDirectories: true)
    try Data(source.utf8).write(to: root.appending(path: "App/A.swift"))
    return try await SwiftSyntaxAnalyzer().analyze(root: root, excluding: []).nodes.flatMap { $0.taps ?? [] }
}
private func line(_ tap: Tap) -> String { [tap.section ?? "-", tap.title ?? "-", tap.icon ?? "-", tap.isIconOnly == true ? "bare" : "text"].joined(separator: " | ") }

@Test func sharedButtonsAreOneForEachCall() async throws {
    let found = try await taps("""
        import SwiftUI
        enum Key: String, CaseIterable {
            case zoomIn, zoomOut, play, stop
            var title: String { switch self { case .zoomIn: "Zoom In"; case .zoomOut: "Zoom Out"; default: rawValue } }
        }
        struct Deck: View {
            var body: some View { VStack { bar; group("CUT") { row([.play, .stop]) } } }
            private var bar: some View {
                HStack { icon(.zoomOut); icon(.zoomIn) }.accessibilityLabel("Timeline Zoom")
            }
            func group(_ title: String, @ViewBuilder content: () -> some View) -> some View { VStack { Text(title); content() } }
            func row(_ keys: [Key]) -> some View { ForEach(keys, id: \\.self) { key in big(key) } }
            func icon(_ key: Key) -> some View { Button { tap(key) } label: { Image(systemName: symbol(key)) }.accessibilityLabel(key.title) }
            func big(_ key: Key) -> some View { Button { tap(key) } label: { VStack { Image(systemName: symbol(key)); Text(name(key)) } } }
            func name(_ key: Key) -> String { switch key { case .play: return "Play"; default: return "Stop it" } }
            func symbol(_ key: Key) -> String {
                switch key { case .zoomIn: "plus.magnifyingglass"; case .zoomOut: "minus.magnifyingglass"; case .play, .stop: "play.fill" }
            }
            func tap(_ key: Key) {}
        }
        """)
    #expect(found.map(line) == ["Timeline Zoom | Zoom Out | minus.magnifyingglass | bare", "Timeline Zoom | Zoom In | plus.magnifyingglass | bare",
                                "CUT | Play | play.fill | text", "CUT | Stop it | play.fill | text"])
    #expect(found[1].keywords == ["zoomIn"])
}

@Test func listsOfDataMakeButtons() async throws {
    let found = try await taps("""
        import SwiftUI
        struct Item { let title: String; let icon: String }
        struct Menu2: View {
            let items = [Item(title: "Add", icon: "plus"), Item(title: "Delete", icon: "trash")]
            var body: some View {
                Section("Edit") { ForEach(items) { item in Button { run(item) } label: { Label(item.title, systemImage: item.icon) } } }
                ForEach(loaded) { item in Button { run(item) } label: { Label(item.title, systemImage: item.icon) } }
                KeyView(key: .play)
                Button { go() } label: { HStack { Text(unknown); if on { Image(systemName: "checkmark").accessibilityLabel("Selected") } } }
            }
        }
        enum Key { case play }
        struct KeyView: View { let key: Key; var body: some View { Button { send(key) } label: { Image(systemName: "play") } } }
        """)
    #expect(found.map(line) == ["Edit | Add | plus | text", "Edit | Delete | trash | text", "- | - | - | text", "- | - | - | text", "- | Play | play | bare"])
}

@Test func callsInACircleEnd() async throws {
    let found = try await taps("""
        import SwiftUI
        struct A: View {
            var body: some View { one(1) }
            func one(_ n: Int) -> some View { two(n) }
            func two(_ n: Int) -> some View { Group { one(n); Button("Go") { go() } } }
            var title: String { title }
            var loop: some View { Button { go() } label: { Text(title) } }
        }
        """)
    #expect(found.map(\.title).contains("Go") && found.count == 2)
}

@Test func uiKitPartsHaveNames() async throws {
    let found = try await taps("""
        import UIKit
        class Editor: UIViewController {
            func setUpToolbar() { let add = UIButton(); add.addTarget(self, action: #selector(addPage), for: .touchUpInside) }
            func more() { let menu = UIMenu(title: "More", children: [UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { _ in self.share() }]) }
            @objc func addPage() {}
            func share() {}
        }
        """)
    #expect(found.map(line) == ["Toolbar | - | - | text", "More | Share | square.and.arrow.up | text"])
}
