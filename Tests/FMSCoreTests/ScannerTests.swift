import Foundation
import Testing
@testable import FMSCore

private func git(_ args: [String], in folder: URL) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = ["-C", folder.path, "-c", "user.name=t", "-c", "user.email=t@example.com",
                   "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + args
    p.standardOutput = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    #expect(p.terminationStatus == 0)
}

@Test func discoverFindsProjectsAndSkipsTheRest() async throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    try write("{}", to: "work/My Shöp/package.json", in: root)
    try write("{}", to: "work/My Shöp/sub/package.json", in: root) // inside a project
    try write("a", to: "work/My Shöp copy/a.txt", in: root) // sibling match, no marker
    try write("x", to: "work/App/App.xcodeproj/project.pbxproj", in: root)
    try write("x", to: "Documents/index.html", in: root) // container, never a project
    try write("x", to: "Documents/site/index.html", in: root)
    for skipped in ["Library/a", "Applications/b", ".hidden/c", "node_modules/d", "Tool.app/e"] {
        try write("{}", to: skipped + "/package.json", in: root)
    }
    try write("x", to: "package.json", in: root) // marker on the scan root is ignored
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"),
                                               withDestinationURL: root.appendingPathComponent("work"))

    let found = try await ProjectScanner().discover(in: root, progress: nil)
    let paths = found.map { String($0.url.path.dropFirst(root.path.count + 1)) }.sorted()
    #expect(paths == ["Documents/site", "work/App", "work/My Shöp", "work/My Shöp copy"])
}

@Test func discoverHonoursCancellationAndMissingRoot() async throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    try write("{}", to: "a/package.json", in: root)
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await ProjectScanner().discover(in: root, progress: nil)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    await #expect(throws: (any Error).self) {
        try await ProjectScanner().discover(in: root.appendingPathComponent("nope"), progress: nil)
    }
}

@Test func inspectIgnoresJunkForDates() throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    try write("abc", to: "src/a.txt", in: root)
    let old = Date(timeIntervalSince1970: 1_000_000)
    try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent("src/a.txt").path)
    try write("newer", to: "node_modules/x.js", in: root)

    let folder = try ProjectScanner().inspect(root)
    #expect(folder.lastEdit == old)
    #expect(folder.fileCount == 1 && folder.byteSize == 3)
    #expect(folder.fingerprint == ["src/a.txt|3"])
    #expect(folder.gitRootCommit == nil)
}

@Test func inspectReadsGitRootCommit() throws {
    let base = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: base) }
    let repo = base.appendingPathComponent("repo ü")
    try write("a", to: "a.txt", in: repo)
    try git(["init", "-q"], in: repo)
    #expect(try ProjectScanner().inspect(repo).gitRootCommit == nil) // no commits yet

    try git(["add", "."], in: repo)
    try git(["commit", "-qm", "one"], in: repo)
    let first = try ProjectScanner().inspect(repo).gitRootCommit
    #expect(first?.count == 40)

    let copy = base.appendingPathComponent("repo ü copy")
    try FileManager.default.copyItem(at: repo, to: copy)
    try write("b", to: "b.txt", in: copy)
    try git(["add", "."], in: copy)
    try git(["commit", "-qm", "two"], in: copy)
    #expect(try ProjectScanner().inspect(copy).gitRootCommit == first)
}

@Test func newerNodeModulesDoesNotMakeACopyCurrent() async throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    for (name, time) in [("shop", 2_000_000.0), ("shop copy", 1_000_000)] {
        try write("{}", to: name + "/package.json", in: root)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)],
                                              ofItemAtPath: root.appendingPathComponent(name + "/package.json").path)
    }
    try write("installed just now", to: "shop copy/node_modules/x.js", in: root)
    let projects = CopyGrouper.group(try await ProjectScanner().discover(in: root, progress: nil), existing: [])
    #expect(projects.count == 1)
    #expect(projects[0].copies.first { $0.status == .current }?.name == "shop")
}

@Test func siblingNamedContainersListInnerProjects() async throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    try write("{}", to: "Projects/shop/package.json", in: root)
    try write("{}", to: "Projects-old/clients/deep/blog/package.json", in: root)
    try write("n", to: "Projects/notes/n.txt", in: root)
    try write("a", to: "Art/a.txt", in: root) // no marked projects below: the folders are the projects
    try write("x", to: "Art copy/node_modules/dep/package.json", in: root)

    let found = try await ProjectScanner().discover(in: root, progress: nil)
    let paths = found.map { String($0.url.path.dropFirst(root.path.count + 1)) }.sorted()
    #expect(paths == ["Art", "Art copy", "Projects-old/clients/deep/blog", "Projects/shop"])
}
