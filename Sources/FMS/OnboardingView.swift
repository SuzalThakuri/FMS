import FMSCore
import SwiftUI

struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @State private var hasAccess = false
    @State private var isFinishing = false

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.padding) {
                VStack(spacing: Theme.gap) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64).accessibilityHidden(true)
                    Text("Know which copy you're working on").font(.largeTitle.weight(.bold)).multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                }
                VStack(alignment: .leading, spacing: Theme.padding) {
                    point("square.stack.3d.up", "See your copies together", "FMS groups the copies of each project and marks the one you're working in as Current.")
                    point("clock.arrow.circlepath", "See what changed", "Each time you stop working for a while, FMS saves a snapshot: a record of how the folder looked. You can look back at any of them.")
                    point("lock.shield", "Everything stays on your Mac", "FMS works on your folders where they already are. Nothing is uploaded and nothing leaves your Mac.")
                }
                VStack(alignment: .leading, spacing: Theme.gap) {
                    Text("Allow Full Disk Access").font(.headline).accessibilityAddTraits(.isHeader)
                    Text("This lets FMS find your projects in every folder without macOS asking again and again.")
                        .foregroundStyle(.quiet)
                    OnboardingAccess(isProminent: true) { hasAccess = $0 }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()
                if !hasAccess {
                    VStack(spacing: 8) {
                        Button("Continue Without It", action: finish).controlSize(.large).disabled(isFinishing)
                        Text("macOS may ask you about some folders as FMS looks through them. Projects in folders it can't open will be missing.")
                            .font(.callout).foregroundStyle(.quiet).multilineTextAlignment(.center)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 520)
            .padding(Theme.padding)
            .frame(maxWidth: .infinity)
        }
        // Always in view, also in a small window. Skipping is offered only below the explanation.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if hasAccess {
                Button("Start Using FMS", action: finish).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .controlSize(.large).disabled(isFinishing)
                    .padding(Theme.gap).frame(maxWidth: .infinity)
                    .background(.bar)
                    .overlay(alignment: .top) { VStack { Divider() } }
            }
        }
    }

    private func point(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: Theme.padding) {
            Image(systemName: symbol).font(.title).foregroundStyle(.tint).frame(width: 36).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.quiet)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func finish() {
        isFinishing = true
        Task { await model.finishOnboarding() }
    }
}

/// Whether Full Disk Access is on, and how to turn it on. Also used in Settings.
struct OnboardingAccess: View {
    var isProminent = false
    var changed: (Bool) -> Void = { _ in }
    @Environment(AppModel.self) private var model
    @State private var hasAccess = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.gap) {
            if hasAccess {
                Label { Text("Full Disk Access is on") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.green) }
            } else {
                Label { Text("Full Disk Access is off") } icon: { Image(systemName: "exclamationmark.circle") }
                Text("In System Settings, turn on FMS under Full Disk Access. If it isn't listed, click the + button and choose FMS. If this still says off afterwards, quit FMS and open it again. An app update may turn it off.")
                    .font(.callout).foregroundStyle(.quiet).fixedSize(horizontal: false, vertical: true)
                if isProminent { open.buttonStyle(.borderedProminent).controlSize(.large) } else { open }
            }
        }
        .onAppear(perform: check)
        // Not observable, so look again when the user comes back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in check() }
    }

    private var open: some View {
        Button("Open System Settings") {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
        }
    }

    private func check() {
        hasAccess = model.hasFullDiskAccess
        changed(hasAccess)
    }
}
