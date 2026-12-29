import SwiftUI

/// Asks for a name. Also used by the sidebar to rename a project.
struct FileBrowserNameSheet: View {
    let title: String
    var message = ""
    let action: String
    /// A rename needs a different name; a suggested name for something new is fine as it is.
    var mustChange = true
    @State var name: String
    let submit: (String) -> Void
    @State private var original: String?
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.gap) {
            Text(title).font(.headline).lineLimit(2).truncationMode(.middle)
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            TextField("Name", text: $name).textFieldStyle(.roundedBorder).focused($focused)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) { dismiss(); submit(name) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.allSatisfy(\.isWhitespace) || (mustChange && name == original))
            }
        }
        .padding(Theme.padding)
        .frame(width: 380)
        .onAppear { original = name; focused = true }
    }
}
