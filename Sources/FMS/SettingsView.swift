import FMSCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { page { SettingsGeneral() } }
            Tab("History", systemImage: "clock.arrow.circlepath") { page { SettingsHistory() } }
            Tab("Access", systemImage: "lock.shield") {
                page {
                    Section("Full Disk Access") { OnboardingAccess() }
                    Section("Privacy") { Text("FMS works on your folders where they already are. Nothing is uploaded and nothing leaves your Mac.") }
                }
            }
        }
        .frame(width: 520, height: 430)
        .onAppear { Task { await model.start() } }
    }

    private func page(@ViewBuilder _ content: () -> some View) -> some View {
        Group {
            if model.isReady {
                Form(content: content).formStyle(.grouped)
            } else if let problem = model.startProblem {
                ContentUnavailableView("Couldn't load settings", systemImage: "exclamationmark.triangle", description: Text(problem))
            } else {
                ProgressView("Loading settings…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct SettingsGeneral: View {
    @Environment(AppModel.self) private var model
    @State private var minutes = ""

    var body: some View {
        let path = model.settings.editorPath
        let name = path.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "Finder"
        Section("Open in Editor") {
            LabeledContent("Opens folders in") { Text(name).lineLimit(1).truncationMode(.middle).help(path ?? "Finder") }
            HStack {
                Button("Choose App…", action: choose)
                if path != nil { Button("Use Finder") { setEditor(nil) } }
            }
            if let path, !FileManager.default.fileExists(atPath: path) {
                Label("“\(name)” is no longer there. Choose another app.", systemImage: "exclamationmark.triangle")
            }
        }
        let value = settingsWhole(minutes, in: 1...1440)
        Section {
            HStack {
                TextField("Quiet time in minutes", text: $minutes).onSubmit(apply)
                if value != model.settings.quietMinutes { Button("Apply", action: apply).disabled(value == nil) }
            }
            if value == nil { Label("Enter a whole number of minutes, from 1 to 1440.", systemImage: "exclamationmark.circle") }
            Text("FMS saves a snapshot once you've stopped editing a folder for this long.").font(.callout).foregroundStyle(.quiet)
        } header: {
            Text("Automatic snapshots")
        }
        .onChange(of: model.settings.quietMinutes, initial: true) { minutes = settingsText(Double(model.settings.quietMinutes)) }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.prompt = "Choose"
        panel.message = "Choose the app that “Open in Editor” should use."
        if panel.runModal() == .OK, let url = panel.url { setEditor(url.path) }
    }

    private func setEditor(_ path: String?) {
        var new = model.settings
        new.editorPath = path
        Task { await model.update(new) }
    }

    /// Reads what is typed now: SwiftUI can keep an old version of an action, with an old value in it.
    private func apply() {
        guard let value = settingsWhole(minutes, in: 1...1440), value != model.settings.quietMinutes else { return }
        var new = model.settings
        new.quietMinutes = value
        Task { await model.update(new) }
    }
}

private struct SettingsHistory: View {
    @Environment(AppModel.self) private var model
    @State private var draft = SettingsDraft(StorageLimits())
    @State private var confirming: (limits: StorageLimits, warning: String)?

    var body: some View {
        let result = draft.limits()
        Section {
            LabeledContent("Space used by history") {
                Text(model.isScanning && model.historyBytes == 0 ? "Checking…" : formatted(bytes: model.historyBytes))
            }
            if model.historyNeedsAttention {
                Label {
                    Text("History is over its size limit, and what's left is protected: snapshots with a note and the latest of each copy. Raise the limit, or remove notes you no longer need.")
                } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.orange) }
            }
        }
        Section {
            TextField("Keep history for (days)", text: $draft.days)
            TextField("Largest size of history (GB)", text: $draft.size)
            TextField("Pause snapshots when free space is below (GB)", text: $draft.free)
            if case .failure(let problem) = result { Label(problem.message, systemImage: "exclamationmark.circle") }
            if draft != SettingsDraft(model.settings.limits) {
                HStack {
                    Spacer()
                    Button("Revert") { draft = SettingsDraft(model.settings.limits) }
                    Button("Apply") { apply() }.buttonStyle(.borderedProminent).disabled((try? result.get()) == nil)
                }
            }
            Text("Old snapshots are deleted to stay within these limits. Snapshots with a note are never deleted.").font(.callout).foregroundStyle(.quiet)
        } header: {
            Text("Limits")
        }
        .onSubmit(apply)
        .onChange(of: model.settings.limits, initial: true) { draft = SettingsDraft(model.settings.limits) }
        .confirmationDialog("Delete older snapshots?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { pending in
            Button("Apply and Delete", role: .destructive) { save(pending.limits) }
        } message: { Text($0.warning) }
    }

    private func apply() {
        guard case .success(let limits) = draft.limits(), limits != model.settings.limits else { return }
        if let warning = settingsRemovalWarning(from: model.settings.limits, to: limits) { confirming = (limits, warning) } else { save(limits) }
    }

    private func save(_ limits: StorageLimits) {
        var new = model.settings
        new.limits = limits
        Task { await model.update(new) }
    }
}
