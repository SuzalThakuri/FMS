import FMSCore
import Foundation

// Plain functions behind the history and compare screens.

struct HistoryDay: Identifiable, Equatable {
    var id: Date
    var snapshots: [Snapshot]
}

/// `snapshots` must be newest first, as the model keeps them.
func historyDays(_ snapshots: [Snapshot], calendar: Calendar = .current) -> [HistoryDay] {
    snapshots.reduce(into: []) { days, snapshot in
        let day = calendar.startOfDay(for: snapshot.date)
        if days.last?.id == day { days[days.count - 1].snapshots.append(snapshot) } else { days.append(HistoryDay(id: day, snapshots: [snapshot])) }
    }
}

func historyDayTitle(_ day: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    if calendar.isDate(day, inSameDayAs: now) { return "Today" }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) { return "Yesterday" }
    let style = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide)
    return day.formatted(calendar.isDate(day, equalTo: now, toGranularity: .year) ? style : style.year())
}

func historyCount(_ n: Int, _ noun: String) -> String { "\(n.formatted()) \(noun)\(n == 1 ? "" : "s")" }

func historySummary(_ s: Snapshot, isOldest: Bool) -> String {
    guard isOldest else { return "\(s.modified.formatted()) changed, \(s.added.formatted()) added, \(s.removed.formatted()) removed" }
    // Old snapshots are deleted to save space, so the oldest one left isn't always the first.
    let isFirst = s.added == s.fileCount && s.modified == 0 && s.removed == 0
    return "\(isFirst ? "First snapshot" : "Oldest snapshot still kept"), \(historyCount(s.fileCount, "file"))"
}

/// "4 files changed, 1 added", leaving out zeros.
func historySentence(_ changes: [FileChange]) -> String {
    let counts = [(FileChange.Kind.modified, "changed"), (.added, "added"), (.removed, "removed")]
        .map { kind, word in (changes.count { $0.kind == kind }, word) }.filter { $0.0 > 0 }
    guard let first = counts.first else { return "No differences" }
    return (["\(historyCount(first.0, "file")) \(first.1)"] + counts.dropFirst().map { "\($0.0.formatted()) \($0.1)" }).joined(separator: ", ")
}

func historyFilter(_ changes: [FileChange], kind: FileChange.Kind?, text: String) -> [FileChange] {
    let text = text.trimmingCharacters(in: .whitespaces)
    return changes.filter { (kind == nil || $0.kind == kind) && (text.isEmpty || $0.path.localizedCaseInsensitiveContains(text)) }
}

/// The most recently edited older copy against the current one. Nil with fewer than two copies.
func historyDefaultPair(_ copies: [ProjectCopy]) -> (old: ProjectCopy, new: ProjectCopy)? {
    let recent = copies.sorted { ($0.lastEdit ?? .distantPast) > ($1.lastEdit ?? .distantPast) }
    guard let new = recent.first(where: { $0.status == .current }) ?? recent.first else { return nil }
    let others = recent.filter { $0.id != new.id }
    return (others.first { $0.status == .older } ?? others.first).map { ($0, new) }
}

/// Adds the location when two copies share a name.
func historyCopyLabel(_ copy: ProjectCopy, among copies: [ProjectCopy]) -> String {
    copies.count { $0.name == copy.name } > 1 ? "\(copy.name) in \((copy.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)" : copy.name
}

/// "Shop old", "Shop old 2"…: endings the project grouping recognises, so the restored folder joins its project.
func historyFreeName(for name: String, isTaken: (String) -> Bool) -> String {
    let base = name + " old"
    guard isTaken(base) else { return base }
    return (2...).lazy.map { "\(base) \($0)" }.first { !isTaken($0) }!
}

/// A diff made ready to show: long and invisible things are explained instead of drawn.
struct HistoryDiff: Sendable, Equatable {
    enum Row: Sendable, Equatable { case line(DiffLine), gap(Int), note(String) }
    private(set) var rows: [Row] = []
    /// Widest line in characters, so the lazy list can scroll sideways without measuring every row.
    private(set) var columns = 0
    /// Only spaces, blank lines or line endings differ.
    private(set) var isSpacingOnly = false
    static let longestLine = 2_000
    static let finalBreakNote = "The words on the line above are the same. Only the invisible line break at the end of the file is different."

    init(_ lines: [DiffLine]) {
        // Without a final line break, the last line comes back as removed and added again with the same text.
        let start = (lines.lastIndex { $0.kind == .context || $0.kind == .hunk } ?? -1) + 1
        let removed = lines[start...].filter { $0.kind == .removed }, added = lines[start...].filter { $0.kind == .added }
        var before = Array(lines[..<start]), same: DiffLine?, after: [DiffLine] = []
        if let last = removed.last, let i = added.firstIndex(where: { $0.text == last.text }) {
            before += removed.dropLast() + added[..<i]
            same = DiffLine(kind: .context, oldNumber: last.oldNumber, newNumber: added[i].newNumber, text: last.text)
            after = Array(added[(i + 1)...])
        } else if let last = added.last, let i = removed.lastIndex(where: { $0.text == last.text }) {
            before += removed[..<i] + added.dropLast()
            same = DiffLine(kind: .context, oldNumber: removed[i].oldNumber, newNumber: last.newNumber, text: last.text)
            after = Array(removed[(i + 1)...])
        } else {
            before = lines
        }

        for (i, line) in before.enumerated() {
            if line.kind == .hunk {
                let next = i + 1 < before.count ? before[i + 1] : same
                if let n = next?.newNumber ?? next?.oldNumber, i > 0 || n > 1 { rows.append(.gap(n)) }
            } else { append(line) }
        }
        if let same {
            append(same)
            rows.append(.note(Self.finalBreakNote))
        }
        after.forEach { append($0) }

        func words(_ kind: DiffLine.Kind) -> String { (before + after).filter { $0.kind == kind }.map(\.text).joined().filter { !$0.isWhitespace } }
        isSpacingOnly = (before + after).contains { $0.kind == .added || $0.kind == .removed } && words(.added) == words(.removed)
    }

    private mutating func append(_ line: DiffLine) {
        var line = line
        if line.text.hasSuffix("\r") { line.text.removeLast() }
        if line.text.utf8.count > Self.longestLine { line.text = line.text.prefix(Self.longestLine) + "… (rest of this long line not shown)" }
        line.text = line.text.replacingOccurrences(of: "\t", with: "    ")
        // Anything beyond ASCII may be drawn double width.
        columns = max(columns, line.text.unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 1 : 2) })
        rows.append(.line(line))
    }
}
