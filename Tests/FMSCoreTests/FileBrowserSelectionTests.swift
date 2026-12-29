import AppKit
import SwiftUI
import Testing
@testable import FMS
@testable import FMSCore

/// Drives the real table in an offscreen window: the row that is highlighted must be the row that is acted on.
@MainActor @Test func shortcutsActOnTheHighlightedRow() async throws {
    let home = try makeTempFolder()
    defer { try? FileManager.default.removeItem(at: home) }
    for name in ["Beta", "Gamma", "Zeta"] { try FileManager.default.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true) }
    _ = NSApplication.shared
    let model = AppModel(testHome: home)
    await model.start()
    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: NavigationStack { FileBrowserView() }.environment(model))
    window.orderFront(nil)
    defer { window.close() }

    func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    func wait(_ what: String, until done: () -> Bool) async throws {
        for _ in 0..<200 { if done() { return }; try await Task.sleep(for: .milliseconds(25)) }
        Issue.record("Timed out: \(what)")
    }
    func current() -> NSTableView? { views(NSTableView.self, in: window.contentView).first }
    func press(_ key: String, _ flags: NSEvent.ModifierFlags) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 2))
        #expect(window.performKeyEquivalent(with: event))
    }
    /// Duplicates the highlighted row and returns what appeared on disk.
    func duplicateRow(_ row: Int, expecting name: String) async throws {
        let table = try #require(current())
        table.selectRowIndexes([row], byExtendingSelection: false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(table.selectedRowIndexes == [row])
        let count = table.numberOfRows
        try press("d", .command)
        try await wait("\(name) appears") { FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path) || names(home).count > count }
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path), "\(name) missing; got \(names(home))")
        try await wait("list refreshes") { (current()?.numberOfRows ?? 0) > count }
    }
    try await wait("rows load") { (current()?.numberOfRows ?? 0) == 4 } // the three, and Library
    try await duplicateRow(0, expecting: "Beta copy")
    // The new item is now selected by the app. Picking another row must win over that.
    try await duplicateRow(names(home).firstIndex(of: "Gamma")!, expecting: "Gamma copy")
    try await duplicateRow(names(home).firstIndex(of: "Zeta")!, expecting: "Zeta copy")
}

private func names(_ url: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
}
