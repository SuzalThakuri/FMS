import Foundation
import Testing
@testable import FMS
@testable import FMSCore

private func item(_ name: String, folder: Bool = false, size: Int64? = nil, date: Double? = nil, hidden: Bool = false) -> FileBrowserItem {
    FileBrowserItem(url: URL(fileURLWithPath: "/x/\(name)"), isFolder: folder, isHidden: hidden, modified: date.map(Date.init(timeIntervalSince1970:)), size: size)
}

@Test func browserSortsFoldersFirstThenFilters() async {
    let items = [item("b10.txt", size: 5, date: 3), item("Zed", folder: true, date: 1), item("b2.txt", size: 5, date: 9), item(".env", hidden: true), item("alpha", folder: true, date: 2), item("c.txt", size: 90)]
    func names(_ column: FileBrowserSort.Column, _ order: SortOrder = .forward, hidden: Bool = false, filter: String = "") async -> [String] {
        await FileBrowserListing.arrange(items, in: "/x", showHidden: hidden, filter: filter, sort: .init(column: column, order: order)).items.map(\.name)
    }
    #expect(await names(.name) == ["alpha", "Zed", "b2.txt", "b10.txt", "c.txt"])
    #expect(await names(.name, .reverse) == ["Zed", "alpha", "c.txt", "b10.txt", "b2.txt"])
    #expect(await names(.modified, .reverse) == ["alpha", "Zed", "b2.txt", "b10.txt", "c.txt"])
    #expect(await names(.size, .reverse) == ["alpha", "Zed", "c.txt", "b2.txt", "b10.txt"])
    #expect(await names(.name, hidden: true, filter: "E") == ["Zed", ".env"])
    #expect(await FileBrowserListing.arrange(items, in: "/x", showHidden: false, filter: "", sort: .init()).hiddenCount == 1)
}

@Test func browserReadsLinksAsLinks() async throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    try write("hello", to: "Real/a.txt", in: root)
    try write("x", to: "Tool.app/Contents/Info.plist", in: root)
    try write("", to: ".secret", in: root)
    for (name, target) in [("link", "Real"), ("broken", "Nowhere")] {
        try FileManager.default.createSymbolicLink(atPath: root.path + "/" + name, withDestinationPath: root.path + "/" + target)
    }
    let items = Dictionary(uniqueKeysWithValues: try await FileBrowserListing.read(root).map { ($0.name, $0) })
    #expect(items.count == 5)
    let link = try #require(items["link"])
    #expect(link.isLink && !link.isFolder && link.size == nil && link.kind == "Link" && link.id.hasSuffix("/link"))
    #expect(FileBrowserListing.target(of: link)?.isFolder == true && FileBrowserListing.target(of: link)?.name == "Real")
    #expect(FileBrowserListing.target(of: try #require(items["broken"])) == nil)
    #expect(items["Real"]?.isFolder == true && items["Real"]?.size == nil)
    #expect(items["Tool.app"]?.isFolder == false && items[".secret"]?.isHidden == true)
    #expect(try await FileBrowserListing.read(root.appendingPathComponent("Real")).first?.size == 5)
    await #expect(throws: (any Error).self) { try await FileBrowserListing.read(root.appendingPathComponent("Nowhere")) }
}

@Test func browserRefusesDropsThatMakeNoSense() {
    func url(_ path: String) -> URL { URL(fileURLWithPath: path) }
    func moved(_ paths: [String], into folder: String) -> [String] { FileBrowserListing.movable(paths.map(url), into: url(folder)).map(\.path) }
    #expect(moved(["/a/b"], into: "/a/b").isEmpty)
    #expect(moved(["/a"], into: "/a/b").isEmpty)
    #expect(moved(["/c/d", "/a/b"], into: "/a/b").isEmpty)
    #expect(moved(["/a/b"], into: "/a").isEmpty)
    #expect(moved(["/a/b", "/c/d"], into: "/a") == ["/c/d"])
    #expect(moved(["/a/b"], into: "/a/bc") == ["/a/b"])
    #expect(FileBrowserListing.movable([URL(string: "https://example.com/a")!], into: url("/a")).isEmpty)
}

@Test func browserPathsAndTrail() throws {
    let home = URL(fileURLWithPath: "/Users/me")
    func crumbs(_ path: String) -> [String] { FileBrowserListing.breadcrumbs(to: URL(fileURLWithPath: path), home: home).map(\.name) }
    #expect(crumbs("/Users/me/Code/Shop") == ["Home", "Code", "Shop"])
    #expect(crumbs("/Users/me") == ["Home"])
    #expect(crumbs("/Users/meg") == ["This Mac", "Users", "meg"])
    #expect(crumbs("/Volumes/Disk/x") == ["Disk", "x"])
    #expect(crumbs("/") == ["This Mac"])

    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    let folders = try ["a", "b", "c"].map { name in
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    var trail = FileBrowserTrail()
    for url in folders { trail.visit(url) }
    trail.visit(folders[2])
    try FileManager.default.removeItem(at: folders[1])
    trail.goBack()
    #expect(trail.current?.path == folders[0].path && trail.back.isEmpty)
    trail.visit(folders[0]) // the view reports every change, including our own
    trail.goForward()
    #expect(trail.current?.path == folders[2].path && trail.forward.isEmpty)
}

@Test func browserHandlesTenThousandItems() async throws {
    let root = try makeTempFolder(); defer { try? FileManager.default.removeItem(at: root) }
    for i in 0..<10_000 { #expect(FileManager.default.createFile(atPath: root.path + "/file \(i).txt", contents: nil)) }
    let items = try await FileBrowserListing.read(root)
    let rows = await FileBrowserListing.arrange(items, in: root.path, showHidden: false, filter: "", sort: .init())
    #expect(rows.items.count == 10_000 && rows.items[10].name == "file 10.txt")
}

@Test func sidebarSearchCoversCopiesAndPaths() {
    let project = Project(name: "Shop", copies: [ProjectCopy(url: URL(fileURLWithPath: "/Users/me/Work/Store old"))])
    func matches(_ text: String) -> Bool { project.matches(text, home: URL(fileURLWithPath: "/Users/me")) }
    #expect(matches("") && matches("shop") && matches("store") && matches("work/"))
    #expect(!matches("Users") && !matches("blog"))
}
