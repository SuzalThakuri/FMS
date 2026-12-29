import FMSCore
import Foundation

// Plain functions behind the Activity screen and the menu bar.

/// The folder an item sits in, short enough to read: "~/Code".
func activityFolder(_ url: URL) -> String { (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath }

/// "Renamed Shop to Store"
func activitySentence(_ op: FileOperation) -> String {
    let old = op.source.lastPathComponent, new = op.destination.lastPathComponent
    return switch op.kind {
    case .create: "Created the folder \(new)"
    case .rename: "Renamed \(old) to \(new)"
    case .move: "Moved \(old) to \(activityFolder(op.destination))"
    case .duplicate: "Duplicated \(old) as \(new)"
    case .archive: "Archived \(old)"
    case .trash: "Moved \(old) to the Trash"
    }
}

/// What pressing Undo will do.
func activityUndoEffect(_ op: FileOperation) -> String {
    let old = op.source.lastPathComponent, new = op.destination.lastPathComponent
    return switch op.kind {
    case .create, .duplicate: "Moves “\(new)” from \(activityFolder(op.destination)) to the Trash."
    case .rename: "Renames “\(new)” back to “\(old)”."
    case .move, .archive, .trash: "Puts “\(old)” back in \(activityFolder(op.source))."
    }
}

struct ActivityDay: Identifiable, Equatable {
    var id: Date
    var operations: [FileOperation]
}

/// Newest first, whatever order they arrive in.
func activityDays(_ operations: [FileOperation], calendar: Calendar = .current) -> [ActivityDay] {
    operations.sorted { $0.date > $1.date }.reduce(into: []) { days, op in
        let day = calendar.startOfDay(for: op.date)
        if days.last?.id == day { days[days.count - 1].operations.append(op) } else { days.append(ActivityDay(id: day, operations: [op])) }
    }
}

/// Each project's current copy, most recently edited first.
func activityRecentCopies(_ projects: [Project], limit: Int = 5) -> [(project: Project, copy: ProjectCopy)] {
    Array(projects.compactMap { project in project.copies.first { $0.status == .current }.map { (project: project, copy: $0) } }
        .sorted { ($0.copy.lastEdit ?? .distantPast) > ($1.copy.lastEdit ?? .distantPast) }
        .prefix(limit))
}
