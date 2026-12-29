import FMSCore
import SwiftUI

/// Shown as a plain menu, so only buttons, menus, text and dividers.
struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var result: String?

    var body: some View {
        // The window may never have opened in this launch, and menus don't reliably run onAppear.
        // start() does nothing the second time.
        let _ = Task { await model.start() }
        Button("Open FMS", action: open)
        Divider()
        if !model.isReady {
            Text("Starting…")
        } else if !model.settings.onboarded {
            Text("Open FMS to finish setting up")
        } else {
            let recent = activityRecentCopies(model.projects)
            if recent.isEmpty {
                Text(model.isScanning ? "Looking for your projects…" : "No projects found yet")
            } else {
                Text("Current copies")
                ForEach(recent, id: \.copy.id) { item in
                    Menu(short(item.copy.name == item.project.name ? item.project.name : "\(item.project.name): \(item.copy.name)")) {
                        Button("Open in editor") { model.openInEditor(item.copy.url) }
                        Button("Save snapshot now") { save(item.copy) }.disabled(model.isWorking)
                    }
                }
            }
            if let result { Text(result) }
        }
        if model.problem != nil { Button("Something went wrong. Show in FMS", action: open) }
        Divider()
        Button(model.isScanning ? "Rescanning…" : "Rescan") { Task { await model.rescan() } }
            .disabled(model.isScanning || !model.isReady || !model.settings.onboarded)
        Button("Quit FMS") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    private func open() {
        openWindow(id: "main") // reopens it if it was closed
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }?.deminiaturize(nil)
        NSApp.activate()
    }

    private func save(_ copy: ProjectCopy) {
        result = nil
        Task {
            let saved = await model.snapshotNow(copy.id)
            // A failure sets `problem`, which has its own line.
            if model.problem == nil { result = short(saved ? "Saved a snapshot of \(copy.name)" : "Nothing new to save in \(copy.name)") }
        }
    }

    /// Menus grow as wide as their longest title.
    private func short(_ text: String) -> String { text.count > 60 ? "\(text.prefix(30))…\(text.suffix(28))" : text }
}
