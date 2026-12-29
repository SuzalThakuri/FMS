import FMSCore
import SwiftUI

struct ActivityView: View {
    @Environment(AppModel.self) private var model
    /// Undo that would put something in the Trash, waiting for a yes.
    @State private var confirming: FileOperation?

    var body: some View {
        Group {
            if !model.isReady {
                ProgressView("Opening activity…")
            } else if model.operations.isEmpty {
                ContentUnavailableView("Nothing here yet", systemImage: "clock.arrow.circlepath",
                                       description: Text("When you rename, move, duplicate, archive or delete something in FMS, it's listed here and you can undo it."))
            } else {
                List {
                    ForEach(activityDays(model.operations)) { day in
                        Section(historyDayTitle(day.id)) {
                            ForEach(day.operations) { row($0) }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Activity")
        .confirmationDialog(confirming.map { "Move “\($0.destination.lastPathComponent)” to the Trash?" } ?? "",
                            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { op in
            Button("Move to Trash", role: .destructive) { undo(op) }.disabled(model.isWorking)
        } message: { Text(activityUndoEffect($0)) }
    }

    private func row(_ op: FileOperation) -> some View {
        let sentence = activitySentence(op)
        let path = (op.source.path as NSString).abbreviatingWithTildeInPath
        return HStack(spacing: Theme.gap) {
            Image(systemName: symbol(op.kind)).font(.title3).foregroundStyle(.secondary).frame(width: 26).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(sentence).help(sentence)
                Text("\(op.date.formatted(date: .omitted, time: .shortened)) · \(path)")
                    .font(.caption).foregroundStyle(.secondary).help(op.source.path)
            }
            .lineLimit(1).truncationMode(.middle)
            .accessibilityElement(children: .combine)
            Spacer()
            if op.undone {
                Label("Undone", systemImage: "arrow.uturn.backward").font(.callout).foregroundStyle(.secondary)
            } else {
                Button("Undo") {
                    if op.kind == .create || op.kind == .duplicate { confirming = op } else { undo(op) }
                }
                .disabled(model.isWorking)
                .help(activityUndoEffect(op))
                .accessibilityLabel("Undo: \(sentence)")
            }
        }
        .padding(.vertical, 6)
    }

    private func undo(_ op: FileOperation) { Task { await model.undo(op) } }

    private func symbol(_ kind: FileOperation.Kind) -> String {
        switch kind {
        case .create: "folder.badge.plus"
        case .rename: "pencil"
        case .move: "folder"
        case .duplicate: "plus.square.on.square"
        case .archive: "archivebox"
        case .trash: "trash"
        }
    }
}
