import FMSCore
import SwiftUI

/// Shared look. Views use these instead of their own colours, spacing or badges.
enum Theme {
    static let gap: CGFloat = 12
    static let padding: CGFloat = 20
    static let radius: CGFloat = 12

    // The system colours are too pale for text in light mode (green is about 2:1). These reach WCAG AA, 4.5:1, even on their own tint.
    static let green = color(light: 0x166B2C, dark: 0x4ADE6A)
    static let orange = color(light: 0x934000, dark: 0xFFA640)
    static let blue = color(light: 0x0057B8, dark: 0x6CB4FF)
    static let red = color(light: 0xB3201A, dark: 0xFF9C95)
    static let gray = color(light: 0x555558, dark: 0xB4B4B8)

    private static func color(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

/// For supporting text. The system's `.secondary` is only about 4:1 in light mode; this passes WCAG AA and still adapts to selected rows.
struct QuietStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle { HierarchicalShapeStyle.primary.opacity(0.75) }
}

extension ShapeStyle where Self == QuietStyle { static var quiet: QuietStyle { QuietStyle() } }

extension CopyStatus {
    var title: String {
        switch self {
        case .current: "Current"
        case .older: "Older"
        case .identical: "Identical"
        case .archived: "Archived"
        }
    }
    var symbol: String {
        switch self {
        case .current: "checkmark.circle.fill"
        case .older: "clock"
        case .identical: "equal.circle"
        case .archived: "archivebox"
        }
    }
    var color: Color {
        switch self {
        case .current: Theme.green
        case .older: Theme.orange
        case .identical: Theme.blue
        case .archived: Theme.gray
        }
    }
    /// For someone who hasn't met these words before.
    var explanation: String {
        switch self {
        case .current: "The copy you're working in: the one with the newest edit, or the one you chose."
        case .older: "Its files differ from the current copy's."
        case .identical: "Its files are exactly the same as the current copy's."
        case .archived: "Put away in the archive folder. Nothing in it was deleted."
        }
    }
}

extension FileChange.Kind {
    var title: String { self == .modified ? "Changed" : rawValue.capitalized }
    var symbol: String {
        switch self {
        case .added: "plus.circle.fill"
        case .removed: "minus.circle.fill"
        case .modified: "pencil.circle.fill"
        }
    }
    var color: Color {
        switch self {
        case .added: Theme.green
        case .removed: Theme.red
        case .modified: Theme.orange
        }
    }
}

/// Icon and word together, so status never depends on colour alone.
struct StatusBadge: View {
    let status: CopyStatus
    /// An "older" copy edited after the pinned current one: calling it Older would mislead.
    var isNewer = false
    var body: some View {
        Label(isNewer ? "Newer edit" : status.title, systemImage: status.symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(status.color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(status.color.opacity(0.14), in: .capsule)
            .background(Color(nsColor: .textBackgroundColor), in: .capsule) // stays readable on a selected row
            .help(isNewer ? "Edited after the copy you chose as current." : status.explanation)
    }
}

extension View {
    func card() -> some View {
        padding(Theme.padding)
            .background(.background.secondary, in: .rect(cornerRadius: Theme.radius))
            .overlay { RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(.separator.opacity(0.6)) }
    }
}

func formatted(bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
