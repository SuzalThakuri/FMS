import FMSCore
import SwiftUI

@main
struct FMSApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("FMS", id: "main") {
            RootView().environment(model).task { await model.start() }
        }
        .defaultSize(width: 1180, height: 760)
        Settings { SettingsView().environment(model) }
        MenuBarExtra("FMS", systemImage: "square.stack.3d.up") { MenuBarView().environment(model) }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Group {
            if model.isReady && !model.settings.onboarded {
                OnboardingView()
            } else {
                NavigationSplitView {
                    SidebarView().navigationSplitViewColumnWidth(min: 200, ideal: 240)
                } detail: {
                    switch model.selection {
                    case .project(let id): ProjectView(projectID: id).id(id)
                    case .activity: ActivityView()
                    case .files, nil: FileBrowserView()
                    }
                }
            }
        }
        .frame(minWidth: 820, minHeight: 520)
        .alert("Something went wrong", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {
            Button("OK") {}
        } message: { Text(model.problem ?? "") }
    }
}
