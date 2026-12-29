import FMSCore
import SwiftUI

@main
struct FMSApp: App {
    var body: some Scene {
        WindowGroup("FMS") { RootView() }
            .defaultSize(width: 1180, height: 760)
    }
}

struct RootView: View {
    var body: some View {
        NavigationSplitView { List { Text("Projects") } } detail: {
            ContentUnavailableView("Select a project", systemImage: "folder")
        }
    }
}
