import Foundation
import Testing
@testable import FMSCore

private func folder(_ path: String, _ files: [String] = [], edit: Double = 0, commit: String? = nil) -> DiscoveredFolder {
    DiscoveredFolder(url: URL(fileURLWithPath: "/fake/" + path), lastEdit: Date(timeIntervalSince1970: edit),
                     fileCount: files.count, byteSize: 0, gitRootCommit: commit, fingerprint: Set(files))
}
private let files = ["a|1", "b|2", "c|3", "d|4", "e|5"]
private func names(_ p: Project) -> [String] { p.copies.map(\.name) }

@Test(arguments: ["Shop", "Shop copy", "Shop copy 2", "Shop 2", "Shop (1)", "Shop-old", "Shop_backup", "Shop-final", "Shop v2", "Shop - Copy (2)"])
func markersAreStripped(name: String) {
    #expect(CopyGrouper.normalizedName(name) == "shop")
}

@Test(arguments: ["copy", "old", "2", "v2", "(1)", "copy 2", "Report 2024", "Threshold", "Café ünï"])
func otherNamesStay(name: String) {
    #expect(CopyGrouper.normalizedName(name) == name.lowercased())
}

@Test func groupingRules() {
    // Same name, unrelated contents: separate.
    #expect(CopyGrouper.group([folder("a/site", files), folder("b/site", ["z|1"])], existing: []).count == 2)
    // Same name, some overlap: together.
    #expect(CopyGrouper.group([folder("Shop", ["a|1", "b|2"]), folder("Shop copy", ["a|1", "c|9"])], existing: []).count == 1)
    // Different names need high overlap and at least 5 files.
    #expect(CopyGrouper.group([folder("x", files), folder("y", files)], existing: []).count == 1)
    #expect(CopyGrouper.group([folder("x", ["a|1"]), folder("y", ["a|1"])], existing: []).count == 2)
    // Same git history.
    let git = CopyGrouper.group([folder("x", commit: "abc"), folder("y", commit: "abc")], existing: [])
    #expect(git.count == 1 && git[0].name == "x")
}

@Test func rescanKeepsIDsPinsAndArchived() {
    var first = CopyGrouper.group([folder("Shop", files, edit: 1), folder("Shop copy", files, edit: 2), folder("Shop old", files)], existing: [])
    #expect(first[0].copies.map(\.status) == [.older, .current, .older])
    first[0].pinnedCopyID = first[0].copies[0].id
    first[0].copies[2].status = .archived

    // "Shop old" is gone from disk but archived, so it stays.
    let second = CopyGrouper.group([folder("Shop", files, edit: 5), folder("Shop copy", files, edit: 9)], existing: first)
    #expect(second.count == 1 && second[0].id == first[0].id)
    #expect(second[0].copies.map(\.id) == first[0].copies.map(\.id))
    #expect(second[0].copies.map(\.status) == [.current, .older, .archived])

    // Unarchived missing folders drop out, taking their pin with them.
    let third = CopyGrouper.group([folder("Shop copy", files)], existing: first)
    #expect(names(third[0]) == ["Shop copy", "Shop old"] && third[0].pinnedCopyID == nil)
}

@Test func userAssignmentWins() {
    let found = [folder("Shop", files), folder("Shop copy", files), folder("Blog", ["q|1"])]
    var existing = CopyGrouper.group(found, existing: [])
    let blog = existing.firstIndex { $0.name == "Blog" }!
    let shop = 1 - blog
    // Split "Shop copy" out, and merge it into Blog by hand.
    var moved = existing[shop].copies.remove(at: 1)
    moved.assignedByUser = true
    existing[blog].copies.append(moved)

    // A new folder that only resembles the hand-placed copy follows it.
    let result = CopyGrouper.group(found, existing: existing)
    #expect(result.map(names) == [["Blog", "Shop copy"], ["Shop"]])
    #expect(result.map(\.id) == [existing[blog].id, existing[shop].id])

    var alone = Project(name: "Mine", copies: [moved])
    alone.copies[0].url = URL(fileURLWithPath: "/fake/Mine")
    let joined = CopyGrouper.group([folder("Mine", files), folder("Mine 2", files)], existing: [alone])
    #expect(joined.count == 1 && joined[0].id == alone.id && joined[0].copies.count == 2)
}

@Test func classifyRules() {
    let copies = [1.0, 2, 3].map { ProjectCopy(url: URL(fileURLWithPath: "/fake/c\($0)"), lastEdit: Date(timeIntervalSince1970: $0)) }
    var project = Project(name: "c", copies: copies, pinnedCopyID: copies[0].id)
    #expect(CopyGrouper.classify(project, identical: [copies[0].id, copies[1].id]).copies.map(\.status) == [.current, .identical, .older])
    project.copies[0].status = .archived // pinned but archived: newest wins
    #expect(CopyGrouper.classify(project, identical: []).copies.map(\.status) == [.archived, .older, .current])
    for i in project.copies.indices { project.copies[i].status = .archived }
    #expect(CopyGrouper.classify(project, identical: []).copies.allSatisfy { $0.status == .archived })
}

@Test func divergedSameNamedCopyStaysGrouped() {
    let edited = ["a|10", "b|20", "c|30", "d|40", "x|y|50"] // every size changed
    let result = CopyGrouper.group([folder("Shop", ["a|1", "b|2", "c|3", "d|4", "x|y|5"]), folder("Shop copy", edited)], existing: [])
    #expect(result.count == 1)
    // Splitting at the last "|" keeps "x|y" distinct from "x|z".
    #expect(CopyGrouper.group([folder("Shop", ["x|y|1"]), folder("Shop copy", ["x|z|1"])], existing: []).count == 2)
    #expect(CopyGrouper.group([folder("a/site", files), folder("b/site", ["z|1", "w|2"])], existing: []).count == 2)
}

@Test func existingMembersStayTogetherBelowThreshold() {
    var first = CopyGrouper.group([folder("Shop", files), folder("Prototype", files)], existing: [])
    first[0].pinnedCopyID = first[0].copies[0].id
    let second = CopyGrouper.group([folder("Shop", ["q|1"]), folder("Prototype", files)], existing: first)
    #expect(second.count == 1 && second[0].id == first[0].id)
    #expect(second[0].copies.map(\.id) == first[0].copies.map(\.id))
    #expect(second[0].pinnedCopyID == first[0].pinnedCopyID)
}
