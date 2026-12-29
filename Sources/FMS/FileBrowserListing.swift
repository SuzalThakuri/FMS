import Foundation

struct FileBrowserItem: Identifiable, Hashable, Sendable {
    /// For a link, the link itself and never its target.
    let url: URL
    // Stored, because working these out for thousands of rows is slow.
    let id: String
    let name: String
    /// A folder that opens in the browser. False for links and for apps and other packages.
    var isFolder = false
    var isLink = false
    var isHidden = false
    var modified: Date?
    /// Files only.
    var size: Int64?
    var kind = ""

    init(url: URL, isFolder: Bool = false, isLink: Bool = false, isHidden: Bool = false, modified: Date? = nil, size: Int64? = nil) {
        self.url = url; id = url.path; name = url.lastPathComponent
        self.isFolder = isFolder; self.isLink = isLink; self.isHidden = isHidden; self.modified = modified; self.size = size
    }
}

/// One table column's order. Folders always come first.
struct FileBrowserSort: SortComparator, Hashable, Sendable {
    enum Column { case name, modified, size, kind }
    var column = Column.name
    var order = SortOrder.forward

    func compare(_ a: FileBrowserItem, _ b: FileBrowserItem) -> ComparisonResult {
        if a.isFolder != b.isFolder { return a.isFolder ? .orderedAscending : .orderedDescending }
        let result: ComparisonResult = switch column {
        case .name: a.name.localizedStandardCompare(b.name)
        case .modified: (a.modified ?? .distantPast).compare(b.modified ?? .distantPast)
        case .size: (a.size ?? -1) < (b.size ?? -1) ? .orderedAscending : a.size == b.size ? .orderedSame : .orderedDescending
        case .kind: a.kind.localizedStandardCompare(b.kind)
        }
        if result == .orderedSame { return column == .name ? .orderedSame : a.name.localizedStandardCompare(b.name) }
        guard order == .reverse else { return result }
        return result == .orderedAscending ? .orderedDescending : .orderedAscending
    }
}

/// What the table shows for one folder.
struct FileBrowserRows: Sendable {
    let id = UUID()
    var folder: String?
    var items: [FileBrowserItem] = []
    var byID: [FileBrowserItem.ID: FileBrowserItem] = [:]
    /// Left out because hidden files are off.
    var hiddenCount = 0
    /// Changes when a long list is sorted or filtered. Building a new table is much faster than reordering thousands of rows.
    var tableID = ""
}

/// Reading and arranging a folder. The async functions run off the main thread.
enum FileBrowserListing {
    struct Place: Hashable, Sendable { var name: String; var symbol: String; var url: URL }

    private static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey, .contentModificationDateKey, .fileSizeKey]

    static func read(_ folder: URL) async throws -> [FileBrowserItem] {
        var kinds: [String: String] = [:]
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)).map { url in
            try Task.checkCancellation()
            // macOS may spell the folder differently ("/private/var"); keep our spelling so project copies are recognised.
            return item(at: url, listedAs: folder.appendingPathComponent(url.lastPathComponent, isDirectory: false), kinds: &kinds)
        }
    }

    /// `kinds` remembers descriptions by file extension, because asking macOS for each file is slow.
    private static func item(at url: URL, listedAs shown: URL, kinds: inout [String: String]) -> FileBrowserItem {
        // An item that vanished or can't be read is still listed by name.
        guard let values = try? url.resourceValues(forKeys: keys) else { return FileBrowserItem(url: shown) }
        let isLink = values.isSymbolicLink == true, isDirectory = values.isDirectory == true && !isLink
        let isFolder = isDirectory && values.isPackage != true
        var item = FileBrowserItem(url: shown, isFolder: isFolder, isLink: isLink, isHidden: values.isHidden == true, modified: values.contentModificationDate)
        if !isDirectory && !isLink { item.size = values.fileSize.map(Int64.init) }
        if isLink { item.kind = "Link" } else if isFolder { item.kind = "Folder" } else {
            let ext = url.pathExtension.lowercased() + (isDirectory ? "/" : "")
            if url.pathExtension.isEmpty || kinds[ext] == nil { kinds[ext] = (try? url.resourceValues(forKeys: [.localizedTypeDescriptionKey]))?.localizedTypeDescription ?? "File" }
            item.kind = kinds[ext] ?? "File"
        }
        return item
    }

    /// What opening `item` should open: itself, or a link's target. Nil if that no longer exists.
    static func target(of item: FileBrowserItem) -> FileBrowserItem? {
        let url = item.isLink ? item.url.resolvingSymlinksInPath() : item.url
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard item.isLink else { return item }
        var kinds: [String: String] = [:]
        return self.item(at: url, listedAs: url, kinds: &kinds)
    }

    static func arrange(_ items: [FileBrowserItem], in folder: String, showHidden: Bool, filter: String, sort: FileBrowserSort) async -> FileBrowserRows {
        let visible = showHidden ? items : items.filter { !$0.isHidden }
        let query = filter.trimmingCharacters(in: .whitespaces)
        let matching = query.isEmpty ? visible : visible.filter { $0.name.localizedStandardContains(query) }
        return FileBrowserRows(folder: folder, items: matching.sorted(using: sort),
                               byID: Dictionary(matching.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }), hiddenCount: items.count - visible.count,
                               tableID: matching.count > 2000 ? "\(sort) \(query)" : "")
    }

    /// The dropped items that should move into `folder`: none if one of them is that folder or contains it,
    /// or isn't a file. Items already there are skipped.
    static func movable(_ urls: [URL], into folder: URL) -> [URL] {
        let files = urls.compactMap { $0.isFileURL ? ($0 as NSURL).filePathURL : nil }
        guard files.count == urls.count, !files.contains(where: { (folder.path + "/").hasPrefix($0.path + "/") }) else { return [] }
        return files.filter { $0.deletingLastPathComponent().path != folder.path }
    }

    /// The path to `folder`, starting from the home folder, its external drive or the Mac's disk.
    static func breadcrumbs(to folder: URL, home: URL) -> [Place] {
        var result: [Place] = [], url = URL(fileURLWithPath: folder.path, isDirectory: true)
        while url.path != "/" {
            if url.path == home.path { return [Place(name: "Home", symbol: "house", url: home)] + result }
            let parent = url.deletingLastPathComponent(), isDrive = parent.path == "/Volumes"
            result.insert(Place(name: url.lastPathComponent, symbol: isDrive ? "externaldrive" : "folder", url: url), at: 0)
            if isDrive { return result }
            url = parent
        }
        return [Place(name: "This Mac", symbol: "internaldrive", url: url)] + result
    }

    static func places(home: URL) async -> [Place] {
        let folders = [("Desktop", "menubar.dock.rectangle"), ("Documents", "doc"), ("Downloads", "arrow.down.circle"), ("Developer", "hammer")]
            .map { Place(name: $0, symbol: $1, url: home.appendingPathComponent($0, isDirectory: true)) }
            .filter { isFolder($0.url) }
        let drives = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? [])
            .filter { $0.path.hasPrefix("/Volumes/") }
            .map { Place(name: $0.lastPathComponent, symbol: "externaldrive", url: $0) }
        return [Place(name: "Home", symbol: "house", url: home)] + folders + drives
    }

    static func isFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

/// Back and forward. Folders that have since gone are skipped.
struct FileBrowserTrail {
    private(set) var current: URL?
    private(set) var back: [URL] = []
    private(set) var forward: [URL] = []

    mutating func visit(_ url: URL) {
        guard url.path != current?.path else { return }
        if let current { back.append(current) }
        current = url
        forward = []
    }

    mutating func goBack() { Self.step(&current, from: &back, to: &forward) }
    mutating func goForward() { Self.step(&current, from: &forward, to: &back) }

    private static func step(_ current: inout URL?, from: inout [URL], to: inout [URL]) {
        while let next = from.popLast() {
            guard FileBrowserListing.isFolder(next), next.path != current?.path else { continue }
            if let current { to.append(current) }
            current = next
            return
        }
    }
}
