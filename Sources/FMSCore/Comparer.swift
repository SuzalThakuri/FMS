import CryptoKit
import Foundation
import Synchronization

public struct GitCommit: Hashable, Sendable {
    public var hash: String
    public var date: Date
    public var author: String
    public var subject: String
    public init(hash: String, date: Date, author: String, subject: String) {
        self.hash = hash; self.date = date; self.author = author; self.subject = subject
    }
}

public enum ComparerError: LocalizedError {
    case unreadable(String)
    case gitFailed(Int32)
    public var errorDescription: String? {
        switch self {
        case .unreadable(let path): "Couldn't read “\(path)”."
        case .gitFailed(let status): "Git couldn't read this (exit code \(status))."
        }
    }
}

/// The state in which a copy was last found identical, so unchanged files needn't be read again.
/// Never saved: each launch checks the bytes once.
public final class IdenticalMemo: Sendable {
    fileprivate let pairs = Mutex<[UUID: [SHA256Digest]]>([:])
    public init() {}
}

public struct Comparer: Sendable {
    private static let diffLimit = 2_000_000

    public init() {}

    public func compare(_ old: FileTree, _ new: FileTree) throws -> [FileChange] {
        var before = Dictionary(old.entries.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var changes: [FileChange] = []
        for b in new.entries {
            try Task.checkCancellation()
            guard let a = before.removeValue(forKey: b.path) else {
                changes.append(FileChange(path: b.path, kind: .added, newSize: b.size, newModified: b.modified))
                continue
            }
            let same: Bool
            if a.size != b.size { same = false }
            else if let x = a.hash, let y = b.hash { same = x == y }
            else { same = try sameBytes(b.path, old, new) }
            if !same {
                changes.append(FileChange(path: b.path, kind: .modified, oldSize: a.size, newSize: b.size, oldModified: a.modified, newModified: b.modified))
            }
        }
        changes += before.values.map { FileChange(path: $0.path, kind: .removed, oldSize: $0.size, oldModified: $0.modified) }
        // Missing here may only mean "still in iCloud", so say nothing about those.
        let unknown = Set(old.notDownloaded + new.notDownloaded)
        if !unknown.isEmpty {
            changes.removeAll { change in
                let parts = change.path.split(separator: "/")
                return parts.indices.contains { unknown.contains(parts[...$0].joined(separator: "/")) }
            }
        }
        return changes.sorted { $0.path < $1.path }
    }

    /// With `memo`, reads no bytes if neither side was touched since this copy (`id`) was last found identical to `old`.
    public func areIdentical(_ old: FileTree, _ new: FileTree, memo: IdenticalMemo? = nil, id: UUID = UUID()) throws -> Bool {
        guard old.notDownloaded.isEmpty, new.notDownloaded.isEmpty else { return false } // can't know
        // Taken before any byte is read, so a write during the check makes the next one read again.
        let stamps = [old.stamp, new.stamp].compactMap { $0 }
        if stamps.count == 2, let memo, memo.pairs.withLock({ $0[id] }) == stamps { return true }
        // Cheap check first: no need to read any bytes if names or sizes already differ.
        func shape(_ t: FileTree) -> [String: Int64] { Dictionary(t.entries.map { ($0.path, $0.size) }, uniquingKeysWith: { a, _ in a }) }
        let same = try shape(old) == shape(new) && compare(old, new).isEmpty
        memo?.pairs.withLock { $0[id] = same && stamps.count == 2 ? stamps : nil }
        return same
    }

    /// Unified diff lines, or nil for binary files and files over 2 MB. A nil URL is an empty side.
    public func lineDiff(old: URL?, new: URL?) throws -> [DiffLine]? {
        for url in [old, new].compactMap({ $0 }) {
            let handle = try open(url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.diffLimit + 1) ?? Data()
            if data.count > Self.diffLimit || data.contains(0) { return nil }
        }
        // --text: binary was ruled out above, so attributes can't turn the output into "Binary files differ".
        let (status, output) = try git(["diff", "--no-index", "--no-ext-diff", "--no-textconv", "--no-color", "--text", "-U3",
                                        "--", old?.path ?? "/dev/null", new?.path ?? "/dev/null"])
        guard status == 0 || status == 1 else { throw ComparerError.gitFailed(status) }

        var lines: [DiffLine] = []
        var oldNumber = 0, newNumber = 0
        // Split bytes, not Characters: Swift treats "\r\n" as a single Character.
        for raw in output.split(separator: 10) {
            let line = String(decoding: raw, as: UTF8.self)
            if line.hasPrefix("@@") {
                let ranges = line.split(separator: " ")
                func start(_ i: Int) -> Int { Int(ranges[i].dropFirst().prefix { $0 != "," }) ?? 0 }
                (oldNumber, newNumber) = (start(1), start(2))
                lines.append(DiffLine(kind: .hunk, oldNumber: nil, newNumber: nil, text: line))
                continue
            }
            if lines.isEmpty { continue } // file headers
            let text = String(decoding: raw.dropFirst(), as: UTF8.self)
            switch raw.first {
            case UInt8(ascii: " "):
                lines.append(DiffLine(kind: .context, oldNumber: oldNumber, newNumber: newNumber, text: text))
                oldNumber += 1; newNumber += 1
            case UInt8(ascii: "-"):
                lines.append(DiffLine(kind: .removed, oldNumber: oldNumber, newNumber: nil, text: text))
                oldNumber += 1
            case UInt8(ascii: "+"):
                lines.append(DiffLine(kind: .added, oldNumber: nil, newNumber: newNumber, text: text))
                newNumber += 1
            default: continue // "\ No newline at end of file"
            }
        }
        return lines
    }

    public func gitLog(_ folder: URL, limit: Int) throws -> [GitCommit] {
        let dotGit = folder.appendingPathComponent(".git")
        // attributesOfItem doesn't follow symlinks.
        guard let type = try? FileManager.default.attributesOfItem(atPath: dotGit.path)[.type] as? FileAttributeType,
              type != .typeSymbolicLink else { return [] }
        // An explicit --git-dir stops git from searching upwards into a parent repo.
        let repo = "--git-dir=" + dotGit.path
        let head = try git([repo, "rev-parse", "-q", "--verify", "HEAD"]).status
        if head == 1 { return [] } // no commits yet
        guard head == 0 else { throw ComparerError.gitFailed(head) }
        // --no-show-signature: repo config could otherwise make log run a gpg program.
        let (status, output) = try git([repo, "log", "-z", "--no-show-signature", "--no-color", "--encoding=UTF-8",
                                        "--format=%H%x00%at%x00%an%x00%s", "-n\(max(0, limit))", "HEAD", "--"])
        guard status == 0 else { throw ComparerError.gitFailed(status) }
        let fields = output.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        return stride(from: 0, to: fields.count - 3, by: 4).map {
            GitCommit(hash: fields[$0], date: Date(timeIntervalSince1970: Double(fields[$0 + 1]) ?? 0),
                      author: fields[$0 + 2], subject: fields[$0 + 3])
        }
    }

    private func sameBytes(_ path: String, _ old: FileTree, _ new: FileTree) throws -> Bool {
        guard let x = old.resolve(path), let y = new.resolve(path) else { throw ComparerError.unreadable(path) }
        let a = try open(x), b = try open(y)
        defer { try? a.close(); try? b.close() }
        while true {
            let chunk = try a.read(upToCount: 1 << 16) ?? Data()
            if try chunk != (b.read(upToCount: 1 << 16) ?? Data()) { return false }
            if chunk.isEmpty { return true }
        }
    }

    /// Opens a regular file for reading without following a symlink.
    private func open(_ url: URL) throws -> FileHandle {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        var st = stat()
        guard fd >= 0 else { throw ComparerError.unreadable(url.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { throw ComparerError.unreadable(url.path) }
        return handle
    }

    /// Runs git with none of the user's or system's configuration.
    private func git(_ arguments: [String]) throws -> (status: Int32, output: Data) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "core.fsmonitor=false", "-c", "core.attributesFile=/dev/null"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        var environment = [
            "PATH": "/usr/bin:/bin", "HOME": "/dev/null", "LC_ALL": "C",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_ATTR_NOSYSTEM": "1",
            "GIT_NO_LAZY_FETCH": "1", "GIT_OPTIONAL_LOCKS": "0",
        ]
        // /usr/bin/git is a shim that needs these to find the real one.
        for key in ["TMPDIR", "DEVELOPER_DIR"] { environment[key] = ProcessInfo.processInfo.environment[key] }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }
}
