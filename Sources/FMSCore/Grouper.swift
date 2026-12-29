import Foundation

public enum CopyGrouper {
    /// Lowercased name without copy markers, used to match "Shop copy 2" with "Shop".
    public static func normalizedName(_ name: String) -> String {
        let original = name.lowercased()
        // Bare numbers are limited to 3 digits so years ("Report 2024") survive.
        let suffix = #"([\s_-]*\(\d+\)|[\s_-]+(copy([\s_-]*\d+)?|old|backup|bak|final|v\d+(\.\d+)*|\d{1,3}))\s*$"#
        var result = original
        while let r = result.range(of: suffix, options: .regularExpression), r.lowerBound > result.startIndex {
            result = String(result[..<r.lowerBound])
        }
        let onlyMarker = #"^(copy|old|backup|bak|final|v\d+(\.\d+)*|\d+)$"#
        return result.range(of: onlyMarker, options: .regularExpression) == nil ? result : original
    }

    /// What two folders are compared by; the path set is computed once per folder.
    private struct Signature {
        let folder: DiscoveredFolder
        let name: String
        let paths: Set<String>
        init(_ folder: DiscoveredFolder) {
            self.folder = folder
            name = normalizedName(folder.name)
            // Fingerprints are "path|size", and a path may itself contain "|".
            paths = Set(folder.fingerprint.map { String($0[..<($0.lastIndex(of: "|") ?? $0.endIndex)]) })
        }
    }

    private static func related(_ a: Signature, _ b: Signature) -> Bool {
        if let commit = a.folder.gitRootCommit, commit == b.folder.gitRootCommit { return true }
        // Same name: paths only, so a copy whose files were all edited still matches.
        if a.name == b.name { return overlap(a.paths, b.paths, atLeast: 0.3) }
        guard min(a.folder.fingerprint.count, b.folder.fingerprint.count) >= 5 else { return false }
        return overlap(a.folder.fingerprint, b.folder.fingerprint, atLeast: 0.7)
    }

    /// Jaccard similarity >= threshold.
    private static func overlap(_ a: Set<String>, _ b: Set<String>, atLeast threshold: Double) -> Bool {
        let small = min(a.count, b.count), large = max(a.count, b.count)
        // Jaccard can't exceed small/large, so most pairs never need the set intersection.
        guard small > 0, Double(small) >= threshold * Double(large) else { return false }
        let shared = a.intersection(b).count
        return Double(shared) / Double(small + large - shared) >= threshold
    }

    public static func group(_ found: [DiscoveredFolder], existing: [Project]) -> [Project] {
        let found = found.sorted { $0.url.path < $1.url.path }
        let signatures = found.map(Signature.init)
        var known: [String: (project: Int, copy: ProjectCopy)] = [:]
        for (p, project) in existing.enumerated() {
            for copy in project.copies { known[copy.url.path] = (p, copy) }
        }
        // Hand-placed and archived copies stay in their project; only the rest is regrouped.
        func isFixed(_ copy: ProjectCopy) -> Bool { copy.assignedByUser || copy.status == .archived }
        let fixed = found.indices.filter { known[found[$0].url.path].map { isFixed($0.copy) } ?? false }
        let free = found.indices.filter { !fixed.contains($0) }

        // Union-find. ponytail: all pairs, O(n^2); bucket by name and commit if thousands of projects appear.
        var parent = Array(found.indices)
        func top(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        // Folders already in one project stay together, however far they have diverged.
        var member: [Int: Int] = [:] // existing project -> one of its free folders
        for i in free {
            guard let p = known[found[i].url.path]?.project else { continue }
            if let first = member[p] { parent[top(i)] = top(first) } else { member[p] = i }
        }
        for (n, i) in free.enumerated() {
            for j in free[(n + 1)...] where top(i) != top(j) && related(signatures[i], signatures[j]) {
                parent[top(j)] = top(i)
            }
        }
        let clusters = Dictionary(grouping: free, by: top).values.sorted { $0[0] < $1[0] }

        // Each existing project ID goes to the cluster holding most of its copies.
        var claims: [(cluster: Int, project: Int, count: Int)] = []
        for (c, members) in clusters.enumerated() {
            let counts = Dictionary(members.compactMap { known[found[$0].url.path].map { ($0.project, 1) } }, uniquingKeysWith: +)
            claims += counts.map { (c, $0.key, $0.value) }
        }
        claims.sort { ($1.count, $0.project, $0.cluster) < ($0.count, $1.project, $1.cluster) }
        var target: [Int: Int] = [:] // cluster -> existing project
        var taken: Set<Int> = []
        for claim in claims where target[claim.cluster] == nil && !taken.contains(claim.project) {
            target[claim.cluster] = claim.project
            taken.insert(claim.project)
        }
        // A new cluster may belong with a hand-placed or archived copy.
        for (c, members) in clusters.enumerated() where target[c] == nil {
            if let f = fixed.first(where: { f in members.contains { related(signatures[$0], signatures[f]) } }) {
                target[c] = known[found[f].url.path]!.project
            }
        }

        func makeCopy(_ folder: DiscoveredFolder) -> ProjectCopy {
            var copy = known[folder.url.path]?.copy ?? ProjectCopy(url: folder.url)
            copy.url = folder.url
            copy.lastEdit = folder.lastEdit
            copy.fileCount = folder.fileCount
            copy.byteSize = folder.byteSize
            return copy
        }
        var kept: [Int: [ProjectCopy]] = [:]
        var fresh: [[ProjectCopy]] = []
        for (c, members) in clusters.enumerated() {
            let copies = members.map { makeCopy(found[$0]) }
            if let p = target[c] { kept[p, default: []] += copies } else { fresh.append(copies) }
        }
        for f in fixed { kept[known[found[f].url.path]!.project, default: []].append(makeCopy(found[f])) }
        let foundPaths = Set(found.map(\.url.path))
        for (p, project) in existing.enumerated() {
            kept[p, default: []] += project.copies.filter { $0.status == .archived && !foundPaths.contains($0.url.path) }
        }

        var result: [Project] = []
        for (p, copies) in kept where !copies.isEmpty {
            var project = existing[p]
            project.copies = copies
            if !copies.contains(where: { $0.id == project.pinnedCopyID }) { project.pinnedCopyID = nil }
            result.append(project)
        }
        for copies in fresh {
            let name = copies.map(\.name).min { ($0.count, $0) < ($1.count, $1) }!
            result.append(Project(name: name, copies: copies))
        }
        return result.map { project in
            var project = project
            project.copies.sort { $0.url.path < $1.url.path }
            return classify(project, identical: [])
        }
        .sorted { ($0.name.lowercased(), $0.copies[0].url.path) < ($1.name.lowercased(), $1.copies[0].url.path) }
    }

    /// Marks one copy `.current` (the pinned one, else the newest edit), unless all are archived.
    public static func classify(_ project: Project, identical: Set<UUID>) -> Project {
        var project = project
        let active = project.copies.filter { $0.status != .archived }
        // Equal dates: the shorter name ("Shop" over "Shop copy") is the likelier original.
        func rank(_ c: ProjectCopy) -> (Date, Int, String) { (c.lastEdit ?? .distantPast, -c.name.count, c.url.path) }
        let current = active.first { $0.id == project.pinnedCopyID } ?? active.max { rank($0) < rank($1) }
        for i in project.copies.indices where project.copies[i].status != .archived {
            let id = project.copies[i].id
            project.copies[i].status = id == current?.id ? .current : identical.contains(id) ? .identical : .older
        }
        return project
    }
}
