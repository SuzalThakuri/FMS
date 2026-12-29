import CryptoKit
import Foundation
import Testing
@testable import FMSCore

@Suite struct SnapshotStoreTests {
    let base: URL, work: URL, root: URL
    let id = UUID()
    let fm = FileManager.default

    init() throws {
        base = try makeTempFolder()
        work = base.appendingPathComponent("work")
        root = base.appendingPathComponent("store")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
    }

    func cleanup() { try? fm.removeItem(at: base) }
    func store(_ change: (inout StorageLimits) -> Void = { _ in }) -> SnapshotStore {
        var limits = StorageLimits()
        limits.minimumFreeBytes = 0
        change(&limits)
        return SnapshotStore(root: root, limits: limits)
    }
    func counts(_ s: Snapshot) -> [Int] { [s.fileCount, s.added, s.modified, s.removed] }
    func blobNames() throws -> [String] { try fm.contentsOfDirectory(atPath: root.appendingPathComponent("blobs").path).sorted() }
    func text(_ tree: FileTree, _ path: String) throws -> String { try String(contentsOf: #require(tree.resolve(path)), encoding: .utf8) }
    func manifest(_ s: Snapshot) -> URL { root.appendingPathComponent("snapshots/\(s.copyID.uuidString)/\(s.id.uuidString).json") }

    @Test func recordsChangesAndKeepsOldContents() async throws {
        defer { cleanup() }
        let s = store()
        try write("one", to: "a.txt", in: work)
        try write("one", to: "sub/same.txt", in: work)
        try write("bye", to: "gone.txt", in: work)
        try write("x", to: "node_modules/x.js", in: work)
        let first = try #require(try await s.take(of: work, copyID: id, note: "  start "))
        #expect(counts(first) == [3, 3, 0, 0])
        #expect(first.note == "start")
        #expect(try blobNames().count == 2) // equal contents stored once
        #expect(try await s.take(of: work, copyID: id, note: nil) == nil)

        // A new date alone is not a change.
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: work.appendingPathComponent("a.txt").path)
        #expect(try await s.take(of: work, copyID: id, note: nil) == nil)

        try write("two", to: "a.txt", in: work)
        try write("new", to: "b.txt", in: work)
        try fm.removeItem(at: work.appendingPathComponent("gone.txt"))
        let second = try #require(try await s.take(of: work, copyID: id, note: nil))
        #expect(counts(second) == [3, 1, 1, 1])

        let reopened = store()
        #expect(try await reopened.snapshots(for: id) == [second, first])
        #expect(try await reopened.snapshots(for: UUID()).isEmpty)
        let tree = try await reopened.tree(for: first.id)
        #expect(tree.entries.map(\.path) == ["a.txt", "gone.txt", "sub/same.txt"])
        #expect(try text(tree, "a.txt") == "one")
        #expect(try text(tree, "gone.txt") == "bye")
        #expect(tree.resolve("nope") == nil)
        await #expect(throws: SnapshotError.notFound) { try await reopened.tree(for: UUID()) }
    }

    @Test func notesPersistAndClear() async throws {
        defer { cleanup() }
        let s = store()
        try write("a", to: "a", in: work)
        let snap = try #require(try await s.take(of: work, copyID: id, note: nil))
        try await s.setNote("release", for: snap.id)
        #expect(try await s.snapshots(for: id).first?.note == "release")
        #expect(try await store().snapshots(for: id).first?.note == "release")
        try await s.setNote(" ", for: snap.id)
        #expect(try await s.snapshots(for: id).first?.note == nil)
    }

    @Test func refusesLowSpaceAndOverlap() async throws {
        defer { cleanup() }
        try write("a", to: "a", in: work)
        let low = SnapshotStore(root: root, limits: StorageLimits(), freeBytes: { _ in 5 })
        await #expect(throws: SnapshotError.lowDiskSpace(free: 5, needed: 3_000_000_000)) { try await low.take(of: work, copyID: id, note: nil) }

        let link = base.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: base)
        await #expect(throws: SnapshotError.notAFolder(link.path)) { try await store().take(of: link, copyID: id, note: nil) }
        for rootInside in [work, work.appendingPathComponent("not/yet/made"), link.appendingPathComponent("work/h")] {
            let s = SnapshotStore(root: rootInside, limits: StorageLimits(), freeBytes: { _ in .max })
            await #expect(throws: SnapshotError.overlapsStore(work.path)) { try await s.take(of: work, copyID: id, note: nil) }
        }
        #expect(try fm.contentsOfDirectory(atPath: work.path) == ["a"])
    }

    @Test func unreadableItemsAreNeverRecordedAsRemoved() async throws {
        defer { cleanup() }
        let s = store()
        try write("a", to: "a", in: work)
        try write("b", to: "sub/b", in: work)
        let first = try #require(try await s.take(of: work, copyID: id, note: nil))
        let sub = work.appendingPathComponent("sub").path
        for mode in [0o000, 0o400] { // can't list; can list but not look inside
            #expect(chmod(sub, mode_t(mode)) == 0)
            await #expect(throws: SnapshotError.self) { try await s.take(of: work, copyID: id, note: nil) }
        }
        #expect(chmod(sub, 0o700) == 0)
        try write("changed", to: "a", in: work)
        #expect(chmod(work.path + "/a", 0) == 0)
        await #expect(throws: SnapshotError.unreadable(work.path + "/a")) { try await s.take(of: work, copyID: id, note: nil) }
        #expect(try await s.snapshots(for: id) == [first])
    }

    @Test func replacedFolderIsNotRecordedAsEmptied() async throws {
        defer { cleanup() }
        try write("a", to: "a", in: work)
        let first = try #require(try await store().take(of: work, copyID: id, note: nil))
        // The free-space check runs after the folder is identified, so use it to swap the folder mid-snapshot.
        let work = work, away = base.appendingPathComponent("away")
        let s = SnapshotStore(root: root, limits: StorageLimits(), freeBytes: { _ in
            try? FileManager.default.moveItem(at: work, to: away)
            try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
            return .max
        })
        await #expect(throws: SnapshotError.folderChanged(work.path)) { try await s.take(of: work, copyID: id, note: nil) }
        #expect(try await s.snapshots(for: id) == [first])
    }

    @Test func restoresIndependentCopyWithDatesAndPermissions() async throws {
        defer { cleanup() }
        let s = store()
        let date = Date(timeIntervalSince1970: 1_500_000_000.25)
        try write("run", to: "bin/run.sh", in: work)
        try write("locked", to: "locked", in: work)
        try write("old", to: "old", in: work)
        let run = work.appendingPathComponent("bin/run.sh").path
        try fm.setAttributes([.modificationDate: date, .posixPermissions: 0o755], ofItemAtPath: run)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: -1.5)], ofItemAtPath: work.path + "/old")
        #expect(chflags(work.path + "/locked", UInt32(UF_IMMUTABLE)) == 0)
        let snap = try #require(try await s.take(of: work, copyID: id, note: nil))
        #expect(chflags(work.path + "/locked", 0) == 0)

        let out = try await s.restore(snap.id, into: base, named: "back")
        #expect(out.lastPathComponent == "back")
        #expect(try FileTree.walk(out).map(\.path) == ["bin/run.sh", "locked", "old"])
        let attributes = try fm.attributesOfItem(atPath: out.path + "/bin/run.sh")
        #expect(attributes[.modificationDate] as? Date == date)
        #expect(attributes[.posixPermissions] as? Int == 0o755)
        #expect(try fm.attributesOfItem(atPath: out.path + "/old")[.modificationDate] as? Date == Date(timeIntervalSince1970: -1.5))

        let handle = try FileHandle(forWritingTo: out.appendingPathComponent("bin/run.sh"))
        try handle.write(contentsOf: Data("EDITED".utf8)); try handle.close()
        #expect(try text(try await s.tree(for: snap.id), "bin/run.sh") == "run")

        await #expect(throws: SnapshotError.destinationExists(out.path)) { try await s.restore(snap.id, into: base, named: "back") }
        for bad in ["", ".", "..", "a/b", "a\0b"] {
            await #expect(throws: SnapshotError.invalidName(bad)) { try await s.restore(snap.id, into: base, named: bad) }
        }
        await #expect(throws: SnapshotError.self) { try await s.restore(snap.id, into: root, named: "x") }
        #expect(try fm.contentsOfDirectory(atPath: base.path).sorted() == ["back", "store", "work"])
    }

    @Test func refusesDamagedOrEscapingHistory() async throws {
        defer { cleanup() }
        let s = store()
        try write("good", to: "a.txt", in: work)
        let snap = try #require(try await s.take(of: work, copyID: id, note: nil))
        let blob = root.appendingPathComponent("blobs/\(try blobNames()[0])")
        #expect(chmod(blob.path, 0o600) == 0)
        try Data("evil".utf8).write(to: blob)
        await #expect(throws: SnapshotError.damaged("a.txt")) { try await s.restore(snap.id, into: base, named: "r") }

        let url = manifest(snap), original = try String(contentsOf: url, encoding: .utf8)
        for path in ["../a.txt", "/a.txt", "x/../../a", "x//a"] {
            let escaped = path.replacingOccurrences(of: "/", with: "\\/")
            let changed = original.replacingOccurrences(of: "\"a.txt\"", with: "\"\(escaped)\"")
            #expect(changed != original)
            try Data(changed.utf8).write(to: url)
            await #expect(throws: SnapshotError.damaged(url.lastPathComponent)) { try await s.restore(snap.id, into: base, named: "r") }
        }
        // With a damaged manifest we can't know which blobs are needed, so prune must delete none.
        try Data().write(to: url)
        await #expect(throws: SnapshotError.self) { try await store().prune(now: Date()) }
        await #expect(throws: SnapshotError.self) { try await store().snapshots(for: id) }
        #expect(try blobNames().count == 1)
        #expect(try fm.contentsOfDirectory(atPath: base.path).sorted() == ["store", "work"])
    }

    @Test func prunesByAgeButKeepsNotedAndNewest() async throws {
        defer { cleanup() }
        let s = store()
        var taken: [Snapshot] = []
        for i in 0..<4 {
            try write("version \(i)", to: "a", in: work)
            taken.append(try #require(try await s.take(of: work, copyID: id, note: i == 1 ? "keep" : nil)))
        }
        #expect(try await s.prune(now: Date()).removedSnapshots == 0)
        let result = try await s.prune(now: Date().addingTimeInterval(91 * 86_400))
        #expect(result.removedSnapshots == 2)
        #expect(!result.needsAttention)
        #expect(try await s.snapshots(for: id) == [taken[3], taken[1]])
        #expect(try await store().snapshots(for: id) == [taken[3], taken[1]])
        #expect(try blobNames().count == 2)
        #expect(try text(try await s.tree(for: taken[1].id), "a") == "version 1")
    }

    @Test func repeatedPrunesCountBlobsCorrectly() async throws {
        defer { cleanup() }
        let s = store(), later = Date().addingTimeInterval(91 * 86_400)
        func save(_ text: String) async throws -> Snapshot {
            try write(text, to: "a", in: work)
            return try #require(try await s.take(of: work, copyID: id))
        }
        _ = try await save("one"); _ = try await s.prune()
        _ = try await save("two"); _ = try await s.prune()
        let last = try await save("one")
        // Both old ones go, but "one" is still used by the newest.
        #expect(try await s.prune(now: later).removedSnapshots == 2)
        #expect(try blobNames().count == 1)
        #expect(try text(try await s.tree(for: last.id), "a") == "one")
        // A blob that was deleted before is needed again.
        let again = try await save("two")
        _ = try await s.prune()
        #expect(try blobNames().count == 2)
        #expect(try text(try await s.tree(for: again.id), "a") == "two")
        // Damage is noticed even in a manifest that was already counted.
        try Data().write(to: manifest(again))
        await #expect(throws: SnapshotError.self) { try await s.prune(now: later) }
        #expect(try blobNames().count == 2)
    }

    @Test func prunesOldestFirstToFitAndReportsWhenItCannot() async throws {
        defer { cleanup() }
        let s = store()
        var taken: [Snapshot] = []
        for i in 0..<4 {
            // Fresh file each time, so each old version is held only by the history.
            try Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* (i + 3) &+ i) }).write(to: work.appendingPathComponent("big"), options: .atomic)
            taken.append(try #require(try await s.take(of: work, copyID: id, note: nil)))
        }
        let used = await s.usage()
        #expect(used > 2_900_000 && used < 3_500_000) // the newest is still shared with the folder
        var limits = StorageLimits(); limits.maxBytes = 2_500_000; limits.minimumFreeBytes = 0
        await s.updateLimits(limits)
        let result = try await s.prune(now: Date())
        #expect(result == { var r = PruneResult(); r.removedSnapshots = 1; r.freedBytes = result.freedBytes; r.usedBytes = result.usedBytes; return r }())
        #expect(result.freedBytes >= 1_000_000)
        #expect(try await s.snapshots(for: id) == taken[1...].reversed())
        limits.maxBytes = 10
        await s.updateLimits(limits)
        #expect(try await s.prune(now: Date()).needsAttention)
        #expect(try await s.snapshots(for: id) == [taken[3]])
    }

    @Test func recoversFromInterruptedRun() async throws {
        defer { cleanup() }
        try write("a", to: "a", in: work)
        let snap = try #require(try await store().take(of: work, copyID: id, note: nil))
        // Left by a crash: a locked half-made clone, and a blob whose manifest was never written.
        let leftover = root.appendingPathComponent("tmp/leftover")
        try Data("half".utf8).write(to: leftover)
        #expect(chflags(leftover.path, UInt32(UF_IMMUTABLE)) == 0)
        try Data("x".utf8).write(to: root.appendingPathComponent("blobs/\(String(repeating: "0", count: 64))"))
        let s = store()
        #expect(try await s.take(of: work, copyID: id, note: nil) == nil)
        #expect(!fm.fileExists(atPath: leftover.path))
        _ = try await s.prune(now: Date())
        #expect(try blobNames().count == 1)
        #expect(try text(try await s.tree(for: snap.id), "a") == "a")
        // A lost blob is saved again while the file still has the same contents.
        try fm.removeItem(at: root.appendingPathComponent("blobs/\(try blobNames()[0])"))
        #expect(try await s.take(of: work, copyID: id, note: nil) == nil)
        #expect(try text(try await s.tree(for: snap.id), "a") == "a")
    }

    @Test func blobsMatchTheirHashWhileFilesAreEdited() async throws {
        defer { cleanup() }
        let s = store(), work = work
        for i in 0..<20 { try write("seed \(i)", to: "f\(i)", in: work) }
        let writer = Task.detached {
            var n = 0
            while !Task.isCancelled {
                n += 1
                let url = work.appendingPathComponent("f\(n % 20)")
                if n % 7 == 0 { try? FileManager.default.removeItem(at: url) }
                else { try? Data(repeating: UInt8(truncatingIfNeeded: n), count: 300_000).write(to: url) }
            }
        }
        for _ in 0..<15 { _ = try await s.take(of: work, copyID: id, note: nil) }
        writer.cancel()
        await writer.value
        for name in try blobNames() {
            let data = try Data(contentsOf: root.appendingPathComponent("blobs/\(name)"))
            #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == name)
        }
        _ = try await s.take(of: work, copyID: id, note: nil)
        let newest = try #require(try await s.snapshots(for: id).first)
        let saved = try await s.tree(for: newest.id), live = try FileTree.folder(work)
        #expect(saved.entries.map(\.path) == live.entries.map(\.path))
        for e in live.entries {
            #expect(try Data(contentsOf: #require(saved.resolve(e.path))) == Data(contentsOf: #require(live.resolve(e.path))))
        }
        #expect(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("tmp").path).isEmpty)
    }

    @Test func cancellationSavesNothing() async throws {
        defer { cleanup() }
        try write("a", to: "a", in: work)
        let s = store(), work = work, id = id
        let task = Task { withUnsafeCurrentTask { $0?.cancel() }; return try await s.take(of: work, copyID: id, note: nil) }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await s.snapshots(for: id).isEmpty)
    }

    /// Point FMS_TEST_OTHER_VOLUME at a throwaway non-APFS disk image to cover the copy fallback.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FMS_TEST_OTHER_VOLUME"] != nil))
    func copiesWhenCloningIsImpossible() async throws {
        defer { cleanup() }
        let other = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FMS_TEST_OTHER_VOLUME"]!)
        let away = other.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: away) }
        try write(String(repeating: "z", count: 100_000), to: "a", in: work)
        let s = SnapshotStore(root: away, limits: { var l = StorageLimits(); l.minimumFreeBytes = 0; return l }())
        let snap = try #require(try await s.take(of: work, copyID: id, note: nil))
        #expect(try await s.take(of: work, copyID: id, note: nil) == nil)
        #expect(await s.usage() >= 100_000)
        let out = try await s.restore(snap.id, into: base, named: "from")
        #expect(try Data(contentsOf: out.appendingPathComponent("a")) == Data(contentsOf: work.appendingPathComponent("a")))
        let there = try await s.restore(snap.id, into: other, named: "r-\(UUID().uuidString)")
        try fm.removeItem(at: there)
        let full = SnapshotStore(root: away, limits: { var l = StorageLimits(); l.minimumFreeBytes = 10; return l }(), freeBytes: { _ in 100 })
        try write(String(repeating: "y", count: 1000), to: "b", in: work)
        await #expect(throws: SnapshotError.lowDiskSpace(free: 100, needed: 1010)) { try await full.take(of: work, copyID: id, note: nil) }
    }
}
