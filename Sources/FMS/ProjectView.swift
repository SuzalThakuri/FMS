import FMSCore
import SwiftUI

struct ProjectView: View {
    let projectID: Project.ID
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tab = Tab.copies
    @State private var now = Date()
    /// Paths, not IDs, so a copy renamed or moved in the app isn't called missing.
    @State private var missing: Set<String> = []
    @State private var visits = 0
    @State private var prompt: Prompt?
    @State private var isPrompting = false
    /// A note or a new name, asked for in a sheet that starts in its text field.
    @State private var typing: Prompt?
    @State private var leaving: ProjectCopy?
    @State private var isChoosingFolder = false
    @State private var busy: String?
    @State private var notice: Notice?

    private enum Tab: String, CaseIterable { case copies, history, compare }
    private struct Notice: Equatable { var text: String; var url: URL? }
    fileprivate struct Prompt: Identifiable {
        enum Kind { case note, rename, archive, trash }
        var kind: Kind
        var copy: ProjectCopy
        var id: ProjectCopy.ID { copy.id }
    }

    var body: some View {
        if let project = model.project(projectID) {
            VStack(spacing: 0) {
                header(project)
                Divider()
                switch tab {
                case .copies: copies(project)
                case .history: HistoryView(project: project).frame(maxWidth: .infinity, maxHeight: .infinity)
                case .compare: CompareView(project: project).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(project.name)
            .task(id: project.copies.map(\.url.path) + ["\(visits)"]) {
                let paths = project.copies.map(\.url.path)
                repeat {
                    let gone = await Self.missing(paths)
                    if Task.isCancelled { return }
                    missing = gone
                    now = Date()
                } while (try? await Task.sleep(for: .seconds(30))) != nil
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in visits += 1 }
            .alert(promptTitle, isPresented: $isPrompting, presenting: prompt, actions: promptActions) { promptMessage($0, project) }
            .sheet(item: $typing) { typingSheet($0) }
            .fileImporter(isPresented: $isChoosingFolder, allowedContentTypes: [.folder]) { result in
                guard case .success(let parent) = result, let copy = leaving else { return }
                run("Moving “\(copy.name)”…") {
                    await model.move(copy.url, into: parent).map { Notice(text: "Moved “\($0.lastPathComponent)” to “\(parent.lastPathComponent)”", url: $0) }
                }
            }
            .fileDialogDefaultDirectory(model.home)
            .fileDialogMessage("Choose the folder to move “\(leaving?.name ?? "")” into.")
            .fileDialogConfirmationLabel("Move Here")
        } else {
            ContentUnavailableView("This project is no longer here", systemImage: "folder.badge.questionmark",
                                   description: Text("Its folders were moved, deleted or added to another project. Choose a project in the sidebar."))
                .navigationTitle("Project")
        }
    }

    nonisolated private static func missing(_ paths: [String]) async -> Set<String> {
        Set(paths.filter { !FileManager.default.fileExists(atPath: $0) })
    }

    private func header(_ project: Project) -> some View {
        HStack(spacing: Theme.padding) {
            VStack(alignment: .leading, spacing: 4) {
                Text(project.name).font(.title.weight(.bold)).lineLimit(1).truncationMode(.middle).help(project.name).accessibilityAddTraits(.isHeader)
                Text(projectSummary(project, missing: missing, now: now)).font(.title3).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Picker("Show", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue.capitalized) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        .padding(Theme.padding)
    }

    // MARK: Copies

    private func copies(_ project: Project) -> some View {
        let recent = project.copies.sorted { ($0.lastEdit ?? .distantPast) > ($1.lastEdit ?? .distantPast) }
        let others = recent.filter { $0.status == .older || $0.status == .identical }
        return VStack(spacing: 0) {
            status
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.padding) {
                    if let current = project.copies.first(where: { $0.status == .current }) {
                        card(current, project)
                        if project.copies.count == 1 {
                            Text("FMS has found no other copies of this project. If you make one, it will appear here.").font(.callout).foregroundStyle(.quiet)
                        }
                    }
                    grid("Other copies", others, project, note: projectCopiesNote(others, in: project))
                    grid("Archived", recent.filter { $0.status == .archived }, project,
                         note: "Put away in \((model.archiveRoot.path as NSString).abbreviatingWithTildeInPath). Nothing in them was deleted, and you can move them out again.")
                }
                .padding(Theme.padding)
                .animation(reduceMotion ? nil : .snappy, value: project)
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: notice)
    }

    @ViewBuilder private var status: some View {
        if busy != nil || notice != nil {
            HStack {
                if let busy {
                    ProgressView().controlSize(.small)
                    Text(busy).lineLimit(1).truncationMode(.middle)
                } else if let notice {
                    Label(notice.text, systemImage: "checkmark.circle.fill").lineLimit(2).truncationMode(.middle).help(notice.url?.path ?? notice.text)
                    if let url = notice.url { Button("Show in Finder") { model.revealInFinder(url) } }
                    Spacer()
                    Button("Dismiss", systemImage: "xmark") { self.notice = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.padding).padding(.vertical, Theme.gap)
            Divider()
        }
    }

    @ViewBuilder private func grid(_ title: String, _ copies: [ProjectCopy], _ project: Project, note: String) -> some View {
        if !copies.isEmpty {
            VStack(alignment: .leading, spacing: Theme.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(title) (\(copies.count.formatted()))").font(.headline).accessibilityAddTraits(.isHeader)
                    if !note.isEmpty { Text(note).font(.callout).foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true) }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: Theme.gap, alignment: .top)], spacing: Theme.gap) {
                    ForEach(copies) { card($0, project) }
                }
            }
        }
    }

    private func card(_ copy: ProjectCopy, _ project: Project) -> some View {
        ProjectCard(copy: copy, project: project, missing: missing, now: now, isBusy: busy != nil || model.isWorking) { kind in
            let new = Prompt(kind: kind, copy: copy)
            if kind == .note || kind == .rename { typing = new } else { prompt = new; isPrompting = true }
        } duplicate: {
            run("Duplicating “\(copy.name)”…") {
                await model.duplicate(copy.url).map { Notice(text: "Made “\($0.lastPathComponent)”. It appears here after a short scan.", url: $0) }
            }
        } split: {
            run("Splitting…") {
                await model.split(copy.id)
                return Notice(text: "“\(copy.name)” is now a project of its own, listed in the sidebar.")
            }
        } moveOut: {
            leaving = copy
            isChoosingFolder = true
        }
    }

    /// Shows progress, then the result. Failures return nil and are shown by the model's alert.
    private func run(_ title: String, _ work: @escaping @MainActor () async -> Notice?) {
        busy = title
        notice = nil
        Task {
            notice = await work()
            busy = nil
            if let notice { AccessibilityNotification.Announcement(notice.text).post() }
        }
    }

    // MARK: Questions

    private var promptTitle: String {
        guard let prompt else { return "" }
        return switch prompt.kind {
        case .note, .rename: ""
        case .archive: "Archive “\(prompt.copy.name)”?"
        case .trash: "Move “\(prompt.copy.name)” to the Trash?"
        }
    }

    @ViewBuilder private func promptActions(_ prompt: Prompt) -> some View {
        let copy = prompt.copy
        switch prompt.kind {
        case .note, .rename: EmptyView()
        case .archive:
            Button("Archive") {
                run("Archiving “\(copy.name)”…") { await model.archive(copy.url).map { Notice(text: "Archived “\(copy.name)”", url: $0) } }
            }
        case .trash:
            Button("Move to Trash", role: .destructive) {
                run("Moving “\(copy.name)” to the Trash…") { await model.trash(copy.url) ? Notice(text: "Moved “\(copy.name)” to the Trash") : nil }
            }
        }
        Button("Cancel", role: .cancel) {}
    }

    private func promptMessage(_ prompt: Prompt, _ project: Project) -> Text {
        switch prompt.kind {
        case .note, .rename: Text("")
        case .archive: Text(projectRemovalText(prompt.copy, in: project, archive: model.archiveRoot))
        case .trash: Text(projectRemovalText(prompt.copy, in: project, archive: nil))
        }
    }

    @ViewBuilder private func typingSheet(_ prompt: Prompt) -> some View {
        let copy = prompt.copy
        if prompt.kind == .rename {
            FileBrowserNameSheet(title: "Rename “\(copy.name)”", message: "This renames the real folder on your Mac. Its history stays with it.", action: "Rename", name: copy.name) { name in
                run("Renaming “\(copy.name)”…") { await model.rename(copy.url, to: name).map { Notice(text: "Renamed to “\($0.lastPathComponent)”") } }
            }
        } else {
            let old = model.snapshots[copy.id]?.first?.note.map { ", replacing “\($0)”" } ?? ""
            FileBrowserNameSheet(title: "Save a snapshot of “\(copy.name)”",
                                 message: "A snapshot remembers how the folder looks now. If nothing changed since the last one, your note is added to that one\(old).",
                                 action: "Save Snapshot", mustChange: false, field: "Note (optional)", canBeEmpty: true, name: "") { save(copy, note: $0) }
        }
    }

    private func save(_ copy: ProjectCopy, note: String) {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        run("Saving a snapshot of “\(copy.name)”…") {
            if await model.snapshotNow(copy.id, note: note.isEmpty ? nil : note) { return Notice(text: "Saved a snapshot of “\(copy.name)”") }
            guard model.problem == nil else { return nil }
            return Notice(text: "Nothing has changed since the last snapshot\(note.isEmpty ? "" : ", so your note was added to that one").")
        }
    }
}

private struct ProjectCard: View {
    let copy: ProjectCopy
    let project: Project
    let missing: Set<String>
    let now: Date
    let isBusy: Bool
    let ask: (ProjectView.Prompt.Kind) -> Void
    let duplicate: () -> Void
    let split: () -> Void
    let moveOut: () -> Void
    @Environment(AppModel.self) private var model

    private var isCurrent: Bool { copy.status == .current }
    private var isMissing: Bool { missing.contains(copy.url.path) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.gap) {
            HStack {
                StatusBadge(status: copy.status, isNewer: projectIsNewer(copy, in: project))
                Spacer()
                if !isMissing {
                    Menu("More actions for \(copy.name)", systemImage: "ellipsis.circle") { actions }
                        .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("More actions")
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(copy.name).font(isCurrent ? .largeTitle.weight(.bold) : .title3.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(copy.name)
                Text((copy.url.path as NSString).abbreviatingWithTildeInPath)
                    .font(.callout).foregroundStyle(.quiet).lineLimit(1).truncationMode(.middle).help(copy.url.path)
            }
            if isCurrent, !isMissing, let reason = projectReason(project) { Text(reason).fixedSize(horizontal: false, vertical: true) }
            if isCurrent, let newer = projectNewerThanPinned(project, missing: missing) { newerNotice(newer) }
            if isMissing { missingNotice }
            facts
            if !isMissing { main }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .overlay {
            if isCurrent, !isMissing { RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(copy.status.color.opacity(0.7), lineWidth: 2) }
        }
        .contextMenu { if !isMissing { actions } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(copy.name), \(projectStatusTitle(copy, in: project))")
        .task(id: copy.id) { await model.loadSnapshots(copy.id) }
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(copy.lastEdit.map { "Last edited \(projectAgo($0, now: now))" } ?? "No edits found", systemImage: "pencil")
                .help(copy.lastEdit?.formatted(date: .long, time: .shortened) ?? "No edits found")
            Label("\(historyCount(copy.fileCount, "file")), \(formatted(bytes: copy.byteSize))", systemImage: "doc.on.doc")
                .help("Not counting downloaded packages, build output and git data")
            if model.snapshots[copy.id] != nil || model.copyProblems[copy.id] == nil {
                Label(projectSnapshotText(model.snapshots[copy.id], now: now), systemImage: "clock.arrow.circlepath")
            }
            if let note = model.snapshots[copy.id]?.first?.note { Label(note, systemImage: "text.bubble").lineLimit(2).help(note) }
            if !isMissing, let problem = model.copyProblems[copy.id] {
                Label("\(model.snapshots[copy.id] == nil ? "Couldn't open this history." : "The last snapshot didn't work.") \(problem)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.primary)
            }
        }
        .font(.callout).foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true)
    }

    private func newerNotice(_ newer: ProjectCopy) -> some View {
        let name = historyCopyLabel(newer, among: project.copies)
        return VStack(alignment: .leading, spacing: 8) {
            Label("“\(name)” has a newer edit, \(projectAgo(newer.lastEdit ?? now, now: now)).", systemImage: "exclamationmark.circle")
                .fixedSize(horizontal: false, vertical: true)
            Button("Make “\(newer.name)” Current") { Task { await model.pin(newer.id, in: project.id) } }
                .lineLimit(1).truncationMode(.middle).disabled(isBusy).help(newer.url.path)
        }
        .padding(Theme.gap).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.orange.opacity(0.12), in: .rect(cornerRadius: 8))
    }

    private var missingNotice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("FMS can't find this folder. It may have been renamed, moved or deleted, or its disk isn't connected.", systemImage: "questionmark.folder")
                .fixedSize(horizontal: false, vertical: true)
            Button(model.isScanning ? "Looking…" : "Look for It Again") { Task { await model.rescan() } }.disabled(model.isScanning || isBusy)
        }
    }

    @ViewBuilder private var main: some View {
        if copy.status == .archived {
            Button("Move Out of Archive…", action: moveOut).disabled(isBusy)
        } else {
            let open = Button(model.settings.openTitle) { model.openInEditor(copy.url) }
                .disabled(isBusy)
                .help(model.settings.editorPath == nil ? "Opens the folder in Finder until you choose an editor in Settings" : "Opens the folder in your editor")
            if isCurrent { open.buttonStyle(.borderedProminent).controlSize(.large) } else { open }
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Show in Finder") { model.revealInFinder(copy.url) }
        if copy.status == .archived {
            Button("Move Out of Archive…", action: moveOut).disabled(isBusy)
        } else {
            Group {
                Button("Save Snapshot Now…") { ask(.note) }
                if !isCurrent {
                    Button("Make This the Current Copy") { Task { await model.pin(copy.id, in: project.id) } }
                } else if project.pinnedCopyID == copy.id {
                    Button("Go Back to Automatic") { Task { await model.pin(nil, in: project.id) } }
                }
                Divider()
                Button("Rename…") { ask(.rename) }
                Button("Duplicate", action: duplicate)
                if project.copies.count > 1 { Button("Split into Its Own Project", action: split) }
                Divider()
                Button("Archive…") { ask(.archive) }
                Button("Move to Trash…", role: .destructive) { ask(.trash) }
            }
            .disabled(isBusy)
        }
    }
}
