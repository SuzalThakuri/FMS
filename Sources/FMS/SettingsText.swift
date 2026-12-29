import FMSCore
import Foundation

// Plain functions that check what is typed into Settings.

/// A typed number inside `range`, or nil. "12abc" is not 12.
func settingsNumber(_ text: String, in range: ClosedRange<Double>, locale: Locale = .current) -> Double? {
    let formatter = NumberFormatter()
    formatter.locale = locale
    formatter.numberStyle = .decimal
    guard let value = formatter.number(from: text.trimmingCharacters(in: .whitespaces))?.doubleValue, range.contains(value) else { return nil }
    return value
}

func settingsWhole(_ text: String, in range: ClosedRange<Int>, locale: Locale = .current) -> Int? {
    let value = settingsNumber(text, in: Double(range.lowerBound)...Double(range.upperBound), locale: locale)
    return value.flatMap { $0 == $0.rounded() ? Int($0) : nil }
}

func settingsText(_ value: Double) -> String { value.formatted(.number.grouping(.never).precision(.fractionLength(0...3))) }

/// The history limits as typed: whole days and gigabytes.
struct SettingsDraft: Equatable {
    var days = "", size = "", free = ""

    init(_ limits: StorageLimits) {
        days = settingsText(Double(limits.maxAgeDays))
        size = settingsText(Double(limits.maxBytes) / 1e9)
        free = settingsText(Double(limits.minimumFreeBytes) / 1e9)
    }

    /// The limits, or what is wrong with the first bad field.
    func limits(locale: Locale = .current) -> Result<StorageLimits, SettingsProblem> {
        guard let days = settingsWhole(days, in: 1...36_500, locale: locale) else {
            return .failure(SettingsProblem(message: "Keep history for a whole number of days, 1 or more."))
        }
        guard let size = settingsNumber(size, in: 0.1...100_000, locale: locale) else {
            return .failure(SettingsProblem(message: "History needs at least \(settingsText(0.1)) GB (100 MB)."))
        }
        guard let free = settingsNumber(free, in: 1...100_000, locale: locale) else {
            return .failure(SettingsProblem(message: "Leave at least 1 GB of your Mac free."))
        }
        var limits = StorageLimits()
        limits.maxAgeDays = days
        limits.maxBytes = Int64((size * 1e9).rounded())
        limits.minimumFreeBytes = Int64((free * 1e9).rounded())
        return .success(limits)
    }
}

struct SettingsProblem: Error, Equatable { var message: String }

/// What applying `new` could delete. Nil when nothing would be.
func settingsRemovalWarning(from old: StorageLimits, to new: StorageLimits) -> String? {
    var parts: [String] = []
    if new.maxAgeDays < old.maxAgeDays { parts.append("Snapshots older than \(historyCount(new.maxAgeDays, "day")) will be deleted.") }
    if new.maxBytes < old.maxBytes { parts.append("If history takes more than \(formatted(bytes: new.maxBytes)), the oldest snapshots will be deleted until it fits.") }
    guard !parts.isEmpty else { return nil }
    return (parts + ["Snapshots with a note and the latest snapshot of each copy are kept. Your folders aren't touched. Deleted snapshots can't be brought back."]).joined(separator: " ")
}

extension AppSettings {
    /// Until an editor is chosen, folders open in Finder, and the button says so.
    var openTitle: String { editorPath == nil ? "Open in Finder" : "Open in Editor" }
}
