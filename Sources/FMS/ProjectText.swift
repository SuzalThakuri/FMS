import FMSCore
import Foundation

// Plain functions behind the project page.

/// "2 hours ago", "yesterday". English, like the sentences around it.
func projectAgo(_ date: Date, now: Date = Date()) -> String {
    guard now.timeIntervalSince(date) >= 60 else { return "just now" } // also a file dated slightly in the future
    let formatter = RelativeDateTimeFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.dateTimeStyle = .named
    return formatter.localizedString(for: date, relativeTo: now)
}

func projectEdited(_ date: Date?, now: Date = Date()) -> String { date.map { "edited \(projectAgo($0, now: now))" } ?? "no edits found" }

/// Answers "which one am I working in?". `missing` holds the paths of folders that can't be found.
func projectSummary(_ project: Project, missing: Set<String> = [], now: Date = Date()) -> String {
    guard let current = project.copies.first(where: { $0.status == .current }) else {
        return "\(project.copies.count == 1 ? "This project's only copy is" : "All \(project.copies.count) copies are") archived, so none is current. To work on one again, move it out of the archive."
    }
    let name = "“\(historyCopyLabel(current, among: project.copies))”"
    if missing.contains(current.url.path) { return "You were working in \(name), but FMS can't find that folder any more." }
    return "You're working in \(name), \(projectEdited(current.lastEdit, now: now))."
}

/// Why the current copy is the current one.
func projectReason(_ project: Project) -> String? {
    guard let current = project.copies.first(where: { $0.status == .current }) else { return nil }
    let others = project.copies.filter { $0.id != current.id && $0.status != .archived }
    if project.pinnedCopyID == current.id { return "Current because you chose it." }
    if others.isEmpty { return project.copies.count == 1 ? "Current because it's the only copy." : "Current because it's the only copy that isn't archived." }
    guard let edit = current.lastEdit else { return "No edits were found in any copy, so FMS picked this one. You can choose another." }
    if let tie = others.first(where: { $0.lastEdit == edit }) {
        return "“\(historyCopyLabel(tie, among: project.copies))” was last edited at the same moment, so FMS picked this one. You can choose another."
    }
    return "Current because it has the newest edit."
}

/// The newest copy edited after the pinned one. Identical copies don't count: switching to one would change nothing.
func projectNewerThanPinned(_ project: Project, missing: Set<String> = []) -> ProjectCopy? {
    guard let pinned = project.copies.first(where: { $0.status == .current && $0.id == project.pinnedCopyID }) else { return nil }
    return project.copies
        .filter { $0.status == .older && !missing.contains($0.url.path) && ($0.lastEdit ?? .distantPast) > (pinned.lastEdit ?? .distantPast) }
        .max { ($0.lastEdit ?? .distantPast) < ($1.lastEdit ?? .distantPast) }
}

/// Edited after the current copy, which only happens when that one was pinned.
func projectIsNewer(_ copy: ProjectCopy, in project: Project) -> Bool {
    guard copy.status == .older, let edit = copy.lastEdit, let current = project.copies.first(where: { $0.status == .current }) else { return false }
    return edit > (current.lastEdit ?? .distantPast)
}

/// The word on the copy's badge.
func projectStatusTitle(_ copy: ProjectCopy, in project: Project) -> String { projectIsNewer(copy, in: project) ? "Newer edit" : copy.status.title }

/// For the copy pickers. Status first and long names shortened in the middle, because pickers cut off the end.
func projectPickerLabel(_ copy: ProjectCopy, in project: Project) -> String {
    "\(projectStatusTitle(copy, in: project)): \(projectShort(historyCopyLabel(copy, among: project.copies), limit: 24))"
}

/// Keeps the start and the end, where copies' names usually differ.
func projectShort(_ text: String, limit: Int) -> String {
    text.count > limit ? "\(text.prefix(limit / 2))…\(text.suffix(limit - limit / 2 - 1))" : text
}

/// Says what the badges among `copies` mean.
func projectCopiesNote(_ copies: [ProjectCopy], in project: Project) -> String {
    var parts: [String] = []
    if copies.contains(where: { $0.status == .older && !projectIsNewer($0, in: project) }) { parts.append("Older copies have different files from the current one.") }
    if copies.contains(where: { $0.status == .identical }) { parts.append("Identical copies have exactly the same files as the current one.") }
    return parts.joined(separator: " ")
}

/// `snapshots` must be newest first; nil while loading.
func projectSnapshotText(_ snapshots: [Snapshot]?, now: Date = Date()) -> String {
    guard let snapshots else { return "Opening history…" }
    guard let latest = snapshots.first else { return "No snapshots yet" }
    return "\(snapshots.count == 1 ? "" : "Latest snapshot: ")\(historySummary(latest, isOldest: snapshots.count == 1)), saved \(projectAgo(latest.date, now: now))"
}

/// What archiving or trashing `copy` will do, shown before it happens.
func projectRemovalText(_ copy: ProjectCopy, in project: Project, archive: URL?) -> String {
    let path = { (url: URL) in (url.path as NSString).abbreviatingWithTildeInPath }
    var text = "The folder at \(path(copy.url)) moves to "
    text += archive.map { "the archive folder, \(path($0)). Nothing in it is deleted." } ?? "the Trash. It's deleted for good only when the Trash is emptied."
    if copy.status == .current {
        text += "\n\nThis is your current copy."
        if project.copies.contains(where: { $0.id != copy.id && $0.status != .archived }) { text += " The most recently edited of the others takes its place." }
    }
    return text + "\n\nYou can undo this in Activity."
}
