import Foundation

public struct ProjectScanner: Sendable {
    public init() {}

    private static let markers: Set<String> = [
        ".git", "package.json", "pyproject.toml", "requirements.txt", "Package.swift", "Cargo.toml",
        "go.mod", "pom.xml", "build.gradle", "Gemfile", "composer.json", "index.html",
    ]
    /// Never projects themselves when directly under the scan root: a stray index.html would hide everything below.
    private static let containers: Set<String> = ["Desktop", "Documents", "Downloads"]

    /// Finds project folders below `root` (`root` itself is only a container).
    /// `progress` receives the number of projects found so far.
    public func discover(in root: URL, progress: (@Sendable (Int) -> Void)?) async throws -> [DiscoveredFolder] {
        var found: [DiscoveredFolder] = []
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        func visit(_ dir: URL, _ names: [String], isRoot: Bool) throws {
            let systemLevel = isRoot || dir.path == home
            var children: [(url: URL, key: String)] = []
            for name in names.sorted() {
                try Task.checkCancellation()
                if name.hasPrefix(".") || JunkRules.directories.contains(name) { continue }
                if systemLevel && (name == "Library" || name == "Applications") { continue }
                let url = dir.appendingPathComponent(name, isDirectory: true)
                var st = stat()
                guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { continue }
                if st.st_flags & (0x4000_0000 | UInt32(UF_HIDDEN)) != 0 { continue } // SF_DATALESS or hidden
                if !url.pathExtension.isEmpty,
                   (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true { continue }
                children.append((url, CopyGrouper.normalizedName(name)))
            }
            let siblings = Dictionary(children.map { ($0.key, 1) }, uniquingKeysWith: +)
            for (url, key) in children {
                try Task.checkCancellation()
                guard let inside = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { continue }
                let isProject = !(isRoot && Self.containers.contains(url.lastPathComponent))
                    && (siblings[key]! > 1 || inside.contains { Self.markers.contains($0) || $0.hasSuffix(".xcodeproj") })
                if isProject {
                    do { found.append(try inspect(url)) }
                    catch let e as CancellationError { throw e }
                    catch { continue } // became unreadable: skipped like any unreadable folder
                    progress?(found.count)
                } else {
                    try visit(url, inside, isRoot: false)
                }
            }
        }

        try visit(root, FileManager.default.contentsOfDirectory(atPath: root.path), isRoot: true)
        return found
    }

    public func inspect(_ folder: URL) throws -> DiscoveredFolder {
        let files = try FileTree.walk(folder)
        return DiscoveredFolder(
            url: folder,
            lastEdit: files.lazy.map(\.modified).max(),
            fileCount: files.count,
            byteSize: files.reduce(0) { $0 + $1.size },
            gitRootCommit: try rootCommit(folder),
            fingerprint: Set(files.map { "\($0.path)|\($0.size)" }))
    }

    /// Oldest root commit, or nil for no repo, no commits or a broken repo.
    private func rootCommit(_ folder: URL) throws -> String? {
        let gitDir = folder.appendingPathComponent(".git").path
        guard FileManager.default.fileExists(atPath: gitDir) else { return nil }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["--git-dir=" + gitDir, "-c", "core.fsmonitor=false",
                         "rev-list", "--max-parents=0", "--timestamp", "HEAD"]
        let out = Pipe()
        git.standardOutput = out
        git.standardError = FileHandle.nullDevice
        try git.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        git.waitUntilExit()
        guard git.terminationStatus == 0 else { return nil }
        // Lines are "timestamp hash".
        let roots: [(time: Int, hash: String)] = String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .compactMap { line in
                let parts = line.split(separator: " ")
                guard parts.count == 2, let time = Int(parts[0]) else { return nil }
                return (time, String(parts[1]))
            }
        return roots.min { $0 < $1 }?.hash
    }
}
