import SwiftUI

/// Asks for a name or a note. Used on every screen, so they all look alike and start in the text field.
struct FileBrowserNameSheet: View {
    let title: String
    var message = ""
    let action: String
    /// A rename needs a different name; a suggested name for something new is fine as it is.
    var mustChange = true
    var field = "Name"
    var canBeEmpty = false
    @State var name: String
    let submit: (String) -> Void
    @State private var original: String?
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.gap) {
            Text(title).font(.headline).lineLimit(2).truncationMode(.middle).accessibilityAddTraits(.isHeader)
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true) }
            TextField(field, text: $name).textFieldStyle(.roundedBorder).focused($focused)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) { dismiss(); submit(name) }
                    .keyboardShortcut(.defaultAction)
                    .disabled((!canBeEmpty && name.allSatisfy(\.isWhitespace)) || (mustChange && name == original))
            }
        }
        .padding(Theme.padding)
        .frame(width: 380)
        .onAppear { original = name; focused = true }
    }
}
