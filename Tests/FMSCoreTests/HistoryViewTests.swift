import Foundation
import Testing
@testable import FMS
@testable import FMSCore

private func snapshot(_ date: Date, files: Int = 10, added: Int = 0, modified: Int = 0, removed: Int = 0) -> Snapshot {
    Snapshot(copyID: UUID(), date: date, fileCount: files, added: added, modified: modified, removed: removed)
}

private func line(_ kind: DiffLine.Kind, _ old: Int?, _ new: Int?, _ text: String) -> DiffLine {
    DiffLine(kind: kind, oldNumber: old, newNumber: new, text: text)
}

@Test func historyGroupsByDay() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "Asia/Kathmandu"))
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 0, minute: 30)))
    let dates = [now, now.addingTimeInterval(-3600), now.addingTimeInterval(-7200), now.addingTimeInterval(-3 * 86_400)]
    let days = historyDays(dates.map { snapshot($0) }, calendar: calendar)
    #expect(days.map(\.snapshots.count) == [1, 2, 1])
    #expect(historyDayTitle(days[0].id, now: now, calendar: calendar) == "Today")
    #expect(historyDayTitle(days[1].id, now: now, calendar: calendar) == "Yesterday")
    #expect(historyDayTitle(days[2].id, now: now, calendar: calendar).contains("2025"))
    #expect(historyDays([]).isEmpty)
}

@Test func historySummariesArePlain() {
    let s = snapshot(Date(), added: 1, modified: 4)
    #expect(historySummary(s, isOldest: false) == "4 changed, 1 added, 0 removed")
    #expect(historySummary(s, isOldest: true) == "Oldest snapshot still kept, 10 files")
    #expect(historySummary(snapshot(Date(), files: 1, added: 1), isOldest: true) == "First snapshot, 1 file")

    let changes = [FileChange(path: "src/App.js", kind: .modified), FileChange(path: "src/b.js", kind: .added), FileChange(path: "c.txt", kind: .added)]
    #expect(historySentence(changes) == "1 file changed, 2 added")
    #expect(historySentence(Array(changes.dropFirst())) == "2 files added")
    #expect(historyFilter(changes, kind: nil, text: " app").map(\.path) == ["src/App.js"])
    #expect(historyFilter(changes, kind: .added, text: "src").map(\.path) == ["src/b.js"])
    #expect(historyFilter(changes, kind: nil, text: "").count == 3)
}

@Test func compareStartsWithNewestOlderCopyAgainstCurrent() {
    func copy(_ path: String, _ age: Double, _ status: CopyStatus) -> ProjectCopy {
        ProjectCopy(url: URL(fileURLWithPath: path), lastEdit: Date(timeIntervalSince1970: 1000 - age), status: status)
    }
    let pinned = copy("/a/Shop", 50, .current), old = copy("/a/Shop old", 90, .older), newer = copy("/b/Shop", 20, .older), same = copy("/a/Same", 1, .identical)
    let pair = historyDefaultPair([pinned, old, newer, same])
    #expect(pair?.old == newer && pair?.new == pinned)
    #expect(historyDefaultPair([pinned, same])?.old == same)
    #expect(historyDefaultPair([pinned]) == nil && historyDefaultPair([]) == nil)
    #expect(historyCopyLabel(old, among: [pinned, old, newer]) == "Shop old")
    #expect(historyCopyLabel(newer, among: [pinned, old, newer]) == "Shop in /b")
}

@Test func restoredNameIsFreeAndStaysInTheProject() {
    let taken: Set = ["Shop old", "Shop old 2"]
    let name = historyFreeName(for: "Shop", isTaken: taken.contains)
    #expect(name == "Shop old 3")
    #expect(CopyGrouper.normalizedName(name) == CopyGrouper.normalizedName("Shop"))
}

/// Runs the real diff, so this also notices if git's output changes.
private func diff(_ old: String, _ new: String) throws -> HistoryDiff {
    let folder = try makeTempFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try write(old, to: "old", in: folder)
    try write(new, to: "new", in: folder)
    return HistoryDiff(try #require(try Comparer().lineDiff(old: folder.appendingPathComponent("old"), new: folder.appendingPathComponent("new"))))
}

@Test func diffExplainsAMissingFinalLineBreak() throws {
    let note = HistoryDiff.Row.note(HistoryDiff.finalBreakNote)
    #expect(try diff("a\nb", "a\nb\n").rows == [.line(line(.context, 1, 1, "a")), .line(line(.context, 2, 2, "b")), note])
    // The usual case: a line was added after a last line that had no line break.
    #expect(try diff("x\nb", "y\nb\nc\n").rows
        == [.line(line(.removed, 1, nil, "x")), .line(line(.added, nil, 1, "y")), .line(line(.context, 2, 2, "b")), note, .line(line(.added, nil, 3, "c"))])
    #expect(try diff("b\nc\n", "b").rows == [.line(line(.context, 1, 1, "b")), note, .line(line(.removed, 2, nil, "c"))])
    #expect(try !diff("a\n", "b\n").rows.contains(note))
}

@Test func diffExplainsSpacingAndShortensLongLines() throws {
    let endings = try diff("a\r\nb\r\n", "a\nb\n")
    #expect(endings.isSpacingOnly && endings.rows.first == .line(line(.removed, 1, nil, "a")))
    #expect(try diff("if x {\ny\n}\n", "if x {\n\ty\n}\n").isSpacingOnly)
    #expect(try !diff("a\n", "b\n").isSpacingOnly)
    #expect(try diff("a\n", String(repeating: "é", count: 50_000)).columns < 5_000)
    let far = (1...30).map(String.init)
    let rows = try diff(far.joined(separator: "\n") + "\n", (far.dropLast() + ["new"]).joined(separator: "\n") + "\n").rows
    #expect(rows.first == .gap(27))
}
