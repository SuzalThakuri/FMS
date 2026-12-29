import Foundation

public enum CopyStatus: String, Codable, Sendable { case current, older, identical, archived }

/// A project folder found on disk, before it is grouped with its siblings.
public struct DiscoveredFolder: Hashable, Sendable {
    public var url: URL
    /// Newest modification date among the user's own files (junk ignored).
    public var lastEdit: Date?
    public var fileCount: Int
    public var byteSize: Int64
    /// Oldest root commit; copies of one repo share it.
    public var gitRootCommit: String?
    /// "relative/path|size" of own files: cheap similarity signal.
    public var fingerprint: Set<String>
    public var name: String { url.lastPathComponent }

    public init(url: URL, lastEdit: Date?, fileCount: Int, byteSize: Int64, gitRootCommit: String?, fingerprint: Set<String>) {
        self.url = url; self.lastEdit = lastEdit; self.fileCount = fileCount
        self.byteSize = byteSize; self.gitRootCommit = gitRootCommit; self.fingerprint = fingerprint
    }
}

public struct ProjectCopy: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var url: URL
    public var lastEdit: Date?
    public var fileCount: Int
    public var byteSize: Int64
    public var status: CopyStatus
    /// True once the user merged/split this copy by hand; automatic grouping must not move it.
    public var assignedByUser: Bool
    public var name: String { url.lastPathComponent }

    public init(id: UUID = UUID(), url: URL, lastEdit: Date? = nil, fileCount: Int = 0, byteSize: Int64 = 0, status: CopyStatus = .older, assignedByUser: Bool = false) {
        self.id = id; self.url = url; self.lastEdit = lastEdit; self.fileCount = fileCount
        self.byteSize = byteSize; self.status = status; self.assignedByUser = assignedByUser
    }
}

public struct Project: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var copies: [ProjectCopy]
    /// Copy the user pinned as Current; overrides the newest-edit rule.
    public var pinnedCopyID: UUID?

    public init(id: UUID = UUID(), name: String, copies: [ProjectCopy], pinnedCopyID: UUID? = nil) {
        self.id = id; self.name = name; self.copies = copies; self.pinnedCopyID = pinnedCopyID
    }
}

public struct Snapshot: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var copyID: UUID
    public var date: Date
    public var note: String?
    public var fileCount: Int
    /// Counts relative to the previous snapshot of the same copy.
    public var added: Int
    public var modified: Int
    public var removed: Int

    public init(id: UUID = UUID(), copyID: UUID, date: Date, note: String? = nil, fileCount: Int, added: Int, modified: Int, removed: Int) {
        self.id = id; self.copyID = copyID; self.date = date; self.note = note
        self.fileCount = fileCount; self.added = added; self.modified = modified; self.removed = removed
    }
}

public struct FileChange: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable { case added, removed, modified }
    public var path: String
    public var kind: Kind
    public var oldSize: Int64?
    public var newSize: Int64?
    public var oldModified: Date?
    public var newModified: Date?
    public var id: String { path }

    public init(path: String, kind: Kind, oldSize: Int64? = nil, newSize: Int64? = nil, oldModified: Date? = nil, newModified: Date? = nil) {
        self.path = path; self.kind = kind; self.oldSize = oldSize; self.newSize = newSize
        self.oldModified = oldModified; self.newModified = newModified
    }
}

public struct DiffLine: Hashable, Sendable {
    public enum Kind: Sendable { case context, added, removed, hunk }
    public var kind: Kind
    public var oldNumber: Int?
    public var newNumber: Int?
    public var text: String
    public init(kind: Kind, oldNumber: Int?, newNumber: Int?, text: String) {
        self.kind = kind; self.oldNumber = oldNumber; self.newNumber = newNumber; self.text = text
    }
}

/// Tells an item apart from another one that took its path, or that has the same inode number
/// because it is on another disk or the number was reused.
public struct ItemIdentity: Codable, Hashable, Sendable {
    public var inode: UInt64
    /// Creation time in nanoseconds since 1970; survives renames and moves within a disk.
    public var born: Int64?

    init(inode: UInt64, born: Int64?) { self.inode = inode; self.born = born }

    /// Nil if there is nothing at `url` or it can't be examined.
    public init?(_ url: URL) {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        self.init(inode: st.st_ino, born: Int64(st.st_birthtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_birthtimespec.tv_nsec))
    }

    public func matches(_ other: ItemIdentity) -> Bool { inode == other.inode && (born == nil || other.born == nil || born == other.born) }
}

public struct FileOperation: Identifiable, Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case create, rename, move, duplicate, archive, trash }
    public var id: UUID
    public var kind: Kind
    /// Original location. For `create`, equal to `destination`.
    public var source: URL
    /// Where the item is now (its place in the Trash, for `trash`).
    public var destination: URL
    public var date: Date
    public var undone: Bool
    /// The item where the action, or its undo, left it.
    public var item: ItemIdentity?
    public init(id: UUID = UUID(), kind: Kind, source: URL, destination: URL, date: Date = Date(), undone: Bool = false, item: ItemIdentity? = nil) {
        self.id = id; self.kind = kind; self.source = source; self.destination = destination
        self.date = date; self.undone = undone; self.item = item
    }
}

public struct StorageLimits: Codable, Hashable, Sendable {
    public var maxBytes: Int64 = 1_000_000_000
    public var minimumFreeBytes: Int64 = 3_000_000_000
    public var maxAgeDays: Int = 90
    public init() {}
}
