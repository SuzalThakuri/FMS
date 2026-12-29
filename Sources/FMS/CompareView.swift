import FMSCore
import SwiftUI

struct CompareView: View {
    let project: Project
    @Environment(AppModel.self) private var model
    /// Nil until the default pair is first shown.
    @State private var chosen: (old: ProjectCopy.ID, new: ProjectCopy.ID)?
    @State private var refresh = 0

    private var pair: (old: ProjectCopy, new: ProjectCopy)? {
        if let chosen, let old = project.copies.first(where: { $0.id == chosen.old }), let new = project.copies.first(where: { $0.id == chosen.new }) { return (old, new) }
        return historyDefaultPair(project.copies)
    }

    var body: some View {
        if let (old, new) = pair {
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: Theme.gap) {
                    side("Compare", old) { chosen = $0 == new.id ? (new.id, old.id) : ($0, new.id) }
                    Button("Swap the two copies", systemImage: "arrow.left.arrow.right") { chosen = (new.id, old.id) }
                        .labelStyle(.iconOnly).help("Swap the two copies").padding(.top, 20)
                    side("With", new) { chosen = $0 == old.id ? (new.id, old.id) : (old.id, $0) }
                    Button("Compare again", systemImage: "arrow.clockwise") { refresh += 1 }
                        .labelStyle(.iconOnly).help("Compare again").padding(.top, 20)
                }
                .padding(Theme.padding)
                Divider()
                comparison(old, new)
                Divider()
                Text("Not compared: downloaded packages, build output, git data, and files that are only in iCloud.")
                    .font(.caption).foregroundStyle(.secondary).padding(8)
            }
            .onAppear { if chosen == nil { chosen = (old.id, new.id) } } // a background scan mustn't switch what is being read
        } else {
            ContentUnavailableView("Nothing to compare yet", systemImage: "square.on.square",
                                   description: Text("This project has only one copy. To see what changed inside it over time, open History."))
        }
    }

    private func side(_ title: String, _ copy: ProjectCopy, choose: @escaping @MainActor (ProjectCopy.ID) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Picker(title, selection: Binding(get: { copy.id }, set: { choose($0) })) {
                ForEach(project.copies) { Text("\(historyCopyLabel($0, among: project.copies)) (\($0.status.title))").tag($0.id) }
            }
            .labelsHidden().help(copy.url.path)
            Text(copy.lastEdit.map { "Last edited \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "No edits found")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func comparison(_ old: ProjectCopy, _ new: ProjectCopy) -> some View {
        let oldName = "“\(historyCopyLabel(old, among: project.copies))”", newName = "“\(historyCopyLabel(new, among: project.copies))”"
        return HistoryLoader(key: [old.id.uuidString, old.url.path, new.id.uuidString, new.url.path, String(refresh)], waiting: "Comparing the two copies…") {
            try await model.compare(old, with: new)
        } content: { result in
            if result.changes.isEmpty {
                ContentUnavailableView("These two copies are identical", systemImage: "equal.circle",
                                       description: Text(result.new.entries.isEmpty ? "Neither copy has any files to compare."
                                           : "\(historyCount(result.new.entries.count, "file")) compared, and every one matches."))
            } else {
                HistoryChangesView(comparison: result, context: "What's different in \(newName), compared with \(oldName)", oldName: oldName, newName: newName)
            }
        }
    }
}
