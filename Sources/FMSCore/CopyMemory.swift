import Foundation

/// A copy the app has seen, kept after it disappears so its ID (and so its history) survives
/// being renamed in Finder, trashed and put back, or on a disk that was unplugged.
public struct RememberedCopy: Codable, Hashable, Sendable {
    public var copy: ProjectCopy
    public var projectID: UUID
    public var projectName: String
    public var inode: UInt64
    /// See `ItemIdentity.born`. Nil in records made by the first version.
    public var born: Int64?

    /// The folder this copy was last known to be, wherever it is now.
    public var identity: ItemIdentity {
        get { ItemIdentity(inode: inode, born: born) }
        set { inode = newValue.inode; born = newValue.born }
    }
}

public enum CopyMemory {
    public static func inode(_ url: URL) -> UInt64? { ItemIdentity(url)?.inode }

    /// Adds the current copies to `memory`, replacing older records of the same copy.
    /// A known copy keeps its identity: the folder at its path may have been swapped since the last scan.
    public static func remember(_ projects: [Project], in memory: [RememberedCopy]) -> [RememberedCopy] {
        var byID = Dictionary(memory.map { ($0.copy.id, $0) }, uniquingKeysWith: { _, b in b })
        for project in projects {
            for copy in project.copies {
                guard let identity = byID[copy.id]?.identity ?? ItemIdentity(copy.url) else { continue }
                byID[copy.id] = RememberedCopy(copy: copy, projectID: project.id, projectName: project.name, inode: identity.inode, born: identity.born)
            }
        }
        return byID.values.sorted { $0.copy.id.uuidString < $1.copy.id.uuidString }
    }

    /// Matches found folders with known copies: by the folder itself wherever it is now, else by an old path
    /// if the contents fit too. Call before `CopyGrouper.group`.
    /// - Parameter saved: "path|size" of each file in a copy's newest snapshot; absent if it has none.
    public static func reconcile(_ projects: [Project], memory: [RememberedCopy], found: [DiscoveredFolder],
                                 saved: [UUID: Set<String>]) -> (projects: [Project], memory: [RememberedCopy]) {
        var projects = projects, memory = memory
        let tracked = Set(projects.flatMap(\.copies).map(\.id))
        var urls: [UUID: URL] = [:]
        var unmatched: [DiscoveredFolder] = []
        for folder in found {
            let identity = ItemIdentity(folder.url)
            let same = memory.indices.filter { i in
                guard urls[memory[i].copy.id] == nil else { return false }
                // Can't be examined right now, so nothing speaks against its path.
                guard let identity else { return memory[i].copy.url.path == folder.url.path && tracked.contains(memory[i].copy.id) }
                return memory[i].identity.matches(identity)
            }
            guard let i = same.first(where: { tracked.contains(memory[$0].copy.id) }) ?? same.first(where: { memory[$0].copy.url.path == folder.url.path }) ?? same.first else {
                unmatched.append(folder)
                continue
            }
            urls[memory[i].copy.id] = folder.url
            if let identity { memory[i].identity = identity }
        }
        for folder in unmatched {
            // Put back from a backup, cloned again, or carried over from another Mac: a new folder with the old contents.
            guard let identity = ItemIdentity(folder.url), let i = memory.indices.first(where: { i in
                let id = memory[i].copy.id
                return urls[id] == nil && memory[i].copy.url.path == folder.url.path
                    && (saved[id].map { CopyGrouper.overlap($0, folder.fingerprint, atLeast: 0.5) } ?? true)
            }) else { continue }
            urls[memory[i].copy.id] = folder.url
            memory[i].identity = identity
        }

        let foundPaths = Set(found.map(\.url.path)), remembered = Set(memory.map(\.copy.id))
        for p in projects.indices {
            projects[p].copies = projects[p].copies.compactMap { copy in
                var copy = copy
                if let url = urls[copy.id] { copy.url = url } else if remembered.contains(copy.id), foundPaths.contains(copy.url.path) { return nil }
                return copy
            }
        }
        for record in memory where !tracked.contains(record.copy.id) {
            guard let url = urls[record.copy.id] else { continue }
            var copy = record.copy
            copy.url = url
            if let p = projects.firstIndex(where: { $0.id == record.projectID }) {
                projects[p].copies.append(copy)
            } else {
                projects.append(Project(id: record.projectID, name: record.projectName, copies: [copy]))
            }
        }
        return (projects, memory)
    }
}
