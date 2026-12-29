import AppKit
import Foundation
import SQLite3
import Testing
@testable import FMS
@testable import FMSCore

/// Stands in for the Trash inside the test's own folder, or records what really went to the Trash.
private final class Bin: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    private var isBusy = false
    var items: [URL] { lock.withLock { urls } }
    var started: Bool { lock.withLock { isBusy } }

    func hook(in folder: URL, delay: TimeInterval = 0) -> @Sendable (URL) throws -> URL? {
        { url in
            let place = folder.appendingPathComponent(".bin/\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            let target = place.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            self.lock.withLock { self.urls.append(target); self.isBusy = true }
            Thread.sleep(forTimeInterval: delay)
            return target
        }
    }

    func recordingRealTrash(delay: TimeInterval = 0) -> @Sendable (URL) throws -> URL? {
        { url in
            var result: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &result)
            if let place = result as URL? { self.lock.withLock { self.urls.append(place) } }
            self.lock.withLock { self.isBusy = true }
            Thread.sleep(forTimeInterval: delay)
            return result as URL?
        }
    }
}

@MainActor @Suite(.serialized) final class SafetyTests {
    let home: URL
    private let bin = Bin()
    let fm = FileManager.default

    init() throws { home = try makeTempFolder() }
    deinit {
        chmod(home.appendingPathComponent("Code").path, 0o755)
        try? FileManager.default.removeItem(at: home)
    }

    func at(_ path: String) -> URL { home.appendingPathComponent(path) }
    func text(_ path: String) -> String? { try? String(contentsOf: at(path), encoding: .utf8) }
    func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
    func finderMove(_ from: String, _ to: String) throws { try fm.moveItem(at: at(from), to: at(to)) }

    /// `mark` makes a copy recognisable; every copy shares the other files.
    func makeCopy(_ path: String, _ mark: String) throws {
        for file in ["package.json", "a.js", "b.js", "c.js", "d.js"] { try write(file, to: "\(path)/\(file)", in: home) }
        try write(mark, to: "\(path)/mark.txt", in: home)
    }

    func launch() async -> AppModel {
        let model = AppModel(testHome: home)
        model.actions.trashItem = bin.hook(in: home)
        await model.start()
        if model.isReady, !model.settings.onboarded { await model.finishOnboarding() }
        return model
    }

    func shopModel() async throws -> (model: AppModel, shop: UUID, copy: UUID) {
        try makeCopy("Code/Shop", "original")
        try makeCopy("Code/Shop copy", "second")
        let model = await launch()
        return (model, try id(model, "Code/Shop"), try id(model, "Code/Shop copy"))
    }

    func id(_ model: AppModel, _ path: String) throws -> UUID { try #require(model.copy(at: at(path))?.id, "nothing tracked at \(path)") }
    func store() throws -> Store { try Store(url: at("Library/Application Support/FMS/fms.sqlite")) }

    func sql(_ text: String) {
        var db: OpaquePointer?
        #expect(sqlite3_open(at("Library/Application Support/FMS/fms.sqlite").path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
    }

    func editMemory(_ change: (inout [RememberedCopy]) throws -> Void) async throws {
        let store = try store()
        var memory = try JSONDecoder().decode([RememberedCopy].self, from: try #require(try await store.setting("memory")))
        try change(&memory)
        try await store.setSetting("memory", JSONEncoder().encode(memory))
    }

    // MARK: Keeping history with the right folder

    enum Before: CaseIterable { case rescan, pin, snapshot }

    @Test(arguments: Before.allCases) func foldersSwappedInFinderKeepTheirOwnHistory(_ first: Before) async throws {
        let (model, shop, copy) = try await shopModel()
        try finderMove("Code/Shop", "Code/Shop old")
        try finderMove("Code/Shop copy", "Code/Shop")
        switch first {
        case .rescan: break
        case .pin: await model.pin(shop, in: try #require(model.project(containing: shop)?.id))
        case .snapshot: await model.snapshotNow(shop, note: "n")
        }
        await model.rescan()
        #expect(model.copy(shop)?.name == "Shop old" && model.copy(copy)?.name == "Shop")
        for (id, mark) in [(shop, "original"), (copy, "second")] {
            for snapshot in model.snapshots[id] ?? [] {
                let tree = try await model.changes(in: snapshot).new
                let saved = try String(contentsOf: try #require(tree.resolve("mark.txt")), encoding: .utf8)
                #expect(saved == mark)
            }
        }
        #expect(model.problem == nil)
    }

    @Test func aDifferentFolderAtAnOldPathStartsItsOwnHistory() async throws {
        let (model, shop, _) = try await shopModel()
        try finderMove("Code/Shop", ".gone")
        for name in ["package.json", "x.py", "y.py", "z.py"] { try write("unrelated \(name)", to: "Code/Shop/\(name)", in: home) }
        await model.rescan()
        #expect(try id(model, "Code/Shop") != shop)
        try fm.removeItem(at: at("Code/Shop"))
        try finderMove(".gone", "Code/Shop")
        await model.rescan()
        #expect(try id(model, "Code/Shop") == shop)
        // The same project put back from a backup is a new folder on disk, but does continue the history.
        try fm.copyItem(at: at("Code/Shop"), to: at(".backup"))
        try fm.removeItem(at: at("Code/Shop"))
        try finderMove(".backup", "Code/Shop")
        await model.rescan()
        #expect(try id(model, "Code/Shop") == shop)
        #expect(model.snapshots[shop]?.count == 1)
    }

    /// A reused inode number and a folder on another disk with the same number look alike: number equal, birth date not.
    @Test func anEqualInodeNumberIsNotEnough() async throws {
        let (first, shop, _) = try await shopModel()
        #expect(first.problem == nil)
        try fm.removeItem(at: at("Code/Shop"))
        for name in ["package.json", "x.py", "y.py"] { try write("unrelated", to: "Work/Blog/\(name)", in: home) }
        let reused = try #require(CopyMemory.inode(at("Work/Blog")))
        try await editMemory { memory in
            let i = try #require(memory.firstIndex { $0.copy.id == shop })
            memory[i].inode = reused
        }
        let second = await launch()
        #expect(try id(second, "Work/Blog") != shop)
    }

    @Test func ofTwoRememberedCopiesTheTrackedOneWins() async throws {
        let (_, shop, _) = try await shopModel()
        try await editMemory { memory in
            var ghost = try #require(memory.first { $0.copy.id == shop })
            ghost.copy.id = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
            ghost.copy.url = at("Code/Earlier")
            memory.insert(ghost, at: 0)
        }
        try finderMove("Code/Shop", "Code/Bakery")
        let second = await launch()
        #expect(try id(second, "Code/Bakery") == shop)
    }

    @Test func aCopyWithoutProjectFilesStaysWhenItsSiblingLeaves() async throws {
        for name in ["Notes", "Notes copy"] {
            for file in ["a.txt", "b.txt"] { try write(file, to: "Docs/\(name)/\(file)", in: home) }
        }
        let model = await launch()
        let notes = try id(model, "Docs/Notes"), copy = try id(model, "Docs/Notes copy")
        await model.archive(at("Docs/Notes copy"))
        await model.rescan()
        #expect(model.copy(notes)?.status == .current && model.copy(copy)?.status == .archived)
        #expect(model.projects.count == 1 && model.problem == nil)
    }

    @Test func losingAccessForAWhileKeepsProjectsAndPins() async throws {
        let (model, shop, copy) = try await shopModel()
        let older = model.copy(shop)?.status == .current ? copy : shop
        await model.pin(older, in: try #require(model.project(containing: shop)?.id))
        chmod(at("Code").path, 0)
        await model.rescan()
        #expect(model.copy(shop) != nil && model.copy(copy) != nil)
        #expect(model.copyProblems[shop] != nil)
        chmod(at("Code").path, 0o755)
        await model.rescan()
        #expect(model.copy(older)?.status == .current && model.projects.count == 1)
        #expect(model.copyProblems[shop] == nil)
    }

    @Test func archivedBadgeFollowsTheRealPlace() async throws {
        let (model, shop, copy) = try await shopModel()
        await model.archive(at("Code/Shop copy"))
        try finderMove("FMS Archive/Shop copy", "Code/Shop copy")
        try finderMove("Code/Shop", "FMS Archive/Shop")
        await model.rescan()
        #expect(model.copy(copy)?.status == .current && model.copy(shop)?.status == .archived)
    }

    @Test func actionsThroughALinkedFolderAreFollowed() async throws {
        let (model, shop, _) = try await shopModel()
        try fm.createSymbolicLink(at: at("link"), withDestinationURL: at("Code"))
        await model.rename(at("link/Shop"), to: "Store")
        for _ in 0..<100 where model.copy(shop)?.name != "Store" { try await Task.sleep(for: .milliseconds(50)) }
        #expect(model.copy(shop)?.url.path == at("Code/Store").path)
    }

    // MARK: Overlapping work

    @Test func onlyOneActionRunsAtATimeAndQuittingWaitsForIt() async throws {
        let (model, shop, _) = try await shopModel()
        model.actions.trashItem = bin.hook(in: home, delay: 1)
        let trashing = Task { await model.trash(self.at("Code/Shop")) }
        while !bin.started { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await model.rename(at("Code/Shop copy"), to: "X") == nil)
        #expect(model.problem != nil && exists(at("Code/Shop copy")))
        // Quit now. Whatever was done must be on record before the app is gone.
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        #expect(try await store().operations(limit: 10).map(\.kind) == [.trash])
        #expect(await trashing.value)
        await model.undo(try #require(model.operations.first))
        await model.rescan()
        #expect(try id(model, "Code/Shop") == shop)
    }

    @Test func aRescanAskedForWhileSnapshotsAreSavedStillHappens() async throws {
        for i in 0..<1500 { try write("\(i)", to: "Code/Shop/f\(i)", in: home) }
        try write("p", to: "Code/Shop/package.json", in: home)
        let model = AppModel(testHome: home)
        await model.start()
        let first = Task { await model.finishOnboarding() }
        while model.projects.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        try #require(model.isScanning)
        try makeCopy("Code/Blog", "new")
        await model.rescan()
        await first.value
        #expect(model.copy(at: at("Code/Blog")) != nil)
    }

    @Test func aScanSurvivesOverlappingWork() async throws {
        let (model, shop, copy) = try await shopModel()
        let project = try #require(model.project(containing: shop)?.id)
        for round in 0..<12 {
            try makeCopy("Code/Shop \(round + 5)", "round \(round)")
            async let scan: Void = model.rescan()
            try await Task.sleep(for: .milliseconds(round * 4))
            async let saved = model.snapshotNow(shop)
            async let pinned: Void = model.pin(round % 2 == 0 ? shop : copy, in: project)
            async let renamed = model.rename(at("Code/Shop \(round + 5)"), to: "Shop v\(round + 5)")
            _ = await (scan, saved, pinned, renamed)
            #expect(model.copy(round % 2 == 0 ? shop : copy)?.status == .current)
            #expect(model.copy(at: at("Code/Shop v\(round + 5)")) != nil, "round \(round)")
        }
        #expect(model.project(project)?.copies.count == 14)
        #expect(Set(model.projects.flatMap(\.copies).map(\.url.path)).count == 14)
        await model.split(copy)
        async let scan: Void = model.rescan()
        async let archived = model.archive(at("Code/Shop"))
        _ = await (scan, archived)
        #expect(model.copy(shop)?.status == .archived && model.projects.count == 2)
        let other = try #require(model.project(containing: copy)?.id)
        async let again: Void = model.rescan()
        await model.merge(other, into: project)
        await again
        #expect(model.projects.count == 1 && model.project(project)?.copies.count == 14 && model.problem == nil)
        #expect(try await store().projects() == model.projects)
    }

    @Test func aFolderMovedDuringItsSnapshotIsNotSavedAsEmptied() async throws {
        try makeCopy("Shop", "x")
        let from = at("Shop"), to = at("Moved")
        let history = SnapshotStore(root: at("h"), limits: StorageLimits(), freeBytes: { _ in
            try? FileManager.default.moveItem(at: from, to: to)
            return .max
        })
        let id = UUID()
        await #expect(throws: (any Error).self) { try await history.take(of: from, copyID: id) }
        #expect(try await history.snapshots(for: id).isEmpty)
    }

    /// The app was killed after an action was recorded but before the projects were saved.
    @Test func anActionRecordedJustBeforeACrashIsPickedUp() async throws {
        let (_, shop, _) = try await shopModel()
        let op = try FileActions(archiveRoot: at("FMS Archive")).archive(at("Code/Shop"))
        try await store().record(op)
        let second = await launch()
        #expect(second.copy(shop)?.status == .archived)
        await second.undo(try #require(second.operations.first))
        #expect(text("Code/Shop/mark.txt") == "original" && second.copy(shop)?.url.path == at("Code/Shop").path)
    }

    // MARK: Undo

    @Test func undoNeverTouchesAnotherFolderAtTheSamePlace() throws {
        var actions = FileActions(archiveRoot: at("Archive"))
        actions.trashItem = bin.hook(in: home)
        try makeCopy("Shop", "original")
        try makeCopy("Real", "real work")
        let duplicated = try actions.duplicate(at("Shop"))
        try finderMove("Shop copy", "Kept")
        try finderMove("Real", "Shop copy")
        #expect(throws: FileActionError.self) { try actions.undo(duplicated) }
        #expect(text("Shop copy/mark.txt") == "real work")

        let renamed = try actions.rename(at("Shop"), to: "Store")
        try finderMove("Store", "Store 2")
        try finderMove("Shop copy", "Store")
        #expect(throws: FileActionError.self) { try actions.undo(renamed) }
        #expect(text("Store/mark.txt") == "real work" && !exists(at("Shop")))
    }

    @Test func undoingANewFolderKeepsWhatWasPutInIt() throws {
        var actions = FileActions(archiveRoot: at("Archive"))
        actions.trashItem = bin.hook(in: home)
        let op = try actions.createFolder(in: home, named: "New")
        try write("work", to: "New/work.txt", in: home)
        #expect(throws: FileActionError.self) { try actions.undo(op) }
        #expect(text("New/work.txt") == "work")
        try fm.removeItem(at: at("New/work.txt"))
        try write("", to: "New/.DS_Store", in: home)
        #expect(try actions.undo(op).undone && !exists(at("New")))
    }

    @Test func undoAfterRelaunchOutOfOrderAndWithARenamedParent() async throws {
        let (first, shop, _) = try await shopModel()
        await first.rename(at("Code/Shop"), to: "Store")
        await first.rename(at("Code/Store"), to: "Bakery")
        await first.rename(at("Code"), to: "Work")
        let model = await launch()
        #expect(try id(model, "Work/Bakery") == shop)
        let ops = model.operations
        try #require(ops.count == 3)
        for older in [ops[1], ops[2]] {
            model.problem = nil
            await model.undo(older)
            #expect(model.problem != nil && text("Work/Bakery/mark.txt") == "original")
        }
        model.problem = nil
        await model.undo(ops[0])
        // The original place is taken.
        try write("other", to: "Code/Store/o.txt", in: home)
        await model.undo(ops[1])
        #expect(model.problem != nil && text("Code/Bakery/mark.txt") == "original" && text("Code/Store/o.txt") == "other")
        #expect(model.operations.first { $0.id == ops[1].id }?.undone == false)
        try fm.removeItem(at: at("Code/Store"))
        model.problem = nil
        await model.undo(ops[1])
        await model.undo(ops[2])
        #expect(model.problem == nil && model.copy(shop)?.url.path == at("Code/Shop").path)
    }

    @Test func anActionOnACopyReplacedInFinderIsRefused() async throws {
        let (model, _, _) = try await shopModel()
        let card = try #require(model.copy(at: at("Code/Shop copy")))
        try finderMove("Code/Shop copy", "Code/Shop kept")
        try finderMove("Code/Shop", "Code/Shop copy")
        #expect(await model.trash(card.url) == false)
        #expect(model.problem != nil && text("Code/Shop copy/mark.txt") == "original")
    }

    // MARK: Restoring

    @Test(arguments: ["Ünï ça\u{301}", String(repeating: "👨‍👩‍👧‍👦", count: 22), ".hidden", String(repeating: "a", count: 255), " spaced ", "-rf", "a:b"])
    func restoresUnderOddNames(_ name: String) async throws {
        try makeCopy("Shop/\(name)", "x")
        let history = SnapshotStore(root: at("h"), limits: StorageLimits(), freeBytes: { _ in .max })
        let snapshot = try #require(try await history.take(of: at("Shop"), copyID: UUID()))
        let restored = try await history.restore(snapshot.id, into: at("Shop"), named: "r")
        #expect(try String(contentsOf: restored.appendingPathComponent("\(name)/mark.txt"), encoding: .utf8) == "x")
        let named = try await history.restore(snapshot.id, into: home, named: name)
        #expect(try fm.contentsOfDirectory(atPath: self.home.path).contains { $0 == name } && exists(named))
        await #expect(throws: SnapshotError.self) { try await history.restore(snapshot.id, into: self.home, named: name) }
        try fm.moveItem(at: named, to: at("z")) // a long name inside itself is too deep for removeItem
    }

    @Test func refusedRestoresLeaveNothingBehind() async throws {
        try makeCopy("Shop", "x")
        let history = SnapshotStore(root: at("h"), limits: StorageLimits(), freeBytes: { _ in .max })
        let snapshot = try #require(try await history.take(of: at("Shop"), copyID: UUID()))
        try fm.createSymbolicLink(at: at("dangling"), withDestinationURL: at("nowhere"))
        try fm.createDirectory(at: at("locked"), withIntermediateDirectories: true)
        chmod(at("locked").path, 0o555)
        defer { chmod(at("locked").path, 0o755) }
        let before = try fm.contentsOfDirectory(atPath: home.path).sorted()
        for (parent, name) in [("", String(repeating: "a", count: 256)), ("", "dangling"), ("", "Shop"), ("locked", "r"), ("h", "r"), ("dangling", "r"), ("Shop/mark.txt", "r")] {
            await #expect(throws: SnapshotError.self, "\(parent)/\(name)") { try await history.restore(snapshot.id, into: parent.isEmpty ? self.home : self.at(parent), named: name) }
        }
        #expect(try fm.contentsOfDirectory(atPath: home.path).sorted() == before)
        #expect(try fm.contentsOfDirectory(atPath: at("locked").path).isEmpty)
    }

    @Test func fullLengthNamesAreNeverCutShort() throws {
        let name = String(repeating: "é", count: 127) // 254 or 381 bytes, depending on form
        var actions = FileActions(archiveRoot: at("Archive"))
        actions.trashItem = bin.hook(in: home)
        try makeCopy(name, "long")
        #expect(throws: FileActionError.self) { try actions.duplicate(self.at(name)) }
        #expect(try fm.contentsOfDirectory(atPath: home.path).count == 1)
        let op = try actions.archive(at(name))
        #expect(op.destination.lastPathComponent == name)
        _ = try actions.undo(op)
        #expect(text("\(name)/mark.txt") == "long")
    }

    // MARK: Damaged data

    @Test(arguments: ["settings", "memory"]) func aDamagedValueIsReportedAndKept(_ key: String) async throws {
        let (_, shop, _) = try await shopModel()
        let junk = Data("{damaged".utf8)
        var before = try await store().setting("memory")
        try await store().setSetting(key, junk)
        if key == "memory" { before = junk }
        let model = await launch()
        #expect(model.problem != nil && !model.isReady)
        await model.rescan()
        model.problem = nil
        await model.update(AppSettings())
        #expect(model.problem != nil)
        model.problem = nil
        #expect(await model.trash(at("Code/Shop")) == false)
        #expect(model.problem != nil && exists(at("Code/Shop")))
        let store = try store()
        #expect(try await store.setting(key) == junk)
        #expect(try await store.setting("memory") == before)
        #expect(try await store.projects().flatMap(\.copies).contains { $0.id == shop })
    }

    @Test func aDamagedOrReadOnlyDatabaseIsReportedAndKept() async throws {
        let file = at("Library/Application Support/FMS/fms.sqlite")
        try write(String(repeating: "not a database ", count: 500), to: "Library/Application Support/FMS/fms.sqlite", in: home)
        let junk = try Data(contentsOf: file)
        let broken = await launch()
        #expect(broken.problem != nil)
        broken.problem = nil
        await broken.update(AppSettings())
        #expect(try broken.problem != nil && Data(contentsOf: file) == junk)
        try fm.removeItem(at: file)

        let (_, shop, _) = try await shopModel()
        sql("PRAGMA wal_checkpoint(TRUNCATE)")
        let saved = try Data(contentsOf: file)
        // A new file, because SQLite may reuse this process's earlier writable handle.
        for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: file.path + suffix) }
        try saved.write(to: file)
        chmod(file.path, 0o444)
        let model = await launch()
        #expect(model.problem?.contains("readonly") == true && model.copy(shop) != nil)
        #expect(await model.rename(at("Code/Shop"), to: "Store") != nil)
        #expect(model.problem?.contains("until you quit") == true)
        await model.undo(try #require(model.operations.first))
        #expect(try Data(contentsOf: file) == saved && exists(at("Code/Shop")))
        chmod(file.path, 0o644)
        #expect(await launch().copy(shop) != nil)
    }

    @Test func anActionThatCannotBeRecordedCanStillBeUndone() async throws {
        let (model, shop, _) = try await shopModel()
        sql("CREATE TRIGGER t BEFORE INSERT ON operations BEGIN SELECT RAISE(ABORT, 'disk trouble'); END")
        #expect(await model.rename(at("Code/Shop"), to: "Store") != nil) // it did happen
        #expect(model.problem?.contains("disk trouble") == true && model.copy(shop)?.name == "Store")
        await model.undo(try #require(model.operations.first))
        #expect(model.copy(shop)?.name == "Shop" && exists(at("Code/Shop")))
    }

    @Test func damagedHistoryIsReportedAndKept() async throws {
        let (_, shop, _) = try await shopModel()
        let history = at("Library/Application Support/FMS/History")
        let folder = history.appendingPathComponent("snapshots/\(shop.uuidString)")
        let manifest = folder.appendingPathComponent(try #require(try fm.contentsOfDirectory(atPath: folder.path).first))
        try Data("{".utf8).write(to: manifest)
        let blobs = try fm.contentsOfDirectory(atPath: history.appendingPathComponent("blobs").path).sorted()
        try write("edited", to: "Code/Shop/a.js", in: home)
        let model = await launch()
        #expect(model.copyProblems[shop] != nil && model.problem != nil)
        #expect(try Data(contentsOf: manifest) == Data("{".utf8))
        #expect(try Set(fm.contentsOfDirectory(atPath: history.appendingPathComponent("blobs").path)).isSuperset(of: blobs))
        // A locked history folder, then a file where the folder should be.
        chmod(history.path, 0)
        let locked = await launch()
        #expect(locked.copyProblems[shop] != nil)
        chmod(history.path, 0o700)
        try fm.moveItem(at: history, to: at("h"))
        try Data("mine".utf8).write(to: history)
        let blocked = await launch()
        #expect(try blocked.copyProblems[shop] != nil && Data(contentsOf: history) == Data("mine".utf8))
    }

    // MARK: Two disks. Run with FMS_TEST_DISK_IMAGE=1 swift test --skip-build --filter betweenTwoDisks

    @discardableResult private func hdiutil(_ arguments: String...) throws -> Int32 {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        tool.arguments = arguments
        tool.standardOutput = FileHandle.nullDevice
        try tool.run()
        tool.waitUntilExit()
        return tool.terminationStatus
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FMS_TEST_DISK_IMAGE"] != nil))
    func betweenTwoDisks() async throws {
        let disk = try makeTempFolder(), image = at(".disk.dmg") // mounted outside the scanned home
        defer { rmdir(disk.path) } // runs after the detach below; never deletes contents
        try #require(try hdiutil("create", "-quiet", "-size", "20m", "-fs", "APFS", "-volname", "FMSTest", image.path) == 0)
        // Names only our own mount point, so no other image can be detached.
        defer { _ = try? hdiutil("detach", "-quiet", "-force", disk.path) }
        try #require(try hdiutil("attach", "-quiet", "-nobrowse", "-mountpoint", disk.path, image.path) == 0)
        defer { for url in bin.items { try? fm.removeItem(at: url) } }

        let (model, shop, copy) = try await shopModel()
        model.actions.trashItem = bin.recordingRealTrash()
        let there = disk.appendingPathComponent("Shop")
        #expect(await model.move(at("Code/Shop"), into: disk) != nil)
        #expect(!exists(at("Code/Shop")) && exists(there) && model.copy(shop)?.url.path == there.path)
        #expect(try fm.contentsOfDirectory(atPath: disk.path).filter { $0.hasPrefix(".fms-") }.isEmpty)
        await model.rescan()
        #expect(model.copy(shop)?.url.path == there.path, "dropped once it left the home folder")
        await model.undo(try #require(model.operations.first))
        await model.rescan()
        #expect(model.copy(shop)?.url.path == at("Code/Shop").path && text("Code/Shop/mark.txt") == "original")
        #expect(model.snapshots[shop]?.count == 1 && !exists(there))

        // A scan that starts and would end while the original is already gone.
        model.actions.trashItem = bin.recordingRealTrash(delay: 1.5)
        let count = bin.items.count
        let moving = Task { await model.move(self.at("Code/Shop copy"), into: disk) }
        while bin.items.count == count { try await Task.sleep(for: .milliseconds(5)) }
        async let scan: Void = model.rescan()
        #expect(await moving.value != nil)
        await scan
        #expect(model.copy(copy)?.url.path == disk.appendingPathComponent("Shop copy").path)

        // Killed after the move was recorded, before the projects were.
        var actions = model.actions
        actions.trashItem = bin.recordingRealTrash()
        let op = try actions.move(at("Code/Shop"), into: disk)
        try await store().record(op)
        let second = await launch()
        #expect(second.copy(shop)?.url.path == there.path)

        // Copies on other disks get no automatic history.
        try Data("edited there".utf8).write(to: there.appendingPathComponent("mark.txt"))
        await second.rescan()
        #expect(second.snapshots[shop]?.count ?? 1 == 1 && second.copy(shop)?.status != .archived)

        // Unplugged, then back.
        try #require(try hdiutil("detach", "-quiet", "-force", disk.path) == 0)
        await second.rescan()
        try #require(try hdiutil("attach", "-quiet", "-nobrowse", "-mountpoint", disk.path, image.path) == 0)
        await second.rescan()
        #expect(second.copy(shop)?.url.path == there.path && second.copy(copy) != nil && second.problem == nil)

        // The disk is too small: nothing may be left behind or lost.
        try Data(count: 40_000_000).write(to: at("Code/big.bin"))
        #expect(await second.move(at("Code/big.bin"), into: disk) == nil)
        #expect(try exists(at("Code/big.bin")) && !fm.contentsOfDirectory(atPath: disk.path).contains { $0.hasPrefix(".fms-") || $0 == "big.bin" })
    }
}
