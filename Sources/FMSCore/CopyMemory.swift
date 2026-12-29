import Foundation

/// A copy the app has seen, kept after it disappears so its ID (and so its history) survives
/// being renamed in Finder, trashed and put back, or on a disk that was unplugged.
public struct RememberedCopy: Codable, Hashable, Sendable {
    public var copy: ProjectCopy
    public var projectID: UUID
    public var projectName: String
    public var inode: UInt64
}

public enum CopyMemory {
    public static func inode(_ url: URL) -> UInt64? {
        var st = stat()
        return lstat(url.path, &st) == 0 ? st.st_ino : nil
    }

    /// Adds the current copies to `memory`, replacing older records of the same copy.
    public static func remember(_ projects: [Project], in memory: [RememberedCopy]) -> [RememberedCopy] {
        var byID = Dictionary(memory.map { ($0.copy.id, $0) }, uniquingKeysWith: { _, b in b })
        for project in projects {
            for copy in project.copies {
                guard let inode = inode(copy.url) else { continue }
                byID[copy.id] = RememberedCopy(copy: copy, projectID: project.id, projectName: project.name, inode: inode)
            }
        }
        return byID.values.sorted { $0.copy.id.uuidString < $1.copy.id.uuidString }
    }

    /// Reconnects found folders with copies known under another path, or known earlier. Call before `CopyGrouper.group`.
    public static func reconcile(_ projects: [Project], memory: [RememberedCopy], found: [URL]) -> [Project] {
        var projects = projects
        let known = Set(projects.flatMap(\.copies).map(\.url.path))
        let foundPaths = Set(found.map(\.path))
        var used: Set<UUID> = []
        for url in found where !known.contains(url.path) {
            let node = inode(url)
            let free = memory.filter { !used.contains($0.copy.id) && ($0.copy.url.path == url.path || !foundPaths.contains($0.copy.url.path)) }
            // The same folder under a new name wins over a different folder at an old path.
            guard let match = free.first(where: { $0.inode == node }) ?? free.first(where: { $0.copy.url.path == url.path }) else { continue }
            used.insert(match.copy.id)
            var copy = match.copy
            for p in projects.indices {
                if let c = projects[p].copies.firstIndex(where: { $0.id == copy.id }) { copy = projects[p].copies.remove(at: c); copy.url = url; projects[p].copies.append(copy); break }
            }
            if projects.contains(where: { $0.copies.contains { $0.id == copy.id } }) { continue }
            copy.url = url
            if let p = projects.firstIndex(where: { $0.id == match.projectID }) {
                projects[p].copies.append(copy)
            } else {
                projects.append(Project(id: match.projectID, name: match.projectName, copies: [copy]))
            }
        }
        return projects
    }
}
