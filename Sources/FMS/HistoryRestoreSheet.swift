import FMSCore
import SwiftUI

struct HistoryRestoreSheet: View {
    let snapshot: Snapshot
    let copyName: String
    @State var parent: URL
    let restore: (URL, String) -> Void
    @State private var name = ""
    @FocusState private var focused: Bool
    @State private var isChoosing = false
    @Environment(\.dismiss) private var dismiss

    private func isTaken(_ name: String) -> Bool { FileManager.default.fileExists(atPath: parent.appendingPathComponent(name).path) }

    private var nameProblem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter a name." }
        if name.contains("/") || name == "." || name == ".." { return "That can't be used as a folder name." }
        return isTaken(name) ? "There is already an item with this name there. Choose another name." : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.padding) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Restore as a new folder").font(.headline).accessibilityAddTraits(.isHeader)
                Text("Makes a new folder with “\(copyName)” as it was on \(snapshot.date.formatted(date: .abbreviated, time: .shortened)). Your existing folders stay as they are.")
                Text("Downloaded packages (such as node_modules), build output and git data aren't saved in snapshots, so they won't be in it.").font(.callout).foregroundStyle(.quiet)
            }
            .fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Name", text: $name).focused($focused)
                LabeledContent("Where") {
                    HStack {
                        Text((parent.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).help(parent.path)
                        Button("Choose…") { isChoosing = true }
                    }
                }
            }
            Label(nameProblem ?? " ", systemImage: "exclamationmark.triangle").font(.callout)
                .opacity(nameProblem == nil ? 0 : 1).accessibilityHidden(nameProblem == nil)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Restore") { dismiss(); restore(parent, name) }.keyboardShortcut(.defaultAction).disabled(nameProblem != nil)
            }
        }
        .padding(Theme.padding).frame(width: 460)
        .onAppear { name = historyFreeName(for: copyName, isTaken: isTaken); focused = true }
        .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { parent = url }
        }
        .fileDialogDefaultDirectory(parent)
    }
}
