import Foundation
import Testing
@testable import FMS
@testable import FMSCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func copy(_ name: String, hoursAgo: Double?, _ status: CopyStatus = .older, in folder: String = "/Code") -> ProjectCopy {
    ProjectCopy(url: URL(fileURLWithPath: "\(folder)/\(name)", isDirectory: true), lastEdit: hoursAgo.map { now.addingTimeInterval(-$0 * 3600) }, fileCount: 3, status: status)
}

@Test func projectSummaryNamesTheCurrentCopy() {
    let current = copy("Shop copy", hoursAgo: 2, .current)
    let project = Project(name: "Shop", copies: [copy("Shop", hoursAgo: 50), current])
    #expect(projectSummary(project, now: now) == "You're working in “Shop copy”, edited 2 hours ago.")
    #expect(projectSummary(project, missing: ["/Code/Shop copy"], now: now) == "You were working in “Shop copy”, but FMS can't find that folder any more.")
    let sameName = Project(name: "Shop", copies: [copy("Shop", hoursAgo: 0, .current), copy("Shop", hoursAgo: 9, in: "/Old")])
    #expect(projectSummary(sameName, now: now) == "You're working in “Shop in /Code”, edited just now.")
    #expect(projectSummary(Project(name: "Shop", copies: [copy("Shop", hoursAgo: nil, .current)]), now: now) == "You're working in “Shop”, no edits found.")
    let archived = [copy("A", hoursAgo: 1, .archived), copy("B", hoursAgo: 2, .archived)]
    #expect(projectSummary(Project(name: "Shop", copies: archived), now: now).hasPrefix("All 2 copies are archived"))
    #expect(projectSummary(Project(name: "Shop", copies: [archived[0]]), now: now).hasPrefix("This project's only copy is archived"))
}

@Test func projectReasonExplainsTheChoice() {
    let current = copy("Shop", hoursAgo: 2, .current), older = copy("Shop 2", hoursAgo: 5)
    func reason(_ copies: [ProjectCopy], pinned: UUID? = nil) -> String? { projectReason(Project(name: "Shop", copies: copies, pinnedCopyID: pinned)) }
    #expect(reason([current, older]) == "Current because it has the newest edit.")
    #expect(reason([current, older], pinned: current.id) == "Current because you chose it.")
    #expect(reason([current]) == "Current because it's the only copy.")
    #expect(reason([current, copy("Old", hoursAgo: 1, .archived)]) == "Current because it's the only copy that isn't archived.")
    #expect(reason([current, copy("Shop copy", hoursAgo: 2, .identical)])?.hasPrefix("“Shop copy” was last edited at the same moment") == true)
    #expect(reason([copy("Shop", hoursAgo: nil, .current), copy("B", hoursAgo: nil)])?.hasPrefix("No edits were found") == true)
    #expect(reason([copy("Old", hoursAgo: 1, .archived)]) == nil)
}

@Test func projectOffersOnlyANewerCopyThanThePinnedOne() {
    let pinned = copy("Shop", hoursAgo: 10, .current), newer = copy("Shop 2", hoursAgo: 3), newest = copy("Shop 3", hoursAgo: 1)
    let rest = [copy("Same", hoursAgo: 0, .identical), copy("Gone", hoursAgo: 0, .archived), copy("Oldest", hoursAgo: 20)]
    var project = Project(name: "Shop", copies: [pinned, newer, newest] + rest, pinnedCopyID: pinned.id)
    #expect(projectNewerThanPinned(project)?.id == newest.id)
    #expect(projectNewerThanPinned(project, missing: [newest.url.path])?.id == newer.id)
    project.pinnedCopyID = nil
    #expect(projectNewerThanPinned(project) == nil)
    #expect(projectNewerThanPinned(Project(name: "Shop", copies: [pinned] + rest, pinnedCopyID: pinned.id)) == nil)
}

@Test func projectCardTextIsPlain() {
    let latest = Snapshot(copyID: UUID(), date: now.addingTimeInterval(-86_400 * 3), fileCount: 10, added: 1, modified: 4, removed: 0)
    let first = Snapshot(copyID: latest.copyID, date: now.addingTimeInterval(-86_400 * 9), fileCount: 9, added: 9, modified: 0, removed: 0)
    #expect(projectSnapshotText([latest, first], now: now) == "4 changed, 1 added, 0 removed, saved 3 days ago")
    #expect(projectSnapshotText([first], now: now).hasPrefix("First snapshot, 9 files, saved "))
    #expect(projectSnapshotText([]) == "No snapshots yet")
    #expect(projectSnapshotText(nil) == "Opening history…")
    #expect(projectAgo(now.addingTimeInterval(500), now: now) == "just now")

    let current = copy("Shop", hoursAgo: 1, .current)
    let two = Project(name: "Shop", copies: [current, copy("Shop 2", hoursAgo: 5)]), one = Project(name: "Shop", copies: [current])
    let archive = projectRemovalText(current, in: two, archive: URL(fileURLWithPath: "/Home/FMS Archive"))
    #expect(archive.contains("/Code/Shop moves to the archive folder, /Home/FMS Archive") && archive.contains("takes its place"))
    let trash = projectRemovalText(current, in: one, archive: nil)
    #expect(trash.contains("moves to the Trash") && trash.contains("your current copy") && !trash.contains("takes its place"))
    #expect(!projectRemovalText(two.copies[1], in: two, archive: nil).contains("current copy"))
}
