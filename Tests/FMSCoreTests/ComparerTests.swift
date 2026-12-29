import Foundation
import Testing
@testable import FMSCore

private let comparer = Comparer()

private func git(_ args: [String], in folder: URL) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = ["-C", folder.path, "-c", "user.name=Zoë", "-c", "user.email=z@x", "-c", "commit.gpgsign=false"] + args
    p.standardOutput = FileHandle.nullDevice
    try p.run(); p.waitUntilExit()
    #expect(p.terminationStatus == 0)
}

@Test func compareFindsAddedRemovedModifiedSorted() throws {
    let a = try makeTempFolder(), b = try makeTempFolder()
    defer { for u in [a, b] { try? FileManager.default.removeItem(at: u) } }
    try write("same", to: "same.txt", in: a); try write("same", to: "same.txt", in: b)
    try write("aaaa", to: "ünï 漢.txt", in: a); try write("aaab", to: "ünï 漢.txt", in: b)
    try write("", to: "empty", in: a); try write("", to: "empty", in: b)
    try write("1", to: "grow", in: a); try write("12", to: "grow", in: b)
    try write("x", to: "old/gone", in: a)
    try write("", to: "new", in: b)
    let old = try FileTree.folder(a), new = try FileTree.folder(b)
    let changes = try comparer.compare(old, new)
    #expect(changes.map(\.path) == ["grow", "new", "old/gone", "ünï 漢.txt"])
    #expect(changes.map(\.kind) == [.modified, .added, .removed, .modified])
    #expect(changes[0].oldSize == 1 && changes[0].newSize == 2)
    #expect(try !comparer.areIdentical(old, new))
    #expect(try comparer.areIdentical(old, old))
}

@Test func compareTrustsHashesOnlyWhenBothKnownAndThrowsWhenUnreadable() throws {
    func tree(_ hash: String?, at: TimeInterval = 0) -> FileTree {
        FileTree(entries: [FileEntry(path: "f", size: 1, modified: Date(timeIntervalSince1970: at), hash: hash)], resolve: { _ in nil })
    }
    #expect(try comparer.compare(tree("a"), tree("a", at: 9)).isEmpty)
    #expect(try comparer.compare(tree("a"), tree("b")).map(\.kind) == [.modified])
    #expect(throws: (any Error).self) { try comparer.compare(tree("a"), tree(nil)) }
    #expect(throws: (any Error).self) { try comparer.areIdentical(tree(nil), tree(nil)) }
}

@Test func compareHonoursCancellation() async {
    let tree = FileTree(entries: [FileEntry(path: "f", size: 1, modified: .now, hash: "a")], resolve: { _ in nil })
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try comparer.compare(tree, tree)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test func lineDiffNumbersLinesAndHandlesMissingNewline() throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    try write("one\ntwo\nthree", to: "-old ü.txt", in: root)
    try write("one\n2\nthree\n", to: "new.txt", in: root)
    let old = root.appendingPathComponent("-old ü.txt"), new = root.appendingPathComponent("new.txt")
    let lines = try #require(try comparer.lineDiff(old: old, new: new))
    #expect(lines.map(\.kind) == [.hunk, .context, .removed, .removed, .added, .added])
    #expect(lines.map(\.text).dropFirst() == ["one", "two", "three", "2", "three"])
    #expect(lines.map(\.oldNumber) == [nil, 1, 2, 3, nil, nil])
    #expect(lines.map(\.newNumber) == [nil, 1, nil, nil, 2, 3])
    #expect(try comparer.lineDiff(old: old, new: old) == [])
}

@Test func lineDiffHandlesEmptySidesBinaryAndLargeFiles() throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    try write("a\n-- b\n", to: "f", in: root)
    try write("", to: "empty", in: root)
    try write("a\0b", to: "bin", in: root)
    try write(String(repeating: "x", count: 2_000_001), to: "big", in: root)
    func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    #expect(try comparer.lineDiff(old: nil, new: url("f"))?.map(\.kind) == [.hunk, .added, .added])
    #expect(try comparer.lineDiff(old: url("f"), new: nil)?.map(\.text).dropFirst() == ["a", "-- b"])
    #expect(try comparer.lineDiff(old: nil, new: url("empty")) == [])
    #expect(try comparer.lineDiff(old: url("bin"), new: url("f")) == nil)
    #expect(try comparer.lineDiff(old: nil, new: url("big")) == nil)
    #expect(throws: (any Error).self) { try comparer.lineDiff(old: url("missing"), new: nil) }
    try FileManager.default.createSymbolicLink(at: url("link"), withDestinationURL: url("f"))
    #expect(throws: (any Error).self) { try comparer.lineDiff(old: nil, new: url("link")) }
}

@Test func gitLogReadsOwnRepoOnly() throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    #expect(try comparer.gitLog(root, limit: 10) == [])
    try git(["init", "-q"], in: root)
    #expect(try comparer.gitLog(root, limit: 10) == [])
    try write("a", to: "sub/a", in: root)
    try git(["add", "."], in: root)
    try git(["commit", "-qm", "first | \"quoted\", ünï; %x00"], in: root)
    try git(["commit", "-qm", "second", "--allow-empty"], in: root)
    let log = try comparer.gitLog(root, limit: 10)
    #expect(log.map(\.subject) == ["second", "first | \"quoted\", ünï; %x00"])
    #expect(log.first?.author == "Zoë")
    #expect(log.first?.hash.count == 40)
    #expect(abs(log[0].date.timeIntervalSinceNow) < 60)
    #expect(try comparer.gitLog(root, limit: 1).count == 1)
    #expect(try comparer.gitLog(root.appendingPathComponent("sub"), limit: 10) == [])
    // An invalid .git must not make git walk up into the parent repo.
    try FileManager.default.createDirectory(at: root.appendingPathComponent("sub/.git"), withIntermediateDirectories: true)
    #expect(throws: (any Error).self) { try comparer.gitLog(root.appendingPathComponent("sub"), limit: 10) }
}

@Test func cloudOnlyFilesAreNeverCalledRemovedOrIdentical() throws {
    func tree(_ paths: [String], cloud: [String] = []) -> FileTree {
        var t = FileTree(entries: paths.map { FileEntry(path: $0, size: 1, modified: .now, hash: "h") }, resolve: { _ in nil })
        t.notDownloaded = cloud
        return t
    }
    let old = tree(["a.txt", "docs/b.txt", "docs2.txt"]), new = tree(["a.txt"], cloud: ["docs"])
    #expect(try Comparer().compare(old, new).map(\.path) == ["docs2.txt"])
    #expect(try !Comparer().areIdentical(tree(["a.txt"]), new))
}

@Test func unchangedIdenticalCopiesAreNotReadAgainButAnyWriteIs() throws {
    let a = try makeTempFolder(), b = try makeTempFolder(), memo = IdenticalMemo(), id = UUID()
    defer { for u in [a, b] { try? FileManager.default.removeItem(at: u) } }
    for u in [a, b] { try write("same", to: "f", in: u); try write("x", to: "sub/g", in: u) }
    func same(readable: Bool = true) throws -> Bool {
        var old = try FileTree.folder(a), new = try FileTree.folder(b)
        if !readable { old.resolve = { _ in nil }; new.resolve = { _ in nil } } // reading any byte now throws
        return try comparer.areIdentical(old, new, memo: memo, id: id)
    }
    #expect(throws: (any Error).self) { try same(readable: false) }
    #expect(try same())
    #expect(try same(readable: false))
    for folder in [a, b] {
        // Overwritten in place with the same size, and the old date put back.
        let file = folder.appendingPathComponent("f"), date = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as! Date
        for (text, expected) in [("eman", false), ("same", true)] {
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: Data(text.utf8)); try handle.close()
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            #expect(try same() == expected)
        }
    }
    #expect(try same(readable: false))
    try write("new", to: "h", in: b)
    #expect(try !same())
}
