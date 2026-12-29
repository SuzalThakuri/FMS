import Foundation
import Testing
@testable import FMSCore

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    var all: [URL] { lock.withLock { urls } }
    func add(_ url: URL) { lock.withLock { urls.append(url) } }

    /// Waits (bounded) until `count` callbacks have arrived.
    func wait(for count: Int) async throws {
        let end = Date().addingTimeInterval(15)
        while all.count < count, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
    }
}

@Suite struct FolderWatcherTests {
    private let quiet = 0.6

    private func folder(_ root: URL, _ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ folder: URL, _ name: String, _ text: String = "x") throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
    }

    /// FSEvents can report changes made just before `watch`, so let fresh folders settle first.
    private func setUpDone() async throws { try await Task.sleep(for: .milliseconds(500)) }

    /// Long enough for any callback that was going to happen.
    private func settle() async throws { try await Task.sleep(for: .seconds(quiet + 1)) }

    @Test func firesOnceAfterQuietWithTheCallersURL() async throws {
        let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
        let shop = try folder(root, "Shop"), other = try folder(root, "Shop 2")
        // The /var alias of a /private/var temp folder.
        let alias = URL(fileURLWithPath: shop.path.replacingOccurrences(of: "/private/var/", with: "/var/"))
        let log = Log()
        let watcher = FolderWatcher(quietPeriod: quiet) { log.add($0) }
        defer { watcher.stop() }
        try await setUpDone()
        watcher.watch([alias])
        for i in 0..<5 {
            try write(shop, "f\(i)")
            try write(other, "f\(i)") // sibling sharing the prefix must not count
            try await Task.sleep(for: .milliseconds(50))
        }
        try await log.wait(for: 1)
        try await settle()
        #expect(log.all == [alias])
    }

    @Test func ignoresJunk() async throws {
        let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
        let shop = try folder(root, "Shop")
        let log = Log()
        let watcher = FolderWatcher(quietPeriod: quiet) { log.add($0) }
        defer { watcher.stop() }
        try await setUpDone()
        watcher.watch([shop])
        try write(try folder(shop, "node_modules/pkg"), "index.js")
        try write(shop, ".DS_Store")
        try await settle()
        #expect(log.all.isEmpty)
        try write(shop, "build") // a file that only shares a junk directory's name
        try await log.wait(for: 1)
        #expect(log.all == [shop])
    }

    @Test func rewatchKeepsPendingTimersAndDropsRemovedFolders() async throws {
        let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try folder(root, "A"), b = try folder(root, "B"), c = try folder(root, "C")
        let log = Log()
        let watcher = FolderWatcher(quietPeriod: 3) { log.add($0) }
        defer { watcher.stop() }
        try await setUpDone()
        watcher.watch([a, b])
        try write(a, "f")
        try write(b, "f")
        try await Task.sleep(for: .seconds(1)) // delivered, timers pending
        watcher.watch([a, c])
        try await log.wait(for: 1)
        #expect(log.all == [a])
        try write(c, "g")
        try await log.wait(for: 2)
        #expect(log.all == [a, c])
    }

    @Test func nothingFiresAfterStopOrRelease() async throws {
        let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
        let shop = try folder(root, "Shop")
        let log = Log()
        let stopped = FolderWatcher(quietPeriod: quiet) { log.add($0) }
        stopped.watch([shop])
        var released: FolderWatcher? = FolderWatcher(quietPeriod: quiet) { log.add($0) }
        released?.watch([shop])
        try write(shop, "f")
        try await Task.sleep(for: .milliseconds(300))
        stopped.stop()
        released = nil
        for i in 0..<20 { try write(shop, "g\(i)") }
        try await settle()
        #expect(log.all.isEmpty)
    }

    @Test func stopFromInsideTheCallback() async throws {
        let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
        let shop = try folder(root, "Shop")
        let log = Log()
        final class Box: @unchecked Sendable { var watcher: FolderWatcher? }
        let box = Box()
        box.watcher = FolderWatcher(quietPeriod: quiet) { url in
            box.watcher?.stop()
            box.watcher = nil
            log.add(url)
        }
        box.watcher?.watch([shop])
        try write(shop, "f")
        try await log.wait(for: 1)
        #expect(log.all == [shop])
    }
}
