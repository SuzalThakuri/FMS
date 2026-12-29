import FMSCore
import SwiftUI

struct ProjectView: View {
    let projectID: Project.ID
    @Environment(AppModel.self) private var model

    var body: some View { Text("ProjectView") }
}
