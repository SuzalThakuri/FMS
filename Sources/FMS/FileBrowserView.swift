import FMSCore
import SwiftUI

struct FileBrowserView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("showHiddenFiles") private var showHidden = false
    @State private var trail = FileBrowserTrail()
    @State private var places: [FileBrowserListing.Place] = []
    @State private var contents = Contents()
    @State private var rows = FileBrowserRows()
    @State private var failure: Failure?
    @State private var reloads = 0
    @State private var sort = [FileBrowserSort()]
    @State private var filter = ""
    @State private var selection: Set<FileBrowserItem.ID> = []
    @State private var naming: Naming?
    @State private var confirming: Confirmation?
    @FocusState private var isFiltering: Bool

    private struct Contents { var folder: String?; var items: [FileBrowserItem] = []; var version = 0 }
    private struct Failure { var folder: String; var error: NSError }
    private struct ReadKey: Hashable { var folder: String; var reloads: Int }
    private struct ArrangeKey: Hashable { var version: Int; var showHidden: Bool; var filter: String; var sort: FileBrowserSort }
    private enum Naming: Identifiable {
        case newFolder, rename(FileBrowserItem)
        var id: String { if case .rename(let item) = self { item.id } else { "" } }
    }
    private struct Confirmation { var items: [FileBrowserItem]; var isTrash: Bool }

    private var folder: URL { model.browsing }
    private var selected: [FileBrowserItem] { items(selection) }
    private var title: String { folder.path == "/" ? "This Mac" : folder.lastPathComponent }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .navigationTitle(title)
        .toolbar { toolbar }
        .background { shortcuts }
        .onChange(of: folder, initial: true) { old, new in
            trail.visit(new)
            if old.path != new.path { filter = "" }
        }
        .task(id: ReadKey(folder: folder.path, reloads: reloads)) { await read() }
        .task(id: ArrangeKey(version: contents.version, showHidden: showHidden, filter: filter, sort: sort.first ?? .init())) { await arrange() }
        .task(id: reloads) { places = await FileBrowserListing.places(home: model.home) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reloads += 1 }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in reloads += 1 }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in reloads += 1 }
        .sheet(item: $naming) { nameSheet($0) }
        .confirmationDialog(confirming.map(question) ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { request in
            Button(request.isTrash ? "Move to Trash" : "Archive", role: request.isTrash ? .destructive : nil) { carryOut(request) }
        } message: { Text(explanation($0)) }
    }

    // MARK: Loading

    private func read() async {
        let folder = folder
        do {
            let items = try await FileBrowserListing.read(folder)
            guard !Task.isCancelled else { return }
            contents = Contents(folder: folder.path, items: items, version: contents.version + 1)
            failure = nil
        } catch {
            guard !Task.isCancelled else { return }
            failure = Failure(folder: folder.path, error: error as NSError)
        }
    }

    private func arrange() async {
        guard let folder = contents.folder else { return }
        let new = await FileBrowserListing.arrange(contents.items, in: folder, showHidden: showHidden, filter: filter, sort: sort.first ?? .init())
        if !Task.isCancelled { rows = new }
    }

    private func items(_ ids: Set<FileBrowserItem.ID>) -> [FileBrowserItem] {
        rows.folder == folder.path && failure == nil ? ids.compactMap { rows.byID[$0] } : []
    }

    // MARK: Navigating

    private func go(to url: URL, selecting child: URL? = nil) {
        selection = child.map { [$0.path] } ?? []
        model.browsing = url
    }

    private func goBack() { trail.goBack(); if let url = trail.current { go(to: url) } }
    private func goForward() { trail.goForward(); if let url = trail.current { go(to: url) } }
    private func goUp() { if folder.path != "/" { go(to: URL(fileURLWithPath: folder.path, isDirectory: true).deletingLastPathComponent(), selecting: folder) } }

    /// The closest folder above that still exists.
    private func leaveMissingFolder() {
        var url = URL(fileURLWithPath: folder.path, isDirectory: true)
        while url.path != "/", !FileBrowserListing.isFolder(url) { url.deleteLastPathComponent() }
        go(to: url)
    }

    /// One folder opens here; files open in their apps.
    private func open(_ items: [FileBrowserItem]) {
        guard canOpen(items) else { return }
        for item in items {
            guard let target = FileBrowserListing.target(of: item) else {
                model.problem = item.isLink ? "The item that “\(item.name)” links to can't be found." : "“\(item.name)” is no longer there. It may have been moved, renamed or deleted."
                reloads += 1
                return
            }
            if target.isFolder {
                if items.count == 1 { go(to: target.url) }
                continue
            }
            NSWorkspace.shared.open(target.url, configuration: .init()) { _, error in
                if let message = error?.localizedDescription { Task { @MainActor in model.problem = message } }
            }
        }
    }

    /// A limit, so that Select All and Return doesn't launch hundreds of files.
    private func canOpen(_ items: [FileBrowserItem]) -> Bool {
        items.count == 1 || (2...10).contains(items.count) && !items.contains(where: \.isFolder)
    }

    // MARK: Changing things

    /// Works through `urls` until one fails (the model shows why), then selects the results.
    private func act(on urls: [URL], _ work: @escaping (URL) async -> URL?) {
        let start = folder.path
        Task {
            var results: Set<String> = []
            for url in urls {
                guard let result = await work(url) else { break }
                results.insert(result.path)
            }
            if folder.path == start, !results.isEmpty { selection = results }
            reloads += 1
        }
    }

    private func duplicate(_ items: [FileBrowserItem]) { act(on: items.map(\.url)) { await model.duplicate($0) } }

    private func chooseDestination(for items: [FileBrowserItem]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Move Here"
        panel.message = "Choose where to move \(describe(items))."
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            act(on: items.map(\.url)) { await model.move($0, into: destination) }
        }
    }

    private func drop(_ urls: [URL], into destination: URL) -> Bool {
        guard !model.isWorking else { return false }
        let movable = FileBrowserListing.movable(urls, into: destination)
        guard !movable.isEmpty else { return false }
        act(on: movable) { await model.move($0, into: destination) }
        return true
    }

    private func carryOut(_ request: Confirmation) {
        act(on: request.items.map(\.url)) { url in
            if request.isTrash { return await model.trash(url) ? url : nil }
            return await model.archive(url)
        }
    }

    private func describe(_ items: [FileBrowserItem]) -> String { items.count == 1 ? "“\(items[0].name)”" : "\(items.count) items" }

    private func question(_ request: Confirmation) -> String {
        request.isTrash ? "Move \(describe(request.items)) to the Trash?" : "Archive \(describe(request.items))?"
    }

    private func explanation(_ request: Confirmation) -> String {
        let names = request.items.prefix(5).map(\.name).joined(separator: ", ") + (request.items.count > 5 ? " and \(request.items.count - 5) more" : "")
        let place = request.isTrash ? "the Trash. You can undo this in Activity until the Trash is emptied."
            : "\((model.archiveRoot.path as NSString).abbreviatingWithTildeInPath). Nothing is deleted, and you can undo this in Activity."
        return (request.items.count == 1 ? "It goes to " : "\(names) go to ") + place
    }

    @ViewBuilder private func nameSheet(_ request: Naming) -> some View {
        switch request {
        case .newFolder:
            FileBrowserNameSheet(title: "New folder in “\(title)”", action: "Create", mustChange: false, name: "New Folder") { name in
                act(on: [folder]) { await model.createFolder(in: $0, named: name) }
            }
        case .rename(let item):
            FileBrowserNameSheet(title: "Rename “\(item.name)”", message: item.isLink ? "Only the link is renamed, not the item it points to." : "", action: "Rename", name: item.name) { name in
                act(on: [item.url]) { await model.rename($0, to: name) }
            }
        }
    }

    // MARK: Actions menu, toolbar and shortcuts

    /// `current` is asked again when an action is chosen. SwiftUI can keep an old version of a button's action,
    /// and a captured list would then act on what used to be selected.
    @ViewBuilder private func menu(for items: [FileBrowserItem], current: @escaping () -> [FileBrowserItem]) -> some View {
        let busy = model.isWorking || items.isEmpty, single = items.count == 1 ? items[0] : nil
        if !items.isEmpty {
            Button("Open") { open(current()) }.disabled(!canOpen(items))
            if let single, !single.isLink { Button(model.settings.openTitle) { one(current()) { model.openInEditor($0.url) } } }
            if single != nil { Button("Show in Finder") { one(current()) { model.revealInFinder($0.url) } } }
            if let single, let copy = model.copy(at: single.url), let project = model.project(containing: copy.id) {
                Button("Show Project “\(project.name)”") { model.selection = .project(project.id) }
            }
            Divider()
            if single != nil { Button("Rename…") { one(current()) { naming = .rename($0) } }.disabled(busy) }
            Button("Duplicate") { change(current(), duplicate) }.disabled(busy)
            Button("Move to…") { change(current(), chooseDestination) }.disabled(busy)
            Divider()
            Button("Archive…") { change(current()) { confirming = Confirmation(items: $0, isTrash: false) } }.disabled(busy || isInArchive)
            Button("Move to Trash…", role: .destructive) { change(current()) { confirming = Confirmation(items: $0, isTrash: true) } }.disabled(busy)
            Divider()
        }
        Button("New Folder…") { naming = .newFolder }.disabled(model.isWorking || failure != nil)
        Toggle("Show Hidden Files", isOn: $showHidden)
    }

    private var isInArchive: Bool { folder.path == model.archiveRoot.path }

    private func one(_ items: [FileBrowserItem], _ action: (FileBrowserItem) -> Void) { if items.count == 1 { action(items[0]) } }
    private func change(_ items: [FileBrowserItem], _ action: ([FileBrowserItem]) -> Void) { if !items.isEmpty, !model.isWorking { action(items) } }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button("Back", systemImage: "chevron.left", action: goBack).disabled(trail.back.isEmpty).help("Back (⌘[)")
            Button("Forward", systemImage: "chevron.right", action: goForward).disabled(trail.forward.isEmpty).help("Forward (⌘])")
            Button("Enclosing Folder", systemImage: "chevron.up", action: goUp).disabled(folder.path == "/").help("Go to the folder above (⌘↑)")
        }
        ToolbarItemGroup {
            Button("New Folder", systemImage: "folder.badge.plus") { naming = .newFolder }
                .disabled(model.isWorking || failure != nil).help("New folder (⇧⌘N)")
            Menu("Actions", systemImage: "ellipsis.circle") { menu(for: selected) { selected } }.help("Actions for the selected items")
        }
    }

    /// Invisible buttons, because shortcuts inside a closed menu don't fire.
    private var shortcuts: some View {
        let items = selected, none = items.isEmpty || isFiltering, busy = none || model.isWorking, notSingle = items.count != 1
        return Group {
            Button("Back", action: goBack).keyboardShortcut("[")
            Button("Forward", action: goForward).keyboardShortcut("]")
            Button("Enclosing Folder", action: goUp).keyboardShortcut(.upArrow).disabled(isFiltering)
            Button("Filter") { isFiltering = true }.keyboardShortcut("f")
            Button("Show Hidden Files") { showHidden.toggle() }.keyboardShortcut(".", modifiers: [.command, .shift])
            Button("New Folder") { naming = .newFolder }.keyboardShortcut("n", modifiers: [.command, .shift]).disabled(model.isWorking || failure != nil)
            Group {
                // `selected` is read when the key is pressed, never captured: see `menu`.
                Button("Open") { open(selected) }.keyboardShortcut("o").disabled(none)
                Button("Open") { open(selected) }.keyboardShortcut(.downArrow).disabled(none)
                Button(model.settings.openTitle) { one(selected) { if !$0.isLink { model.openInEditor($0.url) } } }.keyboardShortcut("e").disabled(none || notSingle)
                Button("Show in Finder") { one(selected) { model.revealInFinder($0.url) } }.keyboardShortcut("r").disabled(none || notSingle)
                Button("Rename") { one(selected) { naming = .rename($0) } }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(busy || notSingle)
                Button("Duplicate") { change(selected, duplicate) }.keyboardShortcut("d").disabled(busy)
                Button("Move to") { change(selected, chooseDestination) }.keyboardShortcut("m", modifiers: [.command, .shift]).disabled(busy)
                Button("Archive") { change(selected) { confirming = Confirmation(items: $0, isTrash: false) } }.keyboardShortcut("a", modifiers: [.command, .control]).disabled(busy || isInArchive)
                Button("Move to Trash") { change(selected) { confirming = Confirmation(items: $0, isTrash: true) } }.keyboardShortcut(.delete).disabled(busy)
            }
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }

    // MARK: Layout

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            strip(places) { place in
                FileBrowserPlaceButton(place: place, isCurrent: place.url.path == folder.path, showsIcon: true) { go(to: place.url) } drop: { drop($0, into: place.url) }
            }
            HStack(spacing: Theme.gap) {
                let crumbs = FileBrowserListing.breadcrumbs(to: folder, home: model.home)
                strip(crumbs) { crumb in
                    HStack(spacing: 2) {
                        if crumb != crumbs.first { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).accessibilityHidden(true) }
                        FileBrowserPlaceButton(place: crumb, isCurrent: crumb == crumbs.last, showsIcon: crumb == crumbs.first) { go(to: crumb.url) } drop: { drop($0, into: crumb.url) }
                    }
                }
                .defaultScrollAnchor(.trailing)
                .defaultScrollAnchor(.leading, for: .alignment)
                TextField("Filter this folder", text: $filter)
                    .textFieldStyle(.roundedBorder).frame(width: 180)
                    .focused($isFiltering)
                    .onExitCommand { filter = ""; isFiltering = false }
            }
        }
        .padding(.horizontal, Theme.gap).padding(.vertical, 8)
    }

    private func strip(_ places: [FileBrowserListing.Place], @ViewBuilder button: @escaping (FileBrowserListing.Place) -> some View) -> some View {
        ScrollView(.horizontal) { HStack(spacing: 4) { ForEach(places, id: \.url.path) { button($0) } } }
            .scrollIndicators(.never)
            .frame(height: 26)
    }

    @ViewBuilder private var content: some View {
        if let failure, failure.folder == folder.path {
            problemView(failure.error)
        } else if rows.folder != folder.path {
            FileBrowserLoading()
        } else if rows.items.isEmpty {
            Group {
                if !filter.isEmpty {
                    ContentUnavailableView("Nothing matches “\(filter)”", systemImage: "magnifyingglass", description: Text("The filter only looks at names in this folder."))
                } else {
                    ContentUnavailableView("This folder is empty", systemImage: "folder", description: Text(rows.hiddenCount > 0 ? "It only contains hidden files (\(rows.hiddenCount))." : "Drag items here to move them in."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
            .contextMenu { menu(for: []) { [] } }
            .dropDestination(for: URL.self) { urls, _ in drop(urls, into: folder) }
        } else {
            table
        }
    }

    private var table: some View {
        FileBrowserTable(model: model, rows: rows, selection: $selection, sort: $sort) { drop($0, into: $1) }
        .equatable()
        .id(rows.tableID)
        .contextMenu(forSelectionType: FileBrowserItem.ID.self) { ids in menu(for: items(ids)) { items(ids) } } primaryAction: { open(items($0)) }
        .onKeyPress(.return) { open(selected); return .handled }
    }

    @ViewBuilder private func problemView(_ error: NSError) -> some View {
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError {
            if model.hasFullDiskAccess {
                ContentUnavailableView("You can't open this folder", systemImage: "lock", description: Text("It belongs to macOS or another account on this Mac."))
            } else {
                ContentUnavailableView {
                    Label("FMS needs permission to open this folder", systemImage: "lock")
                } description: {
                    Text("In System Settings, open Privacy & Security, then Full Disk Access, and turn on FMS. Come back here afterwards. You may need to quit and reopen FMS.")
                } actions: {
                    Button("Open System Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(url) }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Try Again") { reloads += 1 }
                }
            }
        } else if !FileBrowserListing.isFolder(folder) {
            ContentUnavailableView {
                Label("This folder is no longer here", systemImage: "questionmark.folder")
            } description: { Text("It may have been moved, renamed or deleted, or its drive was disconnected.") } actions: {
                Button("Go to the Closest Folder", action: leaveMissingFolder)
            }
        } else {
            ContentUnavailableView {
                Label("This folder couldn't be opened", systemImage: "exclamationmark.triangle")
            } description: { Text(error.localizedDescription) } actions: { Button("Try Again") { reloads += 1 } }
        }
    }

    private var footer: some View {
        let count = selected.count, total = rows.items.count
        return HStack {
            if failure == nil, rows.folder == folder.path {
                Text(count > 0 ? "\(count) of \(total) selected" : total == 1 ? "1 item" : "\(total) items")
                if rows.hiddenCount > 0 { Text("· \(rows.hiddenCount) hidden") }
            }
            Spacer()
            if model.isWorking { ProgressView().controlSize(.mini); Text("Working…") }
            Toggle("Show hidden files", isOn: $showHidden).toggleStyle(.checkbox).controlSize(.small)
        }
        .font(.caption).foregroundStyle(.quiet).monospacedDigit()
        .padding(.horizontal, Theme.gap).frame(height: 28)
    }
}

/// Compared by rows and selection, so unrelated changes don't make SwiftUI go through thousands of rows again.
private struct FileBrowserTable: View, @preconcurrency Equatable {
    let model: AppModel
    let rows: FileBrowserRows
    @Binding var selection: Set<FileBrowserItem.ID>
    @Binding var sort: [FileBrowserSort]
    let drop: ([URL], URL) -> Bool

    static func == (a: Self, b: Self) -> Bool { a.rows.id == b.rows.id && a.selection == b.selection }

    var body: some View {
        Table(of: FileBrowserItem.self, selection: $selection, sortOrder: $sort) {
            TableColumn("Name", sortUsing: FileBrowserSort(column: .name)) { FileBrowserNameCell(item: $0, drop: drop).equatable() }.width(min: 180, ideal: 240)
            TableColumn("Status") { FileBrowserStatusCell(model: model, url: $0.url) }.width(min: 90, ideal: 100)
            TableColumn("Date Modified", sortUsing: FileBrowserSort(column: .modified)) { item in
                Text(item.modified?.formatted(date: .abbreviated, time: .shortened) ?? "–").foregroundStyle(.quiet)
            }
            .width(min: 110, ideal: 150)
            TableColumn("Size", sortUsing: FileBrowserSort(column: .size)) { item in
                Text(item.size.map(formatted(bytes:)) ?? "–").foregroundStyle(.quiet).monospacedDigit()
            }
            .width(min: 60, ideal: 70)
            TableColumn("Kind", sortUsing: FileBrowserSort(column: .kind)) { Text($0.kind).foregroundStyle(.quiet) }.width(min: 70, ideal: 110)
        } rows: {
            ForEach(rows.items) { item in
                // Drops are handled by the name cell: `dropDestination` here makes selecting slow in large folders.
                TableRow(item).itemProvider { NSItemProvider(object: item.url as NSURL) }
            }
        }
    }
}

/// Takes the model directly: table cells can be built without the environment, which would crash.
private struct FileBrowserStatusCell: View {
    let model: AppModel
    let url: URL
    var body: some View { if let copy = model.copy(at: url) { StatusBadge(status: copy.status, isNewer: model.project(containing: copy.id).map { projectIsNewer(copy, in: $0) } ?? false) } }
}

/// A shortcut or part of the path. Items can be dropped on it.
private struct FileBrowserPlaceButton: View {
    let place: FileBrowserListing.Place
    let isCurrent: Bool
    let showsIcon: Bool
    let action: () -> Void
    let drop: ([URL]) -> Bool
    @State private var isTargeted = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if showsIcon { Image(systemName: place.symbol) }
                Text(place.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 200).fixedSize()
            }
            .fontWeight(isCurrent ? .semibold : .regular)
            .foregroundStyle(isCurrent ? AnyShapeStyle(.primary) : AnyShapeStyle(.quiet))
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(isTargeted ? AnyShapeStyle(.tint.opacity(0.3)) : AnyShapeStyle(.quaternary.opacity(isCurrent ? 0.6 : 0)), in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(place.url.path)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .dropDestination(for: URL.self) { urls, _ in drop(urls) } isTargeted: { isTargeted = $0 }
    }
}

/// Compared by item, because `drop` never compares equal and every visible icon would be drawn again on each click.
/// An older `drop` is fine to keep: it uses nothing that was captured when the row was made.
private struct FileBrowserNameCell: View, @preconcurrency Equatable {
    let item: FileBrowserItem
    let drop: ([URL], URL) -> Bool
    @State private var isTargeted = false

    static func == (a: Self, b: Self) -> Bool { a.item == b.item }

    var body: some View {
        // Only real folders take drops, never links to them.
        if item.isFolder {
            label.background(.tint.opacity(isTargeted ? 0.3 : 0), in: .rect(cornerRadius: 5))
                .dropDestination(for: URL.self) { urls, _ in drop(urls, item.url) } isTargeted: { isTargeted = $0 }
        } else { label }
    }

    private var label: some View {
        HStack(spacing: 6) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path)).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
            Text(item.name).lineLimit(1).truncationMode(.middle)
        }
        .opacity(item.isHidden ? 0.55 : 1)
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        .help(item.url.path)
    }
}

/// Appears only when a folder is slow, so quick ones don't flicker.
private struct FileBrowserLoading: View {
    @State private var isSlow = false
    var body: some View {
        ProgressView("Opening folder…").opacity(isSlow ? 1 : 0)
            .task { if (try? await Task.sleep(for: .milliseconds(300))) != nil { isSlow = true } }
    }
}
