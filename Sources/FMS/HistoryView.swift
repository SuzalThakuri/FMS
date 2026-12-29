import FMSCore
import SwiftUI

struct HistoryView: View {
    let project: Project
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copyID: ProjectCopy.ID?
    @State private var selection: Snapshot.ID?
    @State private var showsCommits = false
    @State private var hasGit = false
    @State private var isBusy = false
    @State private var restored: URL?

    var body: some View {
        if let copy = project.copies.first(where: { $0.id == copyID }) ?? project.copies.first(where: { $0.status == .current }) ?? project.copies.first {
            VStack(spacing: 0) {
                bar(copy)
                Divider()
                if hasGit, showsCommits { HistoryCommits(copy: copy) } else { snapshots(copy) }
            }
            .animation(reduceMotion ? nil : .snappy, value: restored)
            .task(id: copy) {
                if copyID == nil { copyID = copy.id } // a background scan mustn't switch what is being read
                hasGit = FileManager.default.fileExists(atPath: copy.url.appendingPathComponent(".git").path)
                await model.loadSnapshots(copy.id)
                // Pin the choice, so a new automatic snapshot doesn't replace what is being read.
                let list = model.snapshots[copy.id] ?? []
                if !Task.isCancelled, !list.contains(where: { $0.id == selection }) { selection = list.first?.id }
            }
        }
    }

    @ViewBuilder private func bar(_ copy: ProjectCopy) -> some View {
        VStack(alignment: .leading, spacing: Theme.gap) {
            HStack(spacing: Theme.gap) {
                Picker("History of", selection: Binding(get: { copy.id }, set: { copyID = $0 })) {
                    ForEach(project.copies) { Text("\(historyCopyLabel($0, among: project.copies)) (\($0.status.title))").tag($0.id) }
                }
                .frame(maxWidth: 360).help(copy.url.path)
                Spacer()
                if hasGit {
                    Picker("Show", selection: $showsCommits) {
                        Text("Snapshots").tag(false)
                        Text("Git commits").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
            }
            if isBusy { HStack { ProgressView().controlSize(.small); Text("Working…") } }
            if let restored {
                HStack {
                    Label("Restored as “\(restored.lastPathComponent)”", systemImage: "checkmark.circle.fill").lineLimit(1).truncationMode(.middle).help(restored.path)
                    Button("Show in Finder") { model.revealInFinder(restored) }
                    Spacer()
                    Button("Dismiss", systemImage: "xmark") { self.restored = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            if let problem = model.copyProblems[copy.id], model.snapshots[copy.id] != nil {
                Label("The last snapshot didn't work. \(problem)", systemImage: "exclamationmark.triangle").font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Theme.padding).padding(.vertical, Theme.gap)
    }

    @ViewBuilder private func snapshots(_ copy: ProjectCopy) -> some View {
        let list = model.snapshots[copy.id]
        if let list, let selected = list.first(where: { $0.id == selection }) ?? list.first {
            HSplitView {
                timeline(list, selected).frame(minWidth: 200, idealWidth: 250, maxWidth: 340)
                HistoryDetail(snapshot: selected, isOldest: selected.id == list.last?.id, copy: copy, isBusy: isBusy) { parent, name in
                    isBusy = true
                    restored = nil
                    Task {
                        restored = await model.restore(selected, into: parent, named: name)
                        isBusy = false
                    }
                }
                .id(selected.id)
                .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if list != nil {
            ContentUnavailableView {
                Label("No snapshots yet", systemImage: "clock.arrow.circlepath")
            } description: {
                Text(copy.status == .archived ? "This copy was archived before FMS saved any history for it."
                    : "A snapshot remembers how this folder looks. FMS saves one by itself after you stop editing for \(historyCount(model.settings.quietMinutes, "minute")).")
            } actions: {
                if copy.status != .archived {
                    Button("Save snapshot now") {
                        isBusy = true
                        Task { await model.snapshotNow(copy.id); isBusy = false }
                    }
                    .buttonStyle(.borderedProminent).disabled(isBusy || model.isWorking)
                }
            }
            .frame(maxHeight: .infinity)
        } else if let problem = model.copyProblems[copy.id] {
            ContentUnavailableView {
                Label("Couldn't open this history", systemImage: "exclamationmark.triangle")
            } description: { Text(problem) } actions: { Button("Try again") { Task { await model.loadSnapshots(copy.id) } } }
            .frame(maxHeight: .infinity)
        } else {
            HistoryWaiting(text: "Opening history…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func timeline(_ list: [Snapshot], _ selected: Snapshot) -> some View {
        List(selection: Binding(get: { selected.id }, set: { if let id = $0 { selection = id } })) {
            ForEach(historyDays(list)) { day in
                Section(historyDayTitle(day.id)) {
                    ForEach(day.snapshots) { snapshot in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snapshot.date, format: .dateTime.hour().minute()).fontWeight(.medium).monospacedDigit()
                            if let note = snapshot.note { Label(note, systemImage: "text.bubble").lineLimit(2).help(note) }
                            Text(historySummary(snapshot, isOldest: snapshot.id == list.last?.id)).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .accessibilityLabel("Snapshots, newest first")
    }
}

private struct HistoryDetail: View {
    let snapshot: Snapshot
    let isOldest: Bool
    let copy: ProjectCopy
    let isBusy: Bool
    let restore: (URL, String) -> Void
    @Environment(AppModel.self) private var model
    @State private var comparesWithNow = false
    @State private var refresh = 0
    @State private var isRestoring = false
    @State private var isEditingNote = false
    @State private var note = ""

    /// The oldest snapshot has nothing before it, so only the changes since then mean anything.
    private var withNow: Bool { isOldest || comparesWithNow }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.gap) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(historyDayTitle(snapshot.date)), \(snapshot.date.formatted(date: .omitted, time: .shortened))").font(.title2.weight(.semibold))
                    if let note = snapshot.note { Label(note, systemImage: "text.bubble").lineLimit(3).help(note) }
                    if isOldest { Text("\(historySummary(snapshot, isOldest: true)). Everything that changed since then is below.").foregroundStyle(.secondary) }
                }
                ViewThatFits(in: .horizontal) {
                    HStack { modes; Spacer(); actions }
                    HStack {
                        modes
                        Menu("More", systemImage: "ellipsis.circle") { actions.labelStyle(.titleOnly) }.labelStyle(.iconOnly).fixedSize()
                    }
                }
            }
            .padding(.horizontal, Theme.padding).padding(.vertical, Theme.gap)
            Divider()
            HistoryLoader(key: "\(withNow) \(refresh) \(copy.url.path)", waiting: "Comparing files…") {
                if withNow { try await model.compareWithNow(snapshot) } else { try await model.changes(in: snapshot) }
            } content: { result in
                if result.changes.isEmpty {
                    ContentUnavailableView("No differences", systemImage: "equal.circle",
                                           description: Text(withNow ? "The folder still looks exactly like this snapshot." : "This snapshot matches the one before it."))
                } else {
                    HistoryChangesView(comparison: result,
                                       context: withNow ? "Since this snapshot, up to how “\(copy.name)” is now" : "In this snapshot, compared with the one before it",
                                       oldName: withNow ? "this snapshot" : "the snapshot before", newName: withNow ? "the folder now" : "this snapshot")
                }
            }
        }
        .sheet(isPresented: $isRestoring) {
            HistoryRestoreSheet(snapshot: snapshot, copyName: copy.name,
                                parent: copy.status == .archived ? model.home : copy.url.deletingLastPathComponent(), restore: restore)
        }
        .alert("Note for this snapshot", isPresented: $isEditingNote) {
            TextField("Such as “Before the redesign”", text: $note)
            Button("Save") { Task { await model.setNote(note, for: snapshot) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Snapshots with a note are kept, even when old ones are deleted to save space.") }
    }

    @ViewBuilder private var modes: some View {
        if !isOldest {
            Picker("Show", selection: $comparesWithNow) {
                Text("What changed").tag(false)
                Text("Compare with now").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
    }

    @ViewBuilder private var actions: some View {
        if withNow {
            Button("Compare again", systemImage: "arrow.clockwise") { refresh += 1 }.labelStyle(.iconOnly).help("Compare again")
        }
        Button(snapshot.note == nil ? "Add note…" : "Edit note…") { note = snapshot.note ?? ""; isEditingNote = true }
        Button("Restore as new folder…") { isRestoring = true }.disabled(isBusy || model.isWorking)
    }
}

private struct HistoryCommits: View {
    let copy: ProjectCopy
    @Environment(AppModel.self) private var model
    private static let limit = 100

    var body: some View {
        HistoryLoader(key: copy.url, waiting: "Reading git commits…") { try await model.commits(in: copy, limit: Self.limit) } content: { commits in
            if commits.isEmpty {
                ContentUnavailableView("No git commits yet", systemImage: "point.3.connected.trianglepath.dotted", description: Text("This folder is set up for git, but nothing has been committed."))
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Commits you made with git\(commits.count == Self.limit ? " (latest \(Self.limit))" : ""). They're separate from FMS snapshots and shown here to read only.")
                        .font(.callout).foregroundStyle(.secondary).padding(Theme.padding)
                    List(commits, id: \.hash) { commit in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(commit.subject).lineLimit(2).help(commit.subject)
                            Text("\(commit.date.formatted(date: .abbreviated, time: .shortened)), \(commit.author), \(String(commit.hash.prefix(7)))")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .padding(.vertical, 3)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}
