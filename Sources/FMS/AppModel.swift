import AppKit
import FMSCore
import Observation

struct AppSettings: Codable, Equatable {
    var onboarded = false
    var limits = StorageLimits()
    var quietMinutes = 10
    /// App used by "Open in editor"; nil uses the default app for folders (Finder).
    var editorPath: String?
}

/// Two file sets and what differs between them.
struct Comparison: Sendable {
    var old: FileTree
    var new: FileTree
    var changes: [FileChange]
}

/// Everything the interface shows and does. Views call these methods and never touch the engine directly.
@MainActor @Observable
final class AppModel {
    enum Selection: Hashable { case files, activity, project(Project.ID) }

    private(set) var projects: [Project] = []
    private(set) var operations: [FileOperation] = []
    /// Newest first, per copy. Filled by `loadSnapshots`.
    private(set) var snapshots: [ProjectCopy.ID: [Snapshot]] = [:]
    /// Why a copy's latest automatic snapshot failed.
    private(set) var copyProblems: [ProjectCopy.ID: String] = [:]
    private(set) var isReady = false
    private(set) var isScanning = false
    private(set) var foundSoFar = 0
    private(set) var isWorking = false
    private(set) var historyBytes: Int64 = 0
    private(set) var historyNeedsAttention = false
    private(set) var settings = AppSettings()
    var selection: Selection? = .files
    /// Folder shown in the file browser.
    var browsing: URL
    /// Set to show an alert.
    var problem: String?

    let home: URL
    let archiveRoot: URL
    private let dataRoot: URL
    private let isTest: Bool
    private let actions: FileActions
    private let history: SnapshotStore
    private var store: Store?
    private var watcher: FolderWatcher?
    private var memory: [RememberedCopy] = []
    /// Bumped by every change to paths or grouping, so a scan that overlapped one is redone.
    private var revision = 0
    private var rescanWanted = false

    /// `FMS_TEST_HOME` keeps everything (scan, data, archive) inside one throwaway folder.
    init(testHome: URL? = ProcessInfo.processInfo.environment["FMS_TEST_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }) {
        isTest = testHome != nil
        home = testHome ?? FileManager.default.homeDirectoryForCurrentUser
        browsing = home
        archiveRoot = home.appendingPathComponent("FMS Archive", isDirectory: true)
        dataRoot = home.appendingPathComponent("Library/Application Support/FMS", isDirectory: true)
        actions = FileActions(archiveRoot: archiveRoot)
        history = SnapshotStore(root: dataRoot.appendingPathComponent("History"), limits: StorageLimits())
    }

    // MARK: Starting and scanning

    func start() async {
        guard store == nil else { return }
        do {
            try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let store = try Store(url: dataRoot.appendingPathComponent("fms.sqlite"))
            self.store = store
            projects = try await store.projects()
            operations = try await store.operations(limit: 200)
            if let data = try await store.setting("settings") { settings = try JSONDecoder().decode(AppSettings.self, from: data) }
            if let data = try await store.setting("memory") { memory = try JSONDecoder().decode([RememberedCopy].self, from: data) }
            await history.updateLimits(settings.limits)
            isReady = true
        } catch {
            problem = error.localizedDescription
            return
        }
        if settings.onboarded { await rescan() } // scanning earlier would trigger a burst of permission prompts
        Task { [weak self] in
            // Notices folders added, renamed or removed in Finder.
            while (try? await Task.sleep(for: .seconds(3600))) != nil {
                if self?.settings.onboarded == true { await self?.rescan() }
            }
        }
    }

    func finishOnboarding() async {
        var new = settings
        new.onboarded = true
        await update(new)
        await rescan()
    }

    var hasFullDiskAccess: Bool {
        isTest || FileManager.default.isReadableFile(atPath: home.appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db").path)
    }

    func rescan() async {
        guard store != nil else { return }
        guard !isScanning else { rescanWanted = true; return }
        isScanning = true
        defer { isScanning = false }
        do {
            repeat {
                rescanWanted = false
                foundSoFar = 0
                let before = revision
                let found = try await ProjectScanner().discover(in: home) { n in Task { @MainActor in self.foundSoFar = n } }
                var existing = projects
                let memory = memory
                // An archived copy deleted in Finder is dropped too; `memory` reconnects it if it comes back.
                for p in existing.indices { existing[p].copies.removeAll { $0.status == .archived && !FileManager.default.fileExists(atPath: $0.url.path) } }
                let grouped = await Task.detached { [existing] in
                    CopyGrouper.group(found, existing: CopyMemory.reconcile(existing, memory: memory, found: found.map(\.url))).map(Self.markIdentical)
                }.value
                if revision != before { rescanWanted = true; continue }
                projects = grouped
                try await persist()
            } while rescanWanted
        } catch {
            problem = error.localizedDescription
            return
        }
        startWatching()
        for copy in projects.flatMap(\.copies) where copy.status != .archived { await capture(copy.id) }
        await tidyHistory()
    }

    nonisolated private static func markIdentical(_ project: Project) -> Project {
        let project = CopyGrouper.classify(project, identical: [])
        guard let current = project.copies.first(where: { $0.status == .current }), project.copies.count > 1,
              let tree = try? FileTree.folder(current.url) else { return project }
        // An unreadable copy just isn't called identical.
        let same = project.copies.filter { copy in
            copy.status == .older && ((try? Comparer().areIdentical(tree, .folder(copy.url))) ?? false)
        }
        return CopyGrouper.classify(project, identical: Set(same.map(\.id)))
    }

    private func startWatching() {
        if watcher == nil {
            watcher = FolderWatcher(quietPeriod: Double(settings.quietMinutes) * 60) { url in
                Task { @MainActor [weak self] in await self?.folderWentQuiet(url) }
            }
        }
        watcher?.watch(projects.flatMap(\.copies).filter { $0.status != .archived }.map(\.url))
    }

    private func folderWentQuiet(_ url: URL) async {
        guard let copy = projects.flatMap(\.copies).first(where: { $0.url.path == url.path }) else { return }
        await capture(copy.id)
        await refresh(copy.id)
    }

    /// Re-reads one copy's dates and sizes and re-ranks its project.
    private func refresh(_ id: ProjectCopy.ID) async {
        guard let project = project(containing: id), let copy = copy(id) else { return }
        let before = revision
        let updated: Project? = await Task.detached {
            guard let folder = try? ProjectScanner().inspect(copy.url) else { return nil }
            var project = project
            for i in project.copies.indices where project.copies[i].id == id {
                project.copies[i].lastEdit = folder.lastEdit
                project.copies[i].fileCount = folder.fileCount
                project.copies[i].byteSize = folder.byteSize
            }
            return Self.markIdentical(project)
        }.value
        guard let updated, revision == before, let i = projects.firstIndex(where: { $0.id == updated.id }) else { return }
        projects[i] = updated
        await persistOrReport()
    }

    // MARK: Lookup

    func project(_ id: Project.ID) -> Project? { projects.first { $0.id == id } }
    func copy(_ id: ProjectCopy.ID) -> ProjectCopy? { projects.lazy.flatMap(\.copies).first { $0.id == id } }
    func project(containing id: ProjectCopy.ID) -> Project? { projects.first { $0.copies.contains { $0.id == id } } }
    /// The copy whose folder is exactly `url`, for badges in the file browser.
    func copy(at url: URL) -> ProjectCopy? { projects.lazy.flatMap(\.copies).first { $0.url.path == url.path } }

    // MARK: History

    /// Automatic snapshot: failures are shown on the copy, not as an alert.
    private func capture(_ id: ProjectCopy.ID) async {
        guard let copy = copy(id) else { return }
        do {
            _ = try await history.take(of: copy.url, copyID: id)
            copyProblems[id] = nil
        } catch { copyProblems[id] = error.localizedDescription }
        await loadSnapshots(id)
    }

    /// Returns false if nothing had changed since the last snapshot. A note is then added to that one instead.
    @discardableResult
    func snapshotNow(_ id: ProjectCopy.ID, note: String? = nil) async -> Bool {
        guard let copy = copy(id) else { return false }
        var saved = false
        await reporting {
            saved = try await self.history.take(of: copy.url, copyID: id, note: note) != nil
            if !saved, let note, let latest = try await self.history.snapshots(for: id).first { try await self.history.setNote(note, for: latest.id) }
            self.copyProblems[id] = nil
        }
        await loadSnapshots(id)
        await refresh(id)
        return saved
    }

    func loadSnapshots(_ id: ProjectCopy.ID) async {
        do { snapshots[id] = try await history.snapshots(for: id) } catch { copyProblems[id] = error.localizedDescription }
    }

    func setNote(_ note: String?, for snapshot: Snapshot) async {
        await reporting { try await self.history.setNote(note, for: snapshot.id) }
        await loadSnapshots(snapshot.copyID)
    }

    /// Recreates the snapshot as a new folder; never overwrites.
    func restore(_ snapshot: Snapshot, into parent: URL, named name: String) async -> URL? {
        var result: URL?
        await reporting { result = try await self.history.restore(snapshot.id, into: parent, named: name) }
        if result != nil { Task { await rescan() } }
        return result
    }

    private func tidyHistory() async {
        do {
            let result = try await history.prune()
            historyNeedsAttention = result.needsAttention
            if result.removedSnapshots > 0 { for id in Array(snapshots.keys) { await loadSnapshots(id) } }
        } catch { problem = error.localizedDescription }
        historyBytes = await history.usage()
    }

    // MARK: Comparing

    /// What `snapshot` changed relative to the one before it. For a first snapshot everything is "added".
    func changes(in snapshot: Snapshot) async throws -> Comparison {
        let list = try await history.snapshots(for: snapshot.copyID)
        let previous = list.firstIndex { $0.id == snapshot.id }.flatMap { $0 + 1 < list.count ? list[$0 + 1] : nil }
        let old = if let previous { try await history.tree(for: previous.id) } else { FileTree(entries: [], resolve: { _ in nil }) }
        let new = try await history.tree(for: snapshot.id)
        return try await Self.compare(old, new)
    }

    func compare(_ old: ProjectCopy, with new: ProjectCopy) async throws -> Comparison {
        try await Self.compare(.folder(old.url), .folder(new.url))
    }

    func compareWithNow(_ snapshot: Snapshot) async throws -> Comparison {
        guard let copy = copy(snapshot.copyID) else { throw FileActionError.notFound(home) }
        let old = try await history.tree(for: snapshot.id)
        return try await Self.compare(old, .folder(copy.url))
    }

    nonisolated private static func compare(_ old: @autoclosure @Sendable () throws -> FileTree, _ new: @autoclosure @Sendable () throws -> FileTree) async throws -> Comparison {
        let old = try old(), new = try new()
        return Comparison(old: old, new: new, changes: try Comparer().compare(old, new))
    }

    /// Nil when the file is binary or too large to show line by line.
    nonisolated func lines(for change: FileChange, in comparison: Comparison) async throws -> [DiffLine]? {
        try Comparer().lineDiff(old: change.kind == .added ? nil : comparison.old.resolve(change.path),
                                new: change.kind == .removed ? nil : comparison.new.resolve(change.path))
    }

    nonisolated func commits(in copy: ProjectCopy, limit: Int = 100) async throws -> [GitCommit] {
        try Comparer().gitLog(copy.url, limit: limit)
    }

    // MARK: Grouping

    /// Pass nil to go back to "newest edit is Current".
    func pin(_ copyID: ProjectCopy.ID?, in projectID: Project.ID) async {
        await regroup { projects in
            guard let i = projects.firstIndex(where: { $0.id == projectID }) else { return }
            projects[i].pinnedCopyID = copyID
        }
    }

    func renameProject(_ id: Project.ID, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        await regroup { projects in
            if let i = projects.firstIndex(where: { $0.id == id }) { projects[i].name = name }
        }
    }

    /// Moves every copy of `other` into `id`.
    func merge(_ other: Project.ID, into id: Project.ID) async {
        guard other != id else { return }
        await regroup { projects in
            guard let from = projects.first(where: { $0.id == other }), let i = projects.firstIndex(where: { $0.id == id }) else { return }
            projects[i].copies += from.copies
            for c in projects[i].copies.indices { projects[i].copies[c].assignedByUser = true }
            projects.removeAll { $0.id == other }
        }
        if selection == .project(other) { selection = .project(id) }
    }

    /// Makes `copyID` a project of its own.
    func split(_ copyID: ProjectCopy.ID) async {
        await regroup { projects in
            guard let i = projects.firstIndex(where: { $0.copies.contains { $0.id == copyID } }), projects[i].copies.count > 1,
                  let c = projects[i].copies.firstIndex(where: { $0.id == copyID }) else { return }
            var copy = projects[i].copies.remove(at: c)
            copy.assignedByUser = true
            for c in projects[i].copies.indices { projects[i].copies[c].assignedByUser = true }
            if projects[i].pinnedCopyID == copyID { projects[i].pinnedCopyID = nil }
            projects.append(Project(name: copy.name, copies: [copy]))
        }
    }

    private func regroup(_ change: (inout [Project]) -> Void) async {
        change(&projects)
        revision += 1
        let current = projects, before = revision
        let marked = await Task.detached { current.map(Self.markIdentical) }.value
        if revision == before { projects = marked }
        await persistOrReport()
    }

    // MARK: File actions. All work on the real folders; nothing is overwritten or permanently deleted.

    func createFolder(in parent: URL, named name: String) async -> URL? { await perform { try $0.createFolder(in: parent, named: name) }?.destination }
    @discardableResult func rename(_ url: URL, to name: String) async -> URL? { await perform { try $0.rename(url, to: name) }?.destination }
    @discardableResult func move(_ url: URL, into parent: URL) async -> URL? { await perform { try $0.move(url, into: parent) }?.destination }
    @discardableResult func duplicate(_ url: URL) async -> URL? { await perform { try $0.duplicate(url) }?.destination }
    /// Ask for confirmation first.
    @discardableResult func archive(_ url: URL) async -> URL? { await perform { try $0.archive(url) }?.destination }
    /// Ask for confirmation first.
    @discardableResult func trash(_ url: URL) async -> Bool { await perform { try $0.trash(url) } != nil }

    func undo(_ op: FileOperation) async {
        await perform { try $0.undo(op) }
    }

    @discardableResult
    private func perform(_ work: @escaping @Sendable (FileActions) throws -> FileOperation) async -> FileOperation? {
        guard !isWorking else { problem = "FMS is still finishing the last action. Try again in a moment."; return nil }
        isWorking = true
        defer { isWorking = false }
        let actions = actions
        do {
            let op = try await Task.detached { try work(actions) }.value
            follow(op)
            try await store?.record(op)
            operations = try await store?.operations(limit: 200) ?? operations
            await persistOrReport()
            startWatching()
            if op.kind == .duplicate || (op.undone && op.kind != .create) { Task { await rescan() } }
            return op
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }

    /// Keeps copies pointing at their folders after an action on them or on a folder above them.
    private func follow(_ op: FileOperation) {
        revision += 1
        let isGone = op.kind == .trash ? !op.undone : op.undone && (op.kind == .duplicate || op.kind == .create)
        let from = isGone ? (op.undone ? nil : op.source.path) : (op.undone ? op.destination.path : op.source.path)
        let to = op.undone ? op.source.path : op.destination.path
        guard let from, op.kind != .create, isGone || op.kind != .duplicate else { return } // the rescan handles the rest
        for p in projects.indices {
            for c in projects[p].copies.indices.reversed() {
                let path = projects[p].copies[c].url.path
                guard path == from || path.hasPrefix(from + "/") else { continue }
                if isGone { projects[p].copies.remove(at: c); continue }
                projects[p].copies[c].url = URL(fileURLWithPath: to + path.dropFirst(from.count), isDirectory: true)
                let isArchived = projects[p].copies[c].url.path.hasPrefix(archiveRoot.path + "/")
                if isArchived { projects[p].copies[c].status = .archived } else if projects[p].copies[c].status == .archived { projects[p].copies[c].status = .older }
            }
            projects[p] = CopyGrouper.classify(projects[p], identical: Set(projects[p].copies.filter { $0.status == .identical }.map(\.id)))
        }
        projects.removeAll { $0.copies.isEmpty }
        if case .project(let id) = selection, project(id) == nil { selection = .files }
        if browsing.path == from || browsing.path.hasPrefix(from + "/") {
            browsing = isGone ? op.source.deletingLastPathComponent() : URL(fileURLWithPath: to + browsing.path.dropFirst(from.count), isDirectory: true)
        }
    }

    func revealInFinder(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    func openInEditor(_ url: URL) {
        guard let path = settings.editorPath else { NSWorkspace.shared.open(url); return }
        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: path), configuration: .init()) { _, error in
            if let message = error?.localizedDescription { Task { @MainActor in self.problem = message } }
        }
    }

    // MARK: Settings and saving

    func update(_ new: AppSettings) async {
        let old = settings
        settings = new
        await reporting { try await self.store?.setSetting("settings", JSONEncoder().encode(new)) }
        if new.limits != old.limits {
            await history.updateLimits(new.limits)
            await tidyHistory()
        }
        if new.quietMinutes != old.quietMinutes, watcher != nil {
            watcher?.stop()
            watcher = nil
            startWatching()
        }
    }

    private func persist() async throws {
        memory = CopyMemory.remember(projects, in: memory)
        try await store?.save(projects)
        try await store?.setSetting("memory", JSONEncoder().encode(memory))
    }

    private func persistOrReport() async { await reporting { try await self.persist() } }

    private func reporting(_ work: () async throws -> Void) async {
        do { try await work() } catch is CancellationError {} catch { problem = error.localizedDescription }
    }
}
