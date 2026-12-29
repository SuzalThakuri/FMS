import Foundation
import SQLite3
import Testing
@testable import FMSCore

@Suite struct StoreTests {
    private func project(_ name: String, id: UUID = UUID()) -> Project {
        // A sub-microsecond date, as `lstat` produces.
        let edit = Date(timeIntervalSince1970: 1_798_500_000.123456789)
        let copy = ProjectCopy(url: URL(fileURLWithPath: "/tmp/\(name) copy #1"), lastEdit: edit,
                               fileCount: 3, byteSize: 42, status: .current, assignedByUser: true)
        return Project(id: id, name: name, copies: [copy], pinnedCopyID: copy.id)
    }

    @Test func projectsSurviveReopenInOrder() async throws {
        let folder = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("fms.sqlite")
        let saved = [project("Zed"), project("Alpha")]
        try await Store(url: url).save(saved)
        let loaded = try await Store(url: url).projects()
        #expect(loaded == saved)
    }

    @Test func failedSaveKeepsPreviousData() async throws {
        let folder = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Store(url: folder.appendingPathComponent("db"))
        let old = [project("Old")]
        try await store.save(old)
        let id = UUID()
        await #expect(throws: StoreError.self) {
            try await store.save([project("A", id: id), project("B", id: id)])
        }
        #expect(try await store.projects() == old)
        try await store.save([])
        #expect(try await store.projects().isEmpty)
    }

    @Test func operationsUpsertNewestFirst() async throws {
        let folder = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Store(url: folder.appendingPathComponent("db"))
        let a = URL(fileURLWithPath: "/tmp/a"), b = URL(fileURLWithPath: "/tmp/b")
        var first = FileOperation(kind: .rename, source: a, destination: b, date: Date(timeIntervalSince1970: 1.5))
        let second = FileOperation(kind: .trash, source: b, destination: a, date: Date(timeIntervalSince1970: 2.5))
        try await store.record(first)
        try await store.record(second)
        first.undone = true
        try await store.record(first)
        #expect(try await store.operations(limit: 10) == [second, first])
        #expect(try await store.operations(limit: 1) == [second])
        #expect(try await store.operations(limit: -1).isEmpty)
    }

    @Test func settings() async throws {
        let folder = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Store(url: folder.appendingPathComponent("db"))
        #expect(try await store.setting("k") == nil)
        try await store.setSetting("k", Data([1, 2]))
        try await store.setSetting("k", Data([3]))
        #expect(try await store.setting("k") == Data([3]))
        try await store.setSetting("k", Data())
        #expect(try await store.setting("k") == Data())
        try await store.setSetting("k", nil)
        #expect(try await store.setting("k") == nil)
    }

    @Test func corruptDatabaseThrowsAndIsLeftAlone() throws {
        let folder = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("db")
        let junk = Data(String(repeating: "not a database ", count: 500).utf8)
        try junk.write(to: url)
        #expect(throws: StoreError.self) { try Store(url: url) }
        #expect(try Data(contentsOf: url) == junk)
    }

    @Test func newerVersionIsRefused() throws {
        let folder = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("db")
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "PRAGMA user_version = 99", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let before = try Data(contentsOf: url)
        #expect(throws: StoreError.self) { try Store(url: url) }
        #expect(try Data(contentsOf: url) == before)
    }
}
