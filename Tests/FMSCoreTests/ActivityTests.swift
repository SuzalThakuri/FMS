import Foundation
import Testing
@testable import FMS
@testable import FMSCore

private func op(_ kind: FileOperation.Kind, _ from: String, _ to: String, date: Date = Date()) -> FileOperation {
    FileOperation(kind: kind, source: URL(fileURLWithPath: from), destination: URL(fileURLWithPath: to), date: date)
}

@Test func activitySentencesArePlain() {
    #expect(activitySentence(op(.rename, "/x/Shop", "/x/Store")) == "Renamed Shop to Store")
    #expect(activitySentence(op(.create, "/x/New", "/x/New")) == "Created the folder New")
    #expect(activitySentence(op(.move, "/x/Shop", "/y/Shop")) == "Moved Shop to /y")
    #expect(activitySentence(op(.duplicate, "/x/Shop", "/x/Shop copy")) == "Duplicated Shop as Shop copy")
    #expect(activitySentence(op(.archive, "/x/Shop", "/a/Shop")) == "Archived Shop")
    #expect(activitySentence(op(.trash, "/x/Shop", "/t/Shop 2")) == "Moved Shop to the Trash")
    #expect(activityUndoEffect(op(.duplicate, "/x/Shop", "/x/Shop copy")) == "Moves “Shop copy” from /x to the Trash.")
    #expect(activityUndoEffect(op(.trash, "/x/Shop", "/t/Shop 2")) == "Puts “Shop” back in /x.")
}

@Test func activityIsNewestFirstAndGroupedByDay() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "Asia/Kathmandu"))
    let noon = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 5, hour: 12)))
    let ops = [-86_400.0, 0, -60].map { op(.rename, "/x/a", "/x/b", date: noon.addingTimeInterval($0)) }
    let days = activityDays(ops, calendar: calendar)
    #expect(days.map(\.operations) == [[ops[1], ops[2]], [ops[0]]])
    #expect(activityDays([]).isEmpty)
}

@Test func menuListsCurrentCopiesByLastEdit() {
    func project(_ name: String, _ age: TimeInterval, _ status: CopyStatus = .current) -> Project {
        Project(name: name, copies: [ProjectCopy(url: URL(fileURLWithPath: "/x/\(name)"), lastEdit: Date(timeIntervalSince1970: age), status: status)])
    }
    let recent = activityRecentCopies([project("a", 1), project("b", 3), project("c", 9, .archived), project("d", 2)], limit: 2)
    #expect(recent.map(\.project.name) == ["b", "d"])
}

@Test func settingsRejectBadOrTooSmallNumbers() throws {
    let us = Locale(identifier: "en_US")
    #expect(settingsWhole("10", in: 1...1440, locale: us) == 10)
    for bad in ["", "0", "-3", "1.5", "12abc", "nan"] { #expect(settingsWhole(bad, in: 1...1440, locale: us) == nil, "\(bad)") }
    #expect(settingsNumber("1,5", in: 0...10, locale: Locale(identifier: "de_DE")) == 1.5)

    var draft = SettingsDraft(StorageLimits())
    #expect(try draft.limits().get() == StorageLimits())
    draft.days = "1"; draft.size = settingsText(0.1); draft.free = "1"
    let smallest = try draft.limits().get()
    #expect(smallest.maxAgeDays == 1 && smallest.maxBytes == 100_000_000 && smallest.minimumFreeBytes == 1_000_000_000)
    for keyPath in [\SettingsDraft.days, \.size, \.free] {
        var bad = draft
        bad[keyPath: keyPath] = "0"
        #expect((try? bad.limits().get()) == nil)
    }
}

@Test func settingsWarnBeforeDeletingHistory() {
    let old = StorageLimits()
    var new = old
    new.maxAgeDays = 200; new.maxBytes *= 2; new.minimumFreeBytes = 1_000_000_000
    #expect(settingsRemovalWarning(from: old, to: new) == nil)
    new.maxAgeDays = 7
    #expect(settingsRemovalWarning(from: old, to: new)?.hasPrefix("Snapshots older than 7 days will be deleted.") == true)
    new = old
    new.maxBytes = 200_000_000
    #expect(settingsRemovalWarning(from: old, to: new)?.contains("with a note") == true)
}
