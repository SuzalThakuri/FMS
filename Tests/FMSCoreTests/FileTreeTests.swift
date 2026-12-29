import Foundation
import Testing
@testable import FMSCore

/// Fresh throwaway folder; tests must never touch real user folders.
func makeTempFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("fms-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func write(_ text: String, to path: String, in root: URL) throws {
    let url = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

@Test func walkSkipsJunkAndSymlinks() throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    try write("a", to: "src/a.txt", in: root)
    try write("b", to: "ünï 1.txt", in: root)
    try write("x", to: "node_modules/x.js", in: root)
    try write("x", to: ".DS_Store", in: root)
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("loop"), withDestinationURL: root)
    #expect(try FileTree.walk(root).map(\.path) == ["src/a.txt", "ünï 1.txt"])
}

@Test func walkThrowsForMissingRoot() {
    #expect(throws: (any Error).self) { try FileTree.walk(URL(fileURLWithPath: "/nonexistent-fms")) }
}

@Test func lockedFoldersAreReportedNotSkipped() throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    try write("a", to: "locked/a.txt", in: root)
    let locked = root.appendingPathComponent("locked").path
    defer { chmod(locked, 0o755) }
    for mode: mode_t in [0o000, 0o600] { // unlistable; listable but not enterable
        chmod(locked, mode)
        var reported: [String] = []
        #expect(try FileTree.walk(root) { reported.append($0) }.isEmpty)
        #expect(reported.count == 1 && reported[0].hasPrefix("locked")) // the folder or the file in it
        #expect(throws: CocoaError.self) { try FileTree.folder(root) }
    }
}
