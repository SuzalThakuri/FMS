import Foundation
import Testing
@testable import FMSCore

@Suite final class FileActionsTests {
    let root: URL
    let actions: FileActions
    let fm = FileManager.default
    var trashed: [URL] = [] // exactly what these tests put in the Trash

    init() throws {
        root = try makeTempFolder()
        actions = FileActions(archiveRoot: root.appendingPathComponent("Archive"))
        try write("hello", to: "Shop/src/a.txt", in: root)
        try write("other", to: "Other/b.txt", in: root)
    }
    deinit {
        for url in trashed { try? fm.removeItem(at: url) }
        try? fm.removeItem(at: root)
    }

    func at(_ path: String) -> URL { root.appendingPathComponent(path) }
    func text(_ path: String) -> String? { try? String(contentsOf: at(path), encoding: .utf8) }
    func names(_ path: String = "") throws -> [String] { try fm.contentsOfDirectory(atPath: at(path).path).sorted() }
    func link(_ path: String, to target: URL) throws { try fm.createSymbolicLink(at: at(path), withDestinationURL: target) }
    func isLink(_ url: URL) -> Bool { (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil }

    /// Compares messages, since equal file URLs may differ by a trailing slash.
    func refuses(_ expected: FileActionError, at place: SourceLocation = #_sourceLocation, _ body: () throws -> Void) {
        do { try body(); Issue.record("Not refused", sourceLocation: place) } catch {
            #expect(error is FileActionError && error.localizedDescription == expected.localizedDescription, sourceLocation: place)
        }
    }

    @Test func createAndUndo() throws {
        let op = try actions.createFolder(in: root, named: "New")
        #expect(op.kind == .create && op.source == op.destination && fm.fileExists(atPath: at("New").path))
        refuses(.alreadyExists(at("New"))) { _ = try actions.createFolder(in: root, named: "New") }
        let undone = try actions.undo(op); trashed.append(undone.destination)
        #expect(undone.undone && undone.id == op.id && !fm.fileExists(atPath: at("New").path))
        #expect(fm.fileExists(atPath: undone.destination.path))
        refuses(.alreadyUndone) { _ = try actions.undo(undone) }
    }

    @Test(arguments: ["", " ", ".", "..", "a/b", "a/\u{301}b", "a\0b"]) func badNames(_ name: String) throws {
        refuses(.invalidName(name)) { _ = try actions.createFolder(in: root, named: name) }
        refuses(.invalidName(name)) { _ = try actions.rename(at("Shop"), to: name) }
        #expect(try names() == ["Other", "Shop"])
    }

    @Test func renameAndUndo() throws {
        let op = try actions.rename(at("Shop"), to: "Störe 1")
        #expect(op.destination.lastPathComponent == "Störe 1" && text("Störe 1/src/a.txt") == "hello")
        #expect(try actions.undo(op).undone)
        #expect(text("Shop/src/a.txt") == "hello")
    }

    @Test func caseOnlyRenameAndUndo() throws {
        let op = try actions.rename(at("Shop"), to: "SHOP")
        #expect(try names() == ["Other", "SHOP"])
        _ = try actions.undo(op)
        #expect(try names() == ["Other", "Shop"])
    }

    @Test func renameNeverReplaces() throws {
        try fm.createDirectory(at: at("Empty"), withIntermediateDirectories: true)
        for name in ["Other", "other", "Empty", "Shop"] {
            #expect(throws: FileActionError.self) { try self.actions.rename(self.at("Shop"), to: name) }
        }
        #expect(try names() == ["Empty", "Other", "Shop"])
        #expect(text("Shop/src/a.txt") == "hello" && text("Other/b.txt") == "other")
    }

    @Test func moveAndUndo() throws {
        let op = try actions.move(at("Shop"), into: at("Other"))
        #expect(text("Other/Shop/src/a.txt") == "hello" && !fm.fileExists(atPath: at("Shop").path))
        try write("new", to: "Shop/new.txt", in: root)
        #expect(throws: FileActionError.self) { try self.actions.undo(op) }
        #expect(text("Other/Shop/src/a.txt") == "hello" && text("Shop/new.txt") == "new")
        try fm.removeItem(at: at("Shop"))
        _ = try actions.undo(op)
        #expect(text("Shop/src/a.txt") == "hello")
    }

    @Test func moveRefusals() throws {
        try write("keep", to: "Other/Shop/x", in: root)
        try link("alias", to: at("Shop/src"))
        refuses(.alreadyExists(at("Other/Shop"))) { _ = try actions.move(at("Shop"), into: at("Other")) }
        #expect(throws: FileActionError.self) { try self.actions.move(self.at("Shop"), into: self.root) }
        for inside in ["Shop", "Shop/src", "alias", "Shop/../Shop/src", "SHOP/src"] {
            refuses(.intoItself(at("Shop"))) { _ = try actions.move(at("Shop"), into: at(inside)) }
        }
        refuses(.notAFolder(at("Other/b.txt"))) { _ = try actions.move(at("Shop"), into: at("Other/b.txt")) }
        refuses(.notFound(at("gone"))) { _ = try actions.move(at("gone"), into: at("Other")) }
        #expect(text("Shop/src/a.txt") == "hello" && text("Other/Shop/x") == "keep")
    }

    @Test func duplicateNamesAndUndo() throws {
        let first = try actions.duplicate(at("Shop")), second = try actions.duplicate(at("Shop"))
        #expect(first.destination.lastPathComponent == "Shop copy" && second.destination.lastPathComponent == "Shop copy 2")
        #expect(text("Shop copy 2/src/a.txt") == "hello")
        #expect(try actions.duplicate(at("Other/b.txt")).destination.lastPathComponent == "b copy.txt")
        trashed.append(try actions.undo(second).destination)
        #expect(try names() == ["Other", "Shop", "Shop copy"])
    }

    @Test func archiveAvoidsClashesAndUndoes() throws {
        let first = try actions.archive(at("Shop"))
        try write("second", to: "Shop/s.txt", in: root)
        let second = try actions.archive(at("Shop"))
        #expect(try names("Archive") == ["Shop", "Shop copy"])
        #expect(throws: FileActionError.self) { try self.actions.archive(first.destination) }
        #expect(throws: FileActionError.self) { try self.actions.archive(self.at("Archive")) }
        _ = try actions.undo(second)
        #expect(text("Shop/s.txt") == "second" && text("Archive/Shop/src/a.txt") == "hello")
        #expect(throws: FileActionError.self) { try self.actions.undo(first) }
    }

    @Test func trashAndUndo() throws {
        let op = try actions.trash(at("Shop")); trashed.append(op.destination)
        #expect(!fm.fileExists(atPath: at("Shop").path) && fm.fileExists(atPath: op.destination.path))
        _ = try actions.undo(op)
        #expect(text("Shop/src/a.txt") == "hello" && !fm.fileExists(atPath: op.destination.path))
        #expect(throws: FileActionError.self) { try self.actions.undo(op) }
    }

    @Test func symlinkItemsAffectOnlyTheLink() throws {
        try link("ln", to: at("Shop"))
        let slashed = URL(fileURLWithPath: at("ln").path + "/", isDirectory: true)
        #expect(isLink(try actions.duplicate(slashed).destination))
        let renamed = try actions.rename(slashed, to: "ln2")
        #expect(isLink(at("ln2")))
        let moved = try actions.move(renamed.destination, into: at("Other"))
        #expect(isLink(at("Other/ln2")))
        let op = try actions.trash(moved.destination); trashed.append(op.destination)
        #expect(isLink(op.destination) && text("Shop/src/a.txt") == "hello")
    }

    // Only `locate` runs here, which changes nothing, so real system paths are safe to name.
    @Test func realProtectedPaths() throws {
        let home = fm.homeDirectoryForCurrentUser.path
        try link("root", to: URL(fileURLWithPath: "/"))
        try link("users", to: URL(fileURLWithPath: home).deletingLastPathComponent())
        let user = (home as NSString).lastPathComponent
        for path in ["/", "/System", "/system", "/Library", "/Library/Fonts", "/Users", "/dev", "/System/Volumes/Data", home, home + "/",
                     home + "/Library", home + "/Library/Preferences", home + "/Library/..", home + "/Library/../Library",
                     at("root").path + "/Library", at("users").path + "/" + user, at("users").path + "/" + user + "/Library"] {
            #expect(throws: FileActionError.self, "\(path)") { try self.actions.locate(URL(fileURLWithPath: path)) }
        }
        #expect(throws: Never.self) { try self.actions.locate(self.at("root")) } // the link itself is fine
    }

    @Test func protectedFoldersEndToEnd() throws {
        try write("x", to: "me/Library/App/f", in: root)
        try write("x", to: "me/work/f", in: root)
        try link("alias", to: at("me"))
        let library = at("me/Library")
        let guarded = FileActions(archiveRoot: library.appendingPathComponent("FMS"), home: at("me"))
        for path in ["me", "me/Library", "me/Library/App", "alias/Library", "ME/library"] {
            refuses(.protected(at(path))) { _ = try guarded.rename(at(path), to: "z") }
            refuses(.protected(at(path))) { _ = try guarded.move(at(path), into: at("Other")) }
            refuses(.protected(at(path))) { _ = try guarded.archive(at(path)) }
            refuses(.protected(at(path))) { _ = try guarded.duplicate(at(path)) }
        }
        refuses(.protected(library)) { _ = try guarded.createFolder(in: library, named: "z") }
        refuses(.protected(library)) { _ = try guarded.move(at("me/work"), into: library) }
        // The archive itself may live in ~/Library and stays manageable.
        let op = try guarded.archive(at("me/work"))
        let renamed = try guarded.rename(op.destination, to: "work2")
        _ = try guarded.undo(renamed)
        _ = try guarded.undo(op)
        #expect(text("me/work/f") == "x")
    }

    // MARK: Between disks

    func copyMove(_ actions: FileActions, _ names: [String] = ["Shop"]) throws -> URL {
        try actions.moveByCopying(try actions.locate(at("Shop")), into: at("Other"), names: names)
    }

    @Test func copyMoveTrashesSourceAfterPlacing() throws {
        try link("Shop/ln", to: at("Other"))
        try write("j", to: "Shop/node_modules/j.js", in: root)
        nonisolated(unsafe) var trash: URL?
        var spy = actions
        let destination = at("Other/Shop/src/a.txt").path
        spy.trashItem = { url in
            #expect(FileManager.default.fileExists(atPath: destination))
            var result: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &result)
            trash = result as URL?
            return trash
        }
        _ = try copyMove(spy)
        trashed.append(try #require(trash))
        #expect(!fm.fileExists(atPath: at("Shop").path) && isLink(at("Other/Shop/ln")) && text("Other/Shop/node_modules/j.js") == "j")
        #expect(try names("Other") == ["Shop", "b.txt"])
    }

    @Test func copyMoveFailuresLeaveSourceUntouched() throws {
        struct Boom: Error {}
        var untrashable = actions; untrashable.trashItem = { _ in throw Boom() }
        var partial = untrashable; partial.copyItem = { try FileManager.default.copyItem(at: $0, to: $1); throw Boom() }
        var lossy = untrashable; lossy.copyItem = { from, to in
            try FileManager.default.copyItem(at: from, to: to)
            try Data("hellp".utf8).write(to: to.appendingPathComponent("src/a.txt"))
        }
        #expect(throws: Boom.self) { try self.copyMove(partial) }
        refuses(.copyMismatch(at("Shop"))) { _ = try copyMove(lossy) }
        #expect(try names("Other") == ["b.txt"]) // no temporary left

        // Something takes the name while we copy.
        let taken = at("Other/Shop")
        var raced = untrashable; raced.copyItem = { from, to in
            try FileManager.default.copyItem(at: from, to: to)
            try FileManager.default.createDirectory(at: taken, withIntermediateDirectories: true)
        }
        refuses(.alreadyExists(taken)) { _ = try copyMove(raced) }
        #expect(try names("Other") == ["Shop", "b.txt"] && names("Other/Shop") == [])

        #expect(throws: FileActionError.self) { try self.copyMove(untrashable, ["Shop2"]) }
        #expect(text("Shop/src/a.txt") == "hello" && text("Other/Shop2/src/a.txt") == "hello")

        // The original can't be trashed but the copy can: the copy is withdrawn.
        let source = at("Shop").path, bin = at("bin")
        var withdrawn = actions; withdrawn.trashItem = {
            if $0.path == source { throw Boom() }
            try FileManager.default.moveItem(at: $0, to: bin); return bin
        }
        #expect(throws: Boom.self) { try self.copyMove(withdrawn, ["Shop3"]) }
        #expect(try names("Other") == ["Shop", "Shop2", "b.txt"])
        #expect(text("Shop/src/a.txt") == "hello")
    }

    @Test func pipesAndUnreadableFilesAreRefused() throws {
        #expect(mkfifo(at("Shop/pipe").path, 0o644) == 0)
        refuses(.uncopyable(at("Shop/pipe"))) { _ = try actions.duplicate(at("Shop")) }
        refuses(.uncopyable(at("Shop/pipe"))) { _ = try copyMove(actions) }
        unlink(at("Shop/pipe").path)
        chmod(at("Shop/src/a.txt").path, 0)
        #expect(throws: (any Error).self) { try self.copyMove(self.actions) }
        chmod(at("Shop/src/a.txt").path, 0o644)
        #expect(try names("Other") == ["b.txt"] && names() == ["Other", "Shop"])
        #expect(text("Shop/src/a.txt") == "hello")
    }
}
