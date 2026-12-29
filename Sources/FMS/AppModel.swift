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
    /// Why FMS couldn't open its own data. `start` can be called again.
    private(set) var startProblem: String?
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
    /// Changed only by tests, to simulate slow or failing disks.
    @ObservationIgnored var actions: FileActions
    private let history: SnapshotStore
    private let identicalMemo = IdenticalMemo()
    private var store: Store?
    private var watcher: FolderWatcher?
    private var memory: [RememberedCopy] = []
    /// Bumped by every change to paths or grouping, so a scan that overlapped one is redone.
    private var revision = 0
    private var rescanWanted = false
    /// Signalled once the running action is finished and recorded.
    @ObservationIgnored private var actionDone: DispatchSemaphore?

    /// `FMS_TEST_HOME` keeps everything (scan, data, archive) inside one throwaway folder.
    init(testHome: URL? = ProcessInfo.processInfo.environment["FMS_TEST_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }) {
        isTest = testHome != nil
        home = testHome ?? FileManager.default.homeDirectoryForCurrentUser
        browsing = home
        archiveRoot = home.appendingPathComponent("FMS Archive", isDirectory: true)
        dataRoot = home.appendingPathComponent("Library/Application Support/FMS", isDirectory: true)
        actions = FileActions(archiveRoot: archiveRoot)
        history = SnapshotStore(root: dataRoot.appendingPathComponent("History"), limits: StorageLimits())
        // ponytail: quitting during a long copy to another disk freezes the app until it's done; use applicationShouldTerminate to show progress.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.actionDone?.wait() }
        }
    }

    // MARK: Starting and scanning

    func start() async {
        guard store == nil else { return }
        do {
            try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let store = try Store(url: dataRoot.appendingPathComponent("fms.sqlite"))
            // Everything is read before anything is kept: `store` stays nil if any of it is damaged, so nothing can be saved over it.
            let savedProjects = try await store.projects(), savedOperations = try await store.operations(limit: 200)
            let savedSettings = try await store.setting("settings").map { try JSONDecoder().decode(AppSettings.self, from: $0) }
            let savedMemory = try await store.setting("memory").map { try JSONDecoder().decode([RememberedCopy].self, from: $0) }
            projects = savedProjects
            operations = savedOperations
            settings = savedSettings ?? settings
            memory = savedMemory ?? []
            self.store = store
            // The app may have been stopped after recording an action but before saving where the copies went.
            for op in operations.reversed() {
                let (from, to) = op.undone ? (op.destination, op.source) : (op.source, op.destination)
                if let item = op.item, let now = ItemIdentity(to), item.matches(now), ItemIdentity(from) == nil { follow(op) }
            }
            await history.updateLimits(settings.limits)
            isReady = true
            if startProblem != nil { startProblem = nil; problem = nil }
        } catch {
            startProblem = error.localizedDescription
            problem = startProblem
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
                // Mid-action a folder may be in neither place, or in both.
                while isWorking { try await Task.sleep(for: .milliseconds(50)) }
                foundSoFar = 0
                let before = revision
                var found = try await ProjectScanner().discover(in: home) { n in Task { @MainActor in self.foundSoFar = n } }
                found += await missed(by: found)
                let saved = await savedFiles(competingWith: found)
                var existing = projects
                let memory = memory, archive = archiveRoot.path + "/"
                // An archived copy deleted in Finder is dropped too; `memory` reconnects it if it comes back.
                for p in existing.indices { existing[p].copies.removeAll { $0.status == .archived && Self.isGone($0.url) } }
                let (grouped, matched) = await Task.detached { [existing, found] in
                    let known = CopyMemory.reconcile(existing, memory: memory, found: found, saved: saved)
                    let grouped = CopyGrouper.group(found, existing: known.projects).map { project in
                        var project = project
                        // Copies are also moved in and out of the archive in Finder.
                        for c in project.copies.indices {
                            let copy = project.copies[c]
                            project.copies[c].status = copy.url.path.hasPrefix(archive) ? .archived : copy.status == .archived ? .older : copy.status
                        }
                        return self.markIdentical(project)
                    }
                    return (grouped, known.memory)
                }.value
                if revision != before || isWorking { rescanWanted = true; continue }
                projects = grouped
                self.memory = matched
                revision += 1
                try await persist()
                startWatching()
                for copy in projects.flatMap(\.copies) where hasAutomaticHistory(copy) { await capture(copy.id) }
            } while rescanWanted
        } catch {
            problem = error.localizedDescription
            return
        }
        await tidyHistory()
    }

    /// Known copies the scan can't see but that still exist: on another disk, no longer recognisable
    /// as a project by themselves, or in a folder the app may not read right now.
    private func missed(by found: [DiscoveredFolder]) async -> [DiscoveredFolder] {
        let seen = Set(found.map(\.url.path)), tracked = Set(projects.flatMap(\.copies).map(\.id)), memory = memory
        return await Task.detached {
            memory.filter { record in
                guard !seen.contains(record.copy.url.path) else { return false }
                if let now = ItemIdentity(record.copy.url) { return record.identity.matches(now) }
                return tracked.contains(record.copy.id) && !Self.isGone(record.copy.url)
            }.map { record in
                let copy = record.copy
                return (try? ProjectScanner().inspect(copy.url)) ?? DiscoveredFolder(
                    url: copy.url, lastEdit: copy.lastEdit, fileCount: copy.fileCount, byteSize: copy.byteSize, gitRootCommit: nil, fingerprint: [])
            }
        }.value
    }

    /// Newest saved files of copies whose path now holds a different folder. Unreadable history counts as "doesn't fit".
    private func savedFiles(competingWith found: [DiscoveredFolder]) async -> [UUID: Set<String>] {
        let paths = Set(found.map(\.url.path))
        var result: [UUID: Set<String>] = [:]
        for record in memory where paths.contains(record.copy.url.path) && ItemIdentity(record.copy.url).map(record.identity.matches) == false {
            do {
                guard let latest = try await history.snapshots(for: record.copy.id).first else { continue }
                result[record.copy.id] = Set(try await history.tree(for: latest.id).entries.map { "\($0.path)|\($0.size)" })
            } catch { result[record.copy.id] = [] }
        }
        return result
    }

    /// False if it merely can't be examined, for example without Full Disk Access.
    nonisolated private static func isGone(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    /// True if the copy's folder was moved, deleted or swapped outside the app since the last scan.
    private func isReplaced(_ copy: ProjectCopy) -> Bool {
        guard let now = ItemIdentity(copy.url) else { return Self.isGone(copy.url) }
        return memory.first { $0.copy.id == copy.id }.map { !$0.identity.matches(now) } ?? false
    }

    private func hasAutomaticHistory(_ copy: ProjectCopy) -> Bool {
        copy.status != .archived && copy.url.path.hasPrefix(home.path + "/")
    }

    nonisolated private func markIdentical(_ project: Project) -> Project {
        let project = CopyGrouper.classify(project, identical: [])
        guard let current = project.copies.first(where: { $0.status == .current }), project.copies.count > 1,
              let tree = try? FileTree.folder(current.url) else { return project }
        // An unreadable copy just isn't called identical.
        let same = project.copies.filter { copy in
            copy.status == .older && ((try? Comparer().areIdentical(tree, .folder(copy.url), memo: identicalMemo, id: copy.id)) ?? false)
        }
        return CopyGrouper.classify(project, identical: Set(same.map(\.id)))
    }

    private static func reclassify(_ project: Project) -> Project {
        CopyGrouper.classify(project, identical: Set(project.copies.filter { $0.status == .identical }.map(\.id)))
    }

    private func startWatching() {
        if watcher == nil {
            watcher = FolderWatcher(quietPeriod: Double(settings.quietMinutes) * 60) { url in
                Task { @MainActor [weak self] in await self?.folderWentQuiet(url) }
            }
        }
        watcher?.watch(projects.flatMap(\.copies).filter(hasAutomaticHistory).map(\.url))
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
            guard let folder = try? ProjectScanner().inspect(copy.url, git: false) else { return nil }
            var project = project
            for i in project.copies.indices where project.copies[i].id == id {
                project.copies[i].lastEdit = folder.lastEdit
                project.copies[i].fileCount = folder.fileCount
                project.copies[i].byteSize = folder.byteSize
            }
            return self.markIdentical(project)
        }.value
        guard let updated else { return }
        guard revision == before, let i = projects.firstIndex(where: { $0.id == updated.id }) else { return await refresh(id) }
        projects[i] = updated
        revision += 1
        await persistOrReport()
    }

    // MARK: Lookup

    func project(_ id: Project.ID) -> Project? { projects.first { $0.id == id } }
    func copy(_ id: ProjectCopy.ID) -> ProjectCopy? { projects.lazy.flatMap(\.copies).first { $0.id == id } }
    func project(containing id: ProjectCopy.ID) -> Project? { projects.first { $0.copies.contains { $0.id == id } } }
    /// The copy whose folder is exactly `url`, for badges in the file browser.
    func copy(at url: URL) -> ProjectCopy? {
        let path = url.path // worked out once: this runs for every visible row
        return projects.lazy.flatMap(\.copies).first { $0.url.path == path }
    }

    // MARK: History

    /// Automatic snapshot: failures are shown on the copy, not as an alert.
    private func capture(_ id: ProjectCopy.ID) async {
        guard let copy = copy(id) else { return }
        // Saving now would put another folder's files into this copy's history. The scan sorts it out and saves.
        guard !isReplaced(copy) else { return await rescan() }
        do {
            _ = try await history.take(of: copy.url, copyID: id)
            copyProblems[id] = nil
        } catch { copyProblems[id] = error.localizedDescription }
        await loadSnapshots(id)
    }

    /// Returns false if nothing had changed since the last snapshot. A note is then added to that one instead.
    @discardableResult
    func snapshotNow(_ id: ProjectCopy.ID, note: String? = nil) async -> Bool {
        if let known = copy(id), isReplaced(known) { await rescan() }
        guard let copy = copy(id), !isReplaced(copy) else { problem = SnapshotError.folderChanged(copy(id)?.name ?? "This copy").localizedDescription; return false }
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
            historyBytes = result.usedBytes
            if result.removedSnapshots > 0 { for id in Array(snapshots.keys) { await loadSnapshots(id) } }
        } catch {
            problem = error.localizedDescription
            historyBytes = await history.usage()
        }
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
        // The statuses must be right even if a scan or action overtakes the slower check below.
        projects = projects.map(Self.reclassify)
        revision += 1
        let current = projects, before = revision
        let marked = await Task.detached { current.map(self.markIdentical) }.value
        if revision == before { projects = marked }
        await persistOrReport()
    }

    // MARK: File actions. All work on the real folders; nothing is overwritten or permanently deleted.

    func createFolder(in parent: URL, named name: String) async -> URL? { await perform { try $0.createFolder(in: parent, named: name) }?.destination }
    @discardableResult func rename(_ url: URL, to name: String) async -> URL? { await perform(on: url) { try $0.rename(url, to: name) }?.destination }
    @discardableResult func move(_ url: URL, into parent: URL) async -> URL? { await perform(on: url) { try $0.move(url, into: parent) }?.destination }
    @discardableResult func duplicate(_ url: URL) async -> URL? { await perform(on: url) { try $0.duplicate(url) }?.destination }
    /// Ask for confirmation first.
    @discardableResult func archive(_ url: URL) async -> URL? { await perform(on: url) { try $0.archive(url) }?.destination }
    /// Ask for confirmation first.
    @discardableResult func trash(_ url: URL) async -> Bool { await perform(on: url) { try $0.trash(url) } != nil }

    func undo(_ op: FileOperation) async {
        await perform { try $0.undo(op) }
    }

    @discardableResult
    private func perform(on url: URL? = nil, _ work: @escaping @Sendable (FileActions) throws -> FileOperation) async -> FileOperation? {
        guard !isWorking else { problem = "FMS is still finishing the last action. Try again in a moment."; return nil }
        guard let store else { problem = "FMS couldn't open its saved data, so it couldn't keep track of this action. Nothing was changed."; return nil }
        if let url, let copy = copy(at: url), !Self.isGone(url), isReplaced(copy) {
            problem = "\u{201C}\(copy.name)\u{201D} was replaced by a different folder outside FMS. Nothing was changed. Check it and try again."
            Task { await rescan() }
            return nil
        }
        isWorking = true
        let done = DispatchSemaphore(value: 0)
        actionDone = done
        defer { isWorking = false; actionDone = nil }
        let actions = actions
        do {
            let (op, unsaved) = try await Task.detached {
                defer { done.signal() }
                let op = try work(actions)
                do { try await store.record(op); return (op, nil as String?) } catch { return (op, error.localizedDescription) }
            }.value
            follow(op)
            operations.removeAll { $0.id == op.id }
            operations.append(op)
            operations.sort { $0.date > $1.date }
            await persistOrReport()
            if let unsaved { problem = "The action is done, but FMS couldn't save a record of it, so it can only be undone until you quit. \(unsaved)" }
            startWatching()
            // The last case: reached through a link, so the paths didn't match.
            if op.kind == .duplicate || (op.undone && op.kind != .create) || projects.flatMap(\.copies).contains(where: { Self.isGone($0.url) }) { Task { await rescan() } }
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
        if !isGone {
            // Between disks the folder is a new one. Otherwise its identity stays, even if this wasn't the folder we knew.
            func device(_ path: String) -> dev_t? { var st = stat(); return stat(path, &st) == 0 ? st.st_dev : nil }
            let crossed = device((from as NSString).deletingLastPathComponent) != device((to as NSString).deletingLastPathComponent)
            for i in memory.indices where memory[i].copy.url.path == from || memory[i].copy.url.path.hasPrefix(from + "/") {
                memory[i].copy.url = URL(fileURLWithPath: to + memory[i].copy.url.path.dropFirst(from.count), isDirectory: true)
                if crossed, let identity = ItemIdentity(memory[i].copy.url) { memory[i].identity = identity }
            }
        }
        for p in projects.indices {
            for c in projects[p].copies.indices.reversed() {
                let path = projects[p].copies[c].url.path
                guard path == from || path.hasPrefix(from + "/") else { continue }
                if isGone { projects[p].copies.remove(at: c); continue }
                projects[p].copies[c].url = URL(fileURLWithPath: to + path.dropFirst(from.count), isDirectory: true)
                let isArchived = projects[p].copies[c].url.path.hasPrefix(archiveRoot.path + "/")
                if isArchived { projects[p].copies[c].status = .archived } else if projects[p].copies[c].status == .archived { projects[p].copies[c].status = .older }
            }
            projects[p] = Self.reclassify(projects[p])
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
        guard store != nil else { problem = "FMS couldn't open its saved data, so your settings weren't changed."; return }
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
