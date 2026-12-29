import FMSCore
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var renaming: Project?
    @State private var merging: Merge?

    private struct Merge { var from: Project; var into: Project }

    var body: some View {
        let shown = model.projects.filter { $0.matches(search, home: model.home) }
        // Clicking empty space must not leave the window without a section.
        List(selection: Binding(get: { model.selection }, set: { if let new = $0 { model.selection = new } })) {
            Label("Files", systemImage: "folder").tag(AppModel.Selection.files)
            Label("Activity", systemImage: "clock.arrow.circlepath").tag(AppModel.Selection.activity)
            Section("Projects") {
                ForEach(shown) { project in
                    row(project).tag(AppModel.Selection.project(project.id)).contextMenu { menu(project) }
                }
                if shown.isEmpty {
                    Text(!search.isEmpty ? "No projects match “\(search)”." : model.isScanning || !model.isReady ? "Looking for your projects…" : "No projects found yet.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .searchable(text: $search, placement: .sidebar, prompt: "Search projects")
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .sheet(item: $renaming) { project in
            FileBrowserNameSheet(title: "Rename “\(project.name)”", message: "This changes the project's name in FMS. Your folders keep their names.", action: "Rename", name: project.name) { name in
                Task { await model.renameProject(project.id, to: name) }
            }
        }
        .confirmationDialog(merging.map { "Merge “\($0.from.name)” into “\($0.into.name)”?" } ?? "", isPresented: Binding(get: { merging != nil }, set: { if !$0 { merging = nil } }), presenting: merging) { merge in
            Button("Merge") { Task { await model.merge(merge.from.id, into: merge.into.id) } }
        } message: { merge in
            Text("The \(merge.from.copyCount) in “\(merge.from.name)” will be listed under “\(merge.into.name)”. Your folders stay where they are.")
        }
    }

    private func row(_ project: Project) -> some View {
        let current = project.copies.first { $0.status == .current }
        return Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name)
                Text(project.copyCount + (current.map { " · Current: \($0.name)" } ?? "")).font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1).truncationMode(.middle)
        } icon: { Image(systemName: "square.stack.3d.up") }
            .padding(.vertical, 2)
            .help(current?.url.path ?? project.name)
            .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func menu(_ project: Project) -> some View {
        Button("Rename…") { renaming = project }
        Menu("Merge into") {
            ForEach(model.projects.filter { $0.id != project.id }) { other in
                Button(other.name) { merging = Merge(from: project, into: other) }
            }
        }
        .disabled(model.projects.count < 2)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if model.isScanning {
                ProgressView().controlSize(.small)
                Text(model.foundSoFar == 0 ? "Checking folders…" : "Checking folders… \(model.foundSoFar) found")
            } else {
                Text(model.projects.count == 1 ? "1 project" : "\(model.projects.count) projects")
            }
            Spacer()
            Button("Rescan", systemImage: "arrow.clockwise") { Task { await model.rescan() } }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .disabled(model.isScanning || !model.isReady)
                .help("Look for new, renamed and removed project folders")
        }
        .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        .padding(.horizontal, Theme.gap).padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { VStack { Divider() } }
    }
}

extension Project {
    fileprivate var copyCount: String { copies.count == 1 ? "1 copy" : "\(copies.count) copies" }

    /// Matches the project's name, or a copy's path without the home folder that they all share.
    func matches(_ search: String, home: URL) -> Bool {
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || name.localizedStandardContains(query) || copies.contains { copy in
            let path = copy.url.path
            return (path.hasPrefix(home.path + "/") ? "~" + path.dropFirst(home.path.count) : path).localizedStandardContains(query)
        }
    }
}
