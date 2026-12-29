import Foundation

public enum FileActionError: LocalizedError, Equatable {
    case invalidName(String)
    case notFound(URL)
    case notAFolder(URL)
    case alreadyExists(URL)
    case protected(URL)
    case intoItself(URL)
    case alreadyUndone
    case unsupportedDisk(URL)
    case uncopyable(URL)
    case copyMismatch(URL)
    /// The copy is in place but the original couldn't be trashed, and the copy couldn't be withdrawn.
    case originalStillThere(original: URL, copy: URL)
    /// A failed copy left our own temporary folder behind.
    case leftover(URL, reason: String)
    case trashLocationUnknown(URL)
    /// Something else has taken the place where the action left its item.
    case replaced(URL)
    case notEmpty(URL)
    case system(code: Int32, URL)

    public var errorDescription: String? {
        switch self {
        case .invalidName(let name): "\u{201C}\(name)\u{201D} can't be used as a name. Names can't be empty, \u{201C}.\u{201D} or \u{201C}..\u{201D}, or contain a slash."
        case .notFound(let url): "\u{201C}\(url.path)\u{201D} is no longer there. It may have been moved, renamed or deleted."
        case .notAFolder(let url): "\u{201C}\(url.path)\u{201D} is not a folder."
        case .alreadyExists(let url): "There is already an item named \u{201C}\(url.lastPathComponent)\u{201D} in that place. Nothing was changed."
        case .protected(let url): "\u{201C}\(url.path)\u{201D} is protected because macOS or your account depends on it. Nothing was changed."
        case .intoItself(let url): "\u{201C}\(url.lastPathComponent)\u{201D} can't be moved into itself."
        case .replaced(let url): "\u{201C}\(url.path)\u{201D} is now a different item from the one this action left there. Nothing was changed."
        case .notEmpty(let url): "\u{201C}\(url.lastPathComponent)\u{201D} has had items added since it was created, so it wasn't removed."
        case .alreadyUndone: "This action has already been undone."
        case .unsupportedDisk(let url): "The disk holding \u{201C}\(url.path)\u{201D} can't guarantee that existing items won't be replaced, so nothing was changed."
        case .uncopyable(let url): "\u{201C}\(url.path)\u{201D} is a special system file that can't be copied. Nothing was changed."
        case .copyMismatch(let url): "The copy of \u{201C}\(url.lastPathComponent)\u{201D} didn't match the original, so it was discarded. The original is untouched."
        case .originalStillThere(let original, let copy): "The original couldn't be moved to the Trash, so there are now two copies: \u{201C}\(original.path)\u{201D} and \u{201C}\(copy.path)\u{201D}."
        case .leftover(let url, let reason): "\(reason) The original is untouched, but an unfinished copy was left at \u{201C}\(url.path)\u{201D}."
        case .trashLocationUnknown(let url): "\u{201C}\(url.lastPathComponent)\u{201D} was moved to the Trash, but macOS didn't say where, so it can't be undone here. Use Put Back in the Trash."
        case .system(let code, let url):
            switch code {
            case EACCES, EPERM: "You don't have permission to change \u{201C}\(url.path)\u{201D}."
            case ENOSPC, EDQUOT: "There isn't enough space on the disk."
            case EROFS: "The disk holding \u{201C}\(url.path)\u{201D} is read-only."
            case ENAMETOOLONG: "The name \u{201C}\(url.lastPathComponent)\u{201D} is too long."
            default: "\u{201C}\(url.path)\u{201D} couldn't be changed: \(String(cString: strerror(code)))."
            }
        }
    }
}

/// Changes to the user's real folders. Existing items are never replaced: every item reaches its final
/// name through `mkdir` or an exclusive rename, both of which fail if the name is taken.
public struct FileActions: Sendable {
    let archiveRoot: URL
    let home: URL
    // Replaced only by tests, to simulate failures.
    var copyItem: @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }
    var trashItem: @Sendable (URL) throws -> URL? = {
        var result: NSURL?
        try FileManager.default.trashItem(at: $0, resultingItemURL: &result)
        return result as URL?
    }

    public init(archiveRoot: URL) { self.init(archiveRoot: archiveRoot, home: FileManager.default.homeDirectoryForCurrentUser) }
    init(archiveRoot: URL, home: URL) { self.archiveRoot = archiveRoot; self.home = home }

    // MARK: Actions

    public func createFolder(in parent: URL, named name: String) throws -> FileOperation {
        try validate(name)
        try folderChain(parent)
        let url = parent.appendingPathComponent(name, isDirectory: true)
        guard mkdir(url.path, 0o777) == 0 else { throw failure(errno, url) }
        return operation(.create, url, url)
    }

    public func rename(_ url: URL, to name: String) throws -> FileOperation {
        try validate(name)
        let item = try locate(url)
        let target = item.sibling(name)
        // Renaming to the same name "succeeds" in the kernel; a case-only change is a real rename.
        guard !name.utf8.elementsEqual(item.name.utf8) else { throw FileActionError.alreadyExists(target) }
        try renameExclusively(item.url, target)
        return operation(.rename, url, target)
    }

    public func move(_ url: URL, into parent: URL) throws -> FileOperation {
        let item = try locate(url)
        return operation(.move, url, try relocate(item, into: parent, names: [item.name]))
    }

    public func duplicate(_ url: URL) throws -> FileOperation {
        let item = try locate(url)
        let temporary = try copyToTemporary(item, in: item.parent)
        let target = try discardingOnFailure(temporary) { try place(temporary, in: item.parent, names: copyNames(item), isDirectory: item.isDirectory) }
        return operation(.duplicate, url, target)
    }

    public func archive(_ url: URL) throws -> FileOperation {
        let item = try locate(url)
        try FileManager.default.createDirectory(at: archiveRoot, withIntermediateDirectories: true)
        return operation(.archive, url, try relocate(item, into: archiveRoot, names: copyNames(item, from: 0)))
    }

    public func trash(_ url: URL) throws -> FileOperation {
        operation(.trash, url, try moveToTrash(try locate(url)))
    }

    /// Reverses `op`. For create and duplicate, the returned `destination` is the item's place in the Trash.
    public func undo(_ op: FileOperation) throws -> FileOperation {
        guard !op.undone else { throw FileActionError.alreadyUndone }
        let item = try locate(op.destination, undoing: true)
        if let left = op.item, let now = ItemIdentity(item.url), !left.matches(now) { throw FileActionError.replaced(op.destination) }
        if op.kind == .create, try FileManager.default.contentsOfDirectory(atPath: item.url.path).contains(where: { !JunkRules.files.contains($0) }) {
            throw FileActionError.notEmpty(op.destination)
        }
        var result = op
        switch op.kind {
        case .create, .duplicate:
            result.destination = try moveToTrash(item)
        case .rename, .move, .archive, .trash:
            let original = op.source.path as NSString
            try validate(original.lastPathComponent)
            let parent = URL(fileURLWithPath: original.deletingLastPathComponent, isDirectory: true)
            if op.kind == .rename {
                try renameExclusively(item.url, parent.appendingPathComponent(original.lastPathComponent, isDirectory: item.isDirectory))
            } else {
                _ = try relocate(item, into: parent, names: [original.lastPathComponent], undoing: true)
            }
        }
        result.undone = true
        result.item = ItemIdentity([.create, .duplicate].contains(op.kind) ? result.destination : op.source)
        return result
    }

    private func operation(_ kind: FileOperation.Kind, _ source: URL, _ destination: URL) -> FileOperation {
        FileOperation(kind: kind, source: source, destination: destination, item: ItemIdentity(destination))
    }

    // MARK: Checks

    /// Device and inode: the same for every spelling of a path (symlinked, "..", different case).
    struct Identity: Hashable { var device: dev_t; var inode: ino_t }

    struct Item {
        var url: URL // no trailing slash, so a symlink is never followed
        var parent: URL
        var id: Identity
        var isDirectory: Bool
        var name: String { url.lastPathComponent }
        func sibling(_ name: String) -> URL { parent.appendingPathComponent(name, isDirectory: isDirectory) }
    }

    /// Finds the item itself (a symlink, not its target) and refuses protected ones.
    func locate(_ url: URL, undoing: Bool = false) throws -> Item {
        let path = url.path as NSString, name = path.lastPathComponent
        guard url.isFileURL, path.isAbsolutePath, !["/", ".", ".."].contains(name) else { throw FileActionError.protected(url) }
        var st = stat()
        guard lstat(url.path, &st) == 0 else { throw failure(errno, url) }
        let parent = URL(fileURLWithPath: path.deletingLastPathComponent, isDirectory: true)
        let id = Identity(device: st.st_dev, inode: st.st_ino)
        let above = try chain(parent)
        let isVolumeRoot = above.first?.device != id.device
        // The home folder's ancestors count too: moving /Users would move home.
        let isProtected = try isVolumeRoot || chain(home).contains(id) || systemFolders().contains(id)
            // Undo may need to reach into system folders: the iCloud Trash is inside ~/Library.
            || (!undoing && isInsideSystemFolder(above))
        guard !isProtected else { throw FileActionError.protected(url) }
        return Item(url: URL(fileURLWithPath: url.path, isDirectory: false), parent: parent, id: id, isDirectory: st.st_mode & S_IFMT == S_IFDIR)
    }

    /// Identities of a destination folder and everything above it, refusing system folders.
    @discardableResult
    private func folderChain(_ folder: URL, undoing: Bool = false) throws -> [Identity] {
        var st = stat()
        guard stat(folder.path, &st) == 0 else { throw failure(errno, folder) }
        guard folder.isFileURL, st.st_mode & S_IFMT == S_IFDIR else { throw FileActionError.notAFolder(folder) }
        let result = try chain(folder)
        guard undoing || !isInsideSystemFolder(result) else { throw FileActionError.protected(folder) }
        return result
    }

    private func systemFolders() -> [Identity] {
        [URL(fileURLWithPath: "/System"), URL(fileURLWithPath: "/Library"), home.appendingPathComponent("Library")].compactMap { identity($0.path) }
    }

    /// The archive may live in ~/Library/Application Support, so its contents stay manageable.
    private func isInsideSystemFolder(_ chain: [Identity]) -> Bool {
        guard systemFolders().contains(where: chain.contains) else { return false }
        return identity(archiveRoot.path).map { !chain.contains($0) } ?? true
    }

    private func identity(_ path: String) -> Identity? {
        var st = stat()
        return stat(path, &st) == 0 ? Identity(device: st.st_dev, inode: st.st_ino) : nil
    }

    /// The real folder behind `folder`, then each folder above it up to "/".
    private func chain(_ folder: URL) throws -> [Identity] {
        guard let real = realpath(folder.path, nil) else { throw failure(errno, folder) }
        defer { free(real) }
        var path = String(cString: real), result: [Identity] = []
        while true {
            guard let id = identity(path) else { throw failure(errno, folder) }
            result.append(id)
            if path == "/" { return result }
            path = (path as NSString).deletingLastPathComponent
        }
    }

    private func validate(_ name: String) throws {
        // Compare bytes: a combining mark after "/" hides it from Character comparison.
        let blank = name.allSatisfy(\.isWhitespace)
        guard !blank, name != ".", name != "..", !name.utf8.contains(0x2F), !name.utf8.contains(0) else { throw FileActionError.invalidName(name) }
    }

    private func failure(_ code: Int32, _ url: URL) -> FileActionError {
        switch code {
        case ENOENT: .notFound(url)
        case ENOTDIR: .notAFolder(url)
        case EEXIST, ENOTEMPTY: .alreadyExists(url)
        case ENOTSUP: .unsupportedDisk(url)
        default: .system(code: code, url)
        }
    }

    // MARK: Moving

    private func renameExclusively(_ from: URL, _ to: URL) throws {
        guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else { throw failure(errno, to) }
    }

    /// Gives `url` the first free name in `parent`.
    private func place(_ url: URL, in parent: URL, names: some Sequence<String>, isDirectory: Bool) throws -> URL {
        var taken = parent
        for name in names {
            let target = parent.appendingPathComponent(name, isDirectory: isDirectory)
            do { try renameExclusively(url, target); return target } catch FileActionError.alreadyExists { taken = target }
        }
        throw FileActionError.alreadyExists(taken)
    }

    /// "Name copy", "Name copy 2", ... keeping a file's extension. From 0, the plain name comes first.
    private func copyNames(_ item: Item, from first: Int = 1) -> some Sequence<String> {
        let ext = item.isDirectory ? "" : (item.name as NSString).pathExtension
        let base = ext.isEmpty ? item.name : (item.name as NSString).deletingPathExtension
        return (first...).lazy.map { base + ($0 == 0 ? "" : $0 == 1 ? " copy" : " copy \($0)") + (ext.isEmpty ? "" : "." + ext) }
    }

    private func relocate(_ item: Item, into parent: URL, names: some Sequence<String>, undoing: Bool = false) throws -> URL {
        let destination = try folderChain(parent, undoing: undoing)
        guard !destination.contains(item.id) else { throw FileActionError.intoItself(item.url) }
        // Already there: the kernel would report success without doing anything.
        guard identity(item.parent.path) != destination.first else { throw FileActionError.alreadyExists(item.url) }
        do {
            return try place(item.url, in: parent, names: names, isDirectory: item.isDirectory)
        } catch FileActionError.system(code: EXDEV, _) {
            return try moveByCopying(item, into: parent, names: names)
        }
    }

    /// Move between disks: copy, verify, place exclusively, and only then trash the original.
    func moveByCopying(_ item: Item, into parent: URL, names: some Sequence<String>) throws -> URL {
        // Avoid a long copy that is bound to fail; `place` below is what guarantees it.
        guard names.contains(where: { !exists(parent.appendingPathComponent($0)) }) else { throw FileActionError.alreadyExists(item.url) }
        let temporary = try copyToTemporary(item, in: parent)
        let target = try discardingOnFailure(temporary) {
            guard FileManager.default.contentsEqual(atPath: item.url.path, andPath: temporary.path) else { throw FileActionError.copyMismatch(item.url) }
            return try place(temporary, in: parent, names: names, isDirectory: item.isDirectory)
        }
        do { _ = try trashItem(item.url) } catch {
            // Withdraw the copy, unless the original is somehow gone and the copy is all that's left.
            guard exists(item.url), (try? trashItem(target)) != nil else { throw FileActionError.originalStillThere(original: item.url, copy: target) }
            throw error
        }
        return target
    }

    private func exists(_ url: URL) -> Bool { var st = stat(); return lstat(url.path, &st) == 0 }

    private func moveToTrash(_ item: Item) throws -> URL {
        guard let place = try trashItem(item.url) else { throw FileActionError.trashLocationUnknown(item.url) }
        return place
    }

    /// Copies under a hidden unique name, so a partial copy never looks like a finished one.
    private func copyToTemporary(_ item: Item, in parent: URL) throws -> URL {
        guard try parent.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey]).volumeSupportsExclusiveRenaming == true else {
            throw FileActionError.unsupportedDisk(parent)
        }
        // Copying a pipe would hang and a socket can't be copied: refuse up front.
        try refuseSpecialFile(item.url)
        if item.isDirectory, let paths = FileManager.default.enumerator(atPath: item.url.path) {
            for case let path as String in paths { try refuseSpecialFile(item.url.appendingPathComponent(path)) }
        }
        let temporary = URL(fileURLWithPath: parent.path + "/.fms-\(UUID().uuidString)", isDirectory: false)
        try discardingOnFailure(temporary) { try copyItem(item.url, temporary) }
        return temporary
    }

    private func refuseSpecialFile(_ url: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { throw failure(errno, url) }
        guard [S_IFREG, S_IFDIR, S_IFLNK].contains(st.st_mode & S_IFMT) else { throw FileActionError.uncopyable(url) }
    }

    /// Runs `body`; if it fails, deletes `temporary`, which is always our own unfinished copy.
    private func discardingOnFailure<T>(_ temporary: URL, _ body: () throws -> T) throws -> T {
        do { return try body() } catch {
            if exists(temporary) {
                do { try FileManager.default.removeItem(at: temporary) } catch let cleanup {
                    throw FileActionError.leftover(temporary, reason: "\(error.localizedDescription) \(cleanup.localizedDescription)")
                }
            }
            throw error
        }
    }
}
