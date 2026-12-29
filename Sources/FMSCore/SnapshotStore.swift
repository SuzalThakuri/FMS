import CryptoKit
import Foundation

public enum SnapshotError: LocalizedError, Equatable, Sendable {
    case lowDiskSpace(free: Int64, needed: Int64)
    case notAFolder(String)
    case overlapsStore(String)
    case unreadable(String)
    case notDownloaded(String)
    case folderChanged(String)
    case notFound
    case damaged(String)
    case invalidName(String)
    case destinationExists(String)
    case system(action: String, path: String, code: Int32)

    public var errorDescription: String? {
        switch self {
        case .lowDiskSpace(let free, let needed):
            "Your Mac is low on space (\(free.formatted(.byteCount(style: .file))) free, \(needed.formatted(.byteCount(style: .file))) needed), so nothing was saved."
        case .notAFolder(let p): "“\(p)” isn't a folder, or is a link to one."
        case .overlapsStore(let p): "“\(p)” overlaps the place where FMS keeps its history, so it can't be used here."
        case .unreadable(let p): "FMS isn't allowed to read “\(p)”, so no snapshot was saved."
        case .notDownloaded(let p): "“\(p)” changed in iCloud and isn't downloaded, so no snapshot was saved."
        case .folderChanged(let p): "“\(p)” was moved or disconnected while it was being saved. No snapshot was saved."
        case .notFound: "That snapshot no longer exists."
        case .damaged(let what): "Part of the saved history is damaged (\(what))."
        case .invalidName(let n): "“\(n)” can't be used as a folder name."
        case .destinationExists(let p): "“\(p)” already exists. Choose another name."
        case .system(let action, let path, let code): "Couldn't \(action) “\(path)”: \(String(cString: strerror(code)))."
        }
    }
}

public struct PruneResult: Hashable, Sendable {
    public var removedSnapshots = 0
    public var freedBytes: Int64 = 0
    /// History is still over the limit, and only protected snapshots are left.
    public var needsAttention = false
    /// What the history takes up afterwards; see `SnapshotStore.usage`.
    public var usedBytes: Int64 = 0
    public init() {}
}

/// Content-addressed history: `blobs/<sha256>` plus one manifest per snapshot in `snapshots/<copyID>/<id>.json`.
/// Blobs are written first and the manifest last, so an interrupted run leaves only unreferenced data.
// ponytail: assumes one SnapshotStore per root; a second live one could prune blobs the first is saving. Add flock if that's ever needed.
// ponytail: saves regular files only, not empty folders, symlinks or folder dates; add entry kinds to Manifest if restores need them.
public actor SnapshotStore {
    private struct File: Codable {
        var path: String
        var size: Int64
        var modified: Int64 // nanoseconds since 1970
        var mode: UInt16
        var hash: String
    }
    private struct Manifest: Codable {
        var snapshot: Snapshot
        var files: [File]
    }

    private let root: URL
    private var limits: StorageLimits
    private let freeBytes: @Sendable (URL) -> Int64
    private var prepared = false
    /// Newest first, per copy. Avoids re-decoding whole manifests for every listing.
    private var index: [UUID: [Snapshot]] = [:]
    /// How many of the `manifests` use each blob, so `prune` only reads manifests that are new.
    private var counted = (manifests: Set<String>(), references: [String: Int]())

    private var blobs: URL { root.appendingPathComponent("blobs") }
    private var manifests: URL { root.appendingPathComponent("snapshots") }
    private var temp: URL { root.appendingPathComponent("tmp") }

    public init(root: URL, limits: StorageLimits, freeBytes: @escaping @Sendable (URL) -> Int64 = SnapshotStore.volumeFreeBytes) {
        self.root = root; self.limits = limits; self.freeBytes = freeBytes
    }

    public static func volumeFreeBytes(_ url: URL) -> Int64 {
        var s = statfs()
        return statfs(url.path, &s) == 0 ? Int64(clamping: UInt64(s.f_bavail) * UInt64(s.f_bsize)) : 0
    }

    public func updateLimits(_ limits: StorageLimits) { self.limits = limits }

    // MARK: Saving

    /// Saves the folder's current state, or returns nil if no file's contents changed since the last snapshot.
    public func take(of folder: URL, copyID: UUID, note: String? = nil) throws -> Snapshot? {
        let start = lstatus(folder.path)
        guard let start, start.isFolder else { throw SnapshotError.notAFolder(folder.path) }
        try refuseOverlap(folder)
        try prepare()
        let free = freeBytes(root)
        guard free >= limits.minimumFreeBytes else { throw SnapshotError.lowDiskSpace(free: free, needed: limits.minimumFreeBytes) }

        let previous = try snapshots(for: copyID).first
        let old = Dictionary(try previous.map { try load($0.id).files }?.map { ($0.path, $0) } ?? [], uniquingKeysWith: { a, _ in a })

        var blocked: String?
        let walked = Set(try FileTree.walk(folder) { path in
            if lstatus(folder.path + "/" + path) != nil || errno != ENOENT { blocked = blocked ?? path }
        }.map(\.path))
        if let blocked { throw SnapshotError.unreadable(folder.path + "/" + blocked) }

        var files: [File] = [], added = 0, modified = 0
        // Files known from last time are rechecked even if the walk missed them, so "removed" always means really gone.
        for path in walked.union(old.keys).sorted() {
            try Task.checkCancellation()
            let before = old[path]
            guard let st = try probe(path, in: folder.path, walked: walked.contains(path)) else { continue }
            // ponytail: an edit that keeps both size and date is missed, as the contract asks; also compare ctime if that matters.
            let same = before.map { $0.size == st.st_size && $0.modified == st.modifiedNanos } ?? false
            var file: File
            if st.isDataless {
                guard let before else { continue } // never downloaded: walk skips these too
                guard same || st.isFolder else { throw SnapshotError.notDownloaded(folder.path + "/" + path) }
                file = before
            } else if same, let before, lstatus(blobs.appendingPathComponent(before.hash).path)?.st_size == before.size {
                file = before
                file.mode = st.st_mode & 0o777
            } else if let stored = try store(folder.path + "/" + path) {
                file = stored
                file.path = path
            } else { continue }
            files.append(file)
            if let before { if before.hash != file.hash { modified += 1 } } else { added += 1 }
        }
        // If the folder itself moved or its disk was ejected, everything looks deleted. Don't believe it.
        guard let end = lstatus(folder.path), end.st_dev == start.st_dev, end.st_ino == start.st_ino else {
            throw SnapshotError.folderChanged(folder.path)
        }

        let removed = added + old.count - files.count
        if previous != nil, added + modified + removed == 0 { return nil }
        // Keep history ordered even if the clock was set back.
        let date = max(Date(), previous.map { $0.date.addingTimeInterval(0.001) } ?? .distantPast)
        let snapshot = Snapshot(copyID: copyID, date: date, note: Self.clean(note), fileCount: files.count, added: added, modified: modified, removed: removed)
        try save(Manifest(snapshot: snapshot, files: files))
        index[copyID, default: []].insert(snapshot, at: 0)
        return snapshot
    }

    /// The file or folder that decides `path`'s fate; nil if it's gone or no longer a regular file.
    private func probe(_ path: String, in folder: String, walked: Bool) throws -> stat? {
        let parts = components(path)
        for i in (walked ? parts.count - 1 : 0)..<parts.count {
            let full = folder + "/" + parts[...i].joined(separator: "/")
            guard let st = lstatus(full) else {
                if errno == ENOENT || errno == ENOTDIR { return nil }
                throw SnapshotError.unreadable(full)
            }
            if st.isDataless { return st }
            if i == parts.count - 1 { return st.isFile && !JunkRules.files.contains(parts[i]) ? st : nil }
            if !st.isFolder || JunkRules.directories.contains(parts[i]) { return nil }
        }
        return nil
    }

    /// Clones first and hashes the clone, so a blob always holds exactly what its name says. Nil if the file vanished.
    private func store(_ source: String) throws -> File? {
        let clone = temp.appendingPathComponent(UUID().uuidString).path
        defer { discard(clone) }
        guard let st = try copy(source, to: clone, on: root) else { return nil }
        let hash = try sha256(clone, sync: true)
        guard chmod(clone, 0o400) == 0, rename(clone, blobs.appendingPathComponent(hash).path) == 0 else { throw failure("save", source) }
        return File(path: "", size: st.st_size, modified: st.modifiedNanos, mode: st.st_mode & 0o777, hash: hash)
    }

    /// Makes an independent, owner-writable copy. Returns the size, date and mode belonging to the copied bytes,
    /// or nil if the source vanished or is no longer a regular file.
    // ponytail: extended attributes follow the blob, so files with equal bytes share the last-saved one's tags. Store them per entry if that matters.
    private func copy(_ source: String, to destination: String, on volume: URL) throws -> stat? {
        guard var st = lstatus(source) else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw SnapshotError.unreadable(source)
        }
        guard st.isFile else { return nil }
        var failed = clonefile(source, destination, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY)) != 0
        if failed, errno == ENOTSUP || errno == EXDEV {
            let free = freeBytes(volume), needed = st.st_size + limits.minimumFreeBytes
            guard free >= needed else { throw SnapshotError.lowDiskSpace(free: free, needed: needed) }
            failed = copyfile(source, destination, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC)) != 0
            // Keep the date from before the copy: if the file was edited meanwhile, the next snapshot sees a new date.
            if !failed { st.st_size = lstatus(destination)?.st_size ?? -1 }
        } else if !failed, let cloned = lstatus(destination) {
            st = cloned
        }
        if failed {
            let code = errno
            if code == ENOENT || code == ENOTDIR, lstatus(source) == nil { return nil }
            if code == EACCES || code == EPERM { throw SnapshotError.unreadable(source) }
            throw SnapshotError.system(action: "copy", path: source, code: code)
        }
        guard st.isFile else { return nil } // swapped for a link just before the clone
        // Clones inherit the "locked" flag, which would block renaming.
        guard st.st_flags == 0 || lchflags(destination, 0) == 0, chmod(destination, 0o600) == 0 else { throw failure("prepare", destination) }
        return st
    }

    private func sha256(_ path: String, sync: Bool = false) throws -> String {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure("read", path) }
        defer { close(fd) }
        var hasher = SHA256()
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            try Task.checkCancellation()
            let n = read(fd, buffer.baseAddress, buffer.count)
            if n < 0 { if errno == EINTR { continue }; throw failure("read", path) }
            if n == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<n]))
        }
        if sync, fsync(fd) != 0 { throw failure("save", path) }
        return hasher.finalize().map { String($0 >> 4, radix: 16) + String($0 & 15, radix: 16) }.joined()
    }

    // MARK: Reading

    /// Newest first. Throws if this copy's history is damaged rather than hiding part of it.
    public func snapshots(for copyID: UUID) throws -> [Snapshot] {
        if let known = index[copyID] { return known }
        let folder = manifests.appendingPathComponent(copyID.uuidString)
        let list = try contents(of: folder).filter { $0.hasSuffix(".json") }.map { name in
            try autoreleasepool { try decode(folder.appendingPathComponent(name)).snapshot }
        }.sorted { $0.date > $1.date }
        index[copyID] = list
        return list
    }

    public func tree(for snapshotID: UUID) throws -> FileTree {
        let files = try load(snapshotID).files
        let blobs = blobs
        let hashes = Dictionary(files.map { ($0.path, $0.hash) }, uniquingKeysWith: { a, _ in a })
        return FileTree(entries: files.map {
            FileEntry(path: $0.path, size: $0.size, modified: Date(timeIntervalSince1970: Double($0.modified) / 1e9), hash: $0.hash)
        }, resolve: { hashes[$0].map(blobs.appendingPathComponent) })
    }

    /// An empty note clears it. Snapshots with a note are never pruned.
    public func setNote(_ note: String?, for snapshotID: UUID) throws {
        try prepare()
        var manifest = try load(snapshotID)
        manifest.snapshot.note = Self.clean(note)
        try save(manifest)
        index[manifest.snapshot.copyID] = nil
    }

    // MARK: Restoring

    /// Recreates a snapshot as the new folder `parent/named`. Built under a hidden name, so it only appears once complete.
    // ponytail: a crash mid-restore leaves that hidden ".fms-restoring-…" folder behind; record it in the store if cleanup is wanted.
    public func restore(_ snapshotID: UUID, into parent: URL, named name: String) throws -> URL {
        guard components(name).count == 1, Self.isSafe(name) else { throw SnapshotError.invalidName(name) }
        guard stat(following: parent.path)?.isFolder == true else { throw SnapshotError.notAFolder(parent.path) }
        try refuseOverlap(parent, insideOnly: true)
        let manifest = try load(snapshotID)
        let destination = parent.appendingPathComponent(name)
        guard lstatus(destination.path) == nil else { throw SnapshotError.destinationExists(destination.path) }

        let staging = parent.appendingPathComponent(".fms-restoring-\(UUID().uuidString)")
        guard mkdir(staging.path, 0o755) == 0 else { throw failure("create", staging.path) }
        var finished = false
        defer { if !finished { try? FileManager.default.removeItem(at: staging) } } // only ever our own partial copy
        for file in manifest.files {
            try Task.checkCancellation()
            let target = staging.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard try copy(blobs.appendingPathComponent(file.hash).path, to: target.path, on: parent) != nil,
                  try sha256(target.path) == file.hash else { throw SnapshotError.damaged(file.path) }
            let date = timespec(tv_sec: Int(file.modified.floorDiv(1_000_000_000)), tv_nsec: Int(file.modified.floorMod(1_000_000_000)))
            guard utimensat(AT_FDCWD, target.path, [date, date], AT_SYMLINK_NOFOLLOW) == 0, chmod(target.path, file.mode & 0o777) == 0 else {
                throw failure("restore", target.path)
            }
        }
        if renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            guard errno == ENOTSUP || errno == EINVAL else {
                throw errno == EEXIST ? SnapshotError.destinationExists(destination.path) : failure("create", destination.path)
            }
            // Disk can't rename exclusively. Plain rename still can't replace anything but an empty folder.
            guard lstatus(destination.path) == nil else { throw SnapshotError.destinationExists(destination.path) }
            guard rename(staging.path, destination.path) == 0 else { throw failure("create", destination.path) }
        }
        finished = true
        return destination
    }

    // MARK: Space

    /// Bytes only the history holds; data still shared with your files is free.
    public func usage() -> Int64 {
        guard let paths = FileManager.default.enumerator(atPath: root.path) else { return 0 }
        var total: Int64 = 0
        while let path = paths.nextObject() as? String { total += privateBytes(root.path + "/" + path) }
        return total
    }

    /// Also collects blobs left by interrupted or failed snapshots. Touches nothing if any manifest is unreadable.
    public func prune(now: Date = Date()) throws -> PruneResult {
        try prepare()
        var result = PruneResult()
        var (known, references) = counted
        counted = ([], [:]) // put back at the end; if anything throws, the next run counts from scratch
        var present: [String: Snapshot] = [:]
        var candidates: [Snapshot] = []
        for name in try contents(of: manifests) {
            guard let copyID = UUID(uuidString: name) else { continue }
            let list = try snapshots(for: copyID)
            for snapshot in list { present[try mark(snapshot)] = snapshot }
            candidates += list.dropFirst().filter { $0.note == nil }
        }
        // One was changed or removed behind our back: count them all again.
        if !known.isSubset(of: present.keys) { (known, references) = ([], [:]) }
        for (mark, snapshot) in present where !known.contains(mark) {
            try Task.checkCancellation()
            try autoreleasepool { for hash in Set(try load(snapshot.id).files.map(\.hash)) { references[hash, default: 0] += 1 } }
        }
        known = Set(present.keys)
        for name in try contents(of: blobs) where Self.isHash(name) && references[name] == nil {
            result.freedBytes += try delete(blobs.appendingPathComponent(name))
        }

        /// Manifest first: a crash in between leaves only unreferenced blobs.
        func remove(_ snapshot: Snapshot) throws {
            try Task.checkCancellation()
            let hashes = Set(try load(snapshot.id).files.map(\.hash))
            known.remove(try mark(snapshot))
            result.freedBytes += try delete(manifestURL(snapshot))
            index[snapshot.copyID]?.removeAll { $0.id == snapshot.id }
            result.removedSnapshots += 1
            for hash in hashes {
                references[hash, default: 0] -= 1
                if references[hash] == 0 { references[hash] = nil; result.freedBytes += try delete(blobs.appendingPathComponent(hash)) }
            }
        }

        candidates.sort { $0.date < $1.date }
        let cutoff = now.addingTimeInterval(-Double(limits.maxAgeDays) * 86_400)
        let expired = candidates.prefix { $0.date < cutoff }
        for snapshot in expired { try remove(snapshot) }
        var rest = candidates.dropFirst(expired.count)
        // Measure again after each pass: deleting one blob can make blocks it shared private to another.
        var used = usage()
        while used > limits.maxBytes, !rest.isEmpty {
            let goal = result.freedBytes + used - limits.maxBytes
            while result.freedBytes < goal, let oldest = rest.popFirst() { try remove(oldest) }
            used = usage()
        }
        result.needsAttention = used > limits.maxBytes
        result.usedBytes = used
        counted = (known, references)
        return result
    }

    /// Differs if the manifest was replaced or altered since.
    private func mark(_ snapshot: Snapshot) throws -> String {
        let path = manifestURL(snapshot).path
        guard let st = lstatus(path) else { throw errno == ENOENT ? SnapshotError.notFound : failure("read", path) }
        return "\(snapshot.id) \(st.st_ino) \(st.st_size) \(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)"
    }

    private func delete(_ url: URL) throws -> Int64 {
        let bytes = privateBytes(url.path)
        if unlink(url.path) != 0 {
            if errno == ENOENT { return 0 }
            throw failure("remove", url.path)
        }
        return bytes
    }

    private func privateBytes(_ path: String) -> Int64 {
        guard let st = lstatus(path), st.isFile else { return 0 }
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        // Reply: UInt32 length, attribute_set_t (5 x UInt32, forkattr last), off_t
        var reply = [UInt8](repeating: 0, count: 32)
        guard getattrlist(path, &request, &reply, reply.count, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)) == 0 else { return st.st_size }
        return reply.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self) & UInt32(ATTR_CMNEXT_PRIVATESIZE) != 0
                ? $0.loadUnaligned(fromByteOffset: 24, as: Int64.self) : st.st_size
        }
    }

    // MARK: Files on disk

    /// Creates the store's folders and, once per launch, clears temporary files an interrupted run left.
    private func prepare() throws {
        for folder in [root, blobs, manifests, temp] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        if prepared { return }
        for name in try contents(of: temp) { discard(temp.appendingPathComponent(name).path) }
        prepared = true
    }

    private func discard(_ path: String) {
        lchflags(path, 0)
        unlink(path)
    }

    private func manifestURL(_ s: Snapshot) -> URL {
        manifests.appendingPathComponent(s.copyID.uuidString).appendingPathComponent(s.id.uuidString + ".json")
    }

    private func save(_ manifest: Manifest) throws {
        let url = manifestURL(manifest.snapshot)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let draft = temp.appendingPathComponent(UUID().uuidString)
        defer { discard(draft.path) }
        try JSONEncoder().encode(manifest).write(to: draft)
        // Flush the drive's cache (blobs included) before the manifest becomes visible.
        let fd = open(draft.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw failure("save", draft.path) }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0, rename(draft.path, url.path) == 0 else { throw failure("save", url.path) }
    }

    private func load(_ id: UUID) throws -> Manifest {
        for copy in try contents(of: manifests) {
            let url = manifests.appendingPathComponent(copy).appendingPathComponent(id.uuidString + ".json")
            if lstatus(url.path) != nil { return try decode(url) }
        }
        throw SnapshotError.notFound
    }

    /// Manifests are checked here, once, so no caller can be led outside the store or a restored folder.
    private func decode(_ url: URL) throws -> Manifest {
        let data = try Data(contentsOf: url)
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifestURL(manifest.snapshot).lastPathComponent == url.lastPathComponent,
              manifest.snapshot.copyID.uuidString == url.deletingLastPathComponent().lastPathComponent,
              manifest.files.allSatisfy({ Self.isSafe($0.path) && Self.isHash($0.hash) })
        else { throw SnapshotError.damaged(url.lastPathComponent) }
        return manifest
    }

    private func contents(of folder: URL) throws -> [String] {
        if lstatus(folder.path) == nil, errno == ENOENT { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path)
    }

    // MARK: Checks

    /// Compares by file identity, so links, letter case and /private aliases can't hide an overlap.
    private func refuseOverlap(_ folder: URL, insideOnly: Bool = false) throws {
        func isInside(_ child: URL, _ ancestor: URL) -> Bool {
            guard let target = stat(following: ancestor.path) else { return false }
            var path = child
            while stat(following: path.path) == nil, path.path != "/" { path.deleteLastPathComponent() } // store not created yet
            guard let real = realpath(path.path, nil) else { return false }
            defer { free(real) }
            path = URL(fileURLWithPath: String(cString: real))
            while true {
                if let st = stat(following: path.path), st.st_dev == target.st_dev, st.st_ino == target.st_ino { return true }
                if path.path == "/" { return false }
                path.deleteLastPathComponent()
            }
        }
        if isInside(folder, root) || (!insideOnly && isInside(root, folder)) { throw SnapshotError.overlapsStore(folder.path) }
    }

    private static func isSafe(_ path: String) -> Bool {
        !path.utf8.contains(0) && components(path).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func isHash(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func clean(_ note: String?) -> String? {
        let text = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    private func failure(_ action: String, _ path: String) -> SnapshotError {
        let code = errno
        return code == ENOSPC ? .lowDiskSpace(free: freeBytes(root), needed: limits.minimumFreeBytes) : .system(action: action, path: path, code: code)
    }
}

/// Splits on "/" bytes; Swift would otherwise treat "/" plus a combining accent as one character.
private func components(_ path: String) -> [String] {
    path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).map { String(Substring($0)) }
}

private func lstatus(_ path: String) -> stat? {
    var st = stat()
    return lstat(path, &st) == 0 ? st : nil
}

private func stat(following path: String) -> stat? {
    var st = stat()
    return stat(path, &st) == 0 ? st : nil
}

private extension stat {
    var isFile: Bool { st_mode & S_IFMT == S_IFREG }
    var isFolder: Bool { st_mode & S_IFMT == S_IFDIR }
    var isDataless: Bool { st_flags & 0x4000_0000 != 0 } // SF_DATALESS: in iCloud only
    var modifiedNanos: Int64 { Int64(st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st_mtimespec.tv_nsec) }
}

private extension Int64 {
    // Dates before 1970 are negative; nanoseconds must not be.
    func floorMod(_ n: Int64) -> Int64 { let r = self % n; return r < 0 ? r + n : r }
    func floorDiv(_ n: Int64) -> Int64 { (self - floorMod(n)) / n }
}
