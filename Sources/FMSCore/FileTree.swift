import CryptoKit
import Foundation

/// Names that are never the user's own work: skipped for dates, history and comparison.
public enum JunkRules {
    public static let directories: Set<String> = [
        "node_modules", ".git", ".build", "build", "dist", "out", "target", "DerivedData", ".next", ".nuxt",
        ".turbo", ".cache", ".parcel-cache", ".wrangler", ".venv", "venv", "__pycache__", ".pytest_cache",
        ".mypy_cache", ".gradle", ".svelte-kit", "Pods", "coverage", ".Trash",
    ]
    public static let files: Set<String> = [".DS_Store", ".localized", "Icon\r"]
}

public struct FileEntry: Codable, Hashable, Sendable {
    public var path: String // relative, "/"-separated
    public var size: Int64
    public var modified: Date
    public var hash: String? // SHA-256 hex, when known
    public init(path: String, size: Int64, modified: Date, hash: String? = nil) {
        self.path = path; self.size = size; self.modified = modified; self.hash = hash
    }
}

/// A set of files plus a way to reach their bytes: a live folder or a saved snapshot.
public struct FileTree: Sendable {
    public var entries: [FileEntry]
    public var resolve: @Sendable (String) -> URL?
    /// Files or folders that exist only in iCloud, so their contents are unknown here.
    public var notDownloaded: [String] = []
    /// Changes whenever any file here is written to, replaced, added or removed, even if its size and date are put back.
    /// Nil if the disk can't promise that.
    var stamp: SHA256Digest?
    public init(entries: [FileEntry], resolve: @escaping @Sendable (String) -> URL?) {
        self.entries = entries; self.resolve = resolve
    }

    /// Throws if any part is unreadable: a comparison would otherwise call those files removed.
    public static func folder(_ root: URL) throws -> FileTree {
        var blocked: String?
        var cloudOnly: [String] = []
        var volume = statfs(), rootStatus = stat(), hasher = SHA256()
        // Only APFS is trusted to record every write to the nanosecond; exFAT, for example, keeps no change time.
        var canStamp = statfs(root.path, &volume) == 0 && stat(root.path, &rootStatus) == 0
            && withUnsafeBytes(of: volume.f_fstypename) { $0.starts(with: Array("apfs\0".utf8)) }
        let entries = try walk(root, unreadable: { blocked = blocked ?? $0 }, notDownloaded: { cloudOnly.append($0) }, examined: { path, st in
            if st.st_dev != rootStatus.st_dev { canStamp = false }
            hasher.update(data: Data(path.utf8))
            // The change time can't be set by apps, unlike the modification date.
            let numbers = [0, Int64(bitPattern: st.st_ino), st.st_size, Int64(st.st_mtimespec.tv_sec), Int64(st.st_mtimespec.tv_nsec), Int64(st.st_ctimespec.tv_sec), Int64(st.st_ctimespec.tv_nsec)]
            numbers.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        })
        if let blocked {
            throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: root.appendingPathComponent(blocked).path])
        }
        var tree = FileTree(entries: entries, resolve: { root.appendingPathComponent($0) })
        tree.notDownloaded = cloudOnly
        if canStamp { tree.stamp = hasher.finalize() }
        return tree
    }

    /// The user's own regular files under `root`, sorted by path. Symlinks are never followed,
    /// and iCloud files that aren't downloaded are skipped so reading them can't trigger a download.
    /// Throws if `root` is unreadable; unreadable subfolders are reported via `unreadable`.
    public static func walk(_ root: URL, unreadable: ((String) -> Void)? = nil, notDownloaded: ((String) -> Void)? = nil, examined: ((String, stat) -> Void)? = nil) throws -> [FileEntry] {
        var result: [FileEntry] = []
        func visit(_ dir: String, _ prefix: String) throws {
            for name in try FileManager.default.contentsOfDirectory(atPath: dir) {
                try Task.checkCancellation()
                let full = dir + "/" + name
                var st = stat()
                guard lstat(full, &st) == 0 else {
                    if errno != ENOENT { unreadable?(prefix + name) } // ENOENT: deleted while walking
                    continue
                }
                if st.st_flags & 0x4000_0000 != 0 { // SF_DATALESS
                    if !JunkRules.directories.contains(name) && !JunkRules.files.contains(name) { notDownloaded?(prefix + name) }
                    continue
                }
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    if JunkRules.directories.contains(name) { continue }
                    do { try visit(full, prefix + name + "/") } catch let e as CancellationError { throw e } catch { unreadable?(prefix + name) }
                case S_IFREG:
                    if JunkRules.files.contains(name) { continue }
                    examined?(prefix + name, st)
                    let t = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
                    result.append(FileEntry(path: prefix + name, size: st.st_size, modified: Date(timeIntervalSince1970: t)))
                default: continue
                }
            }
        }
        try visit(root.path, "")
        return result.sorted { $0.path < $1.path }
    }
}
