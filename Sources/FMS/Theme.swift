import FMSCore
import SwiftUI

/// Shared look. Views use these instead of their own colours, spacing or badges.
enum Theme {
    static let gap: CGFloat = 12
    static let padding: CGFloat = 20
    static let radius: CGFloat = 12
}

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
        case .current: .green
        case .older: .orange
        case .identical: .blue
        case .archived: .secondary
        }
    }
}

extension FileChange.Kind {
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .added: "plus.circle.fill"
        case .removed: "minus.circle.fill"
        case .modified: "pencil.circle.fill"
        }
    }
    var color: Color {
        switch self {
        case .added: .green
        case .removed: .red
        case .modified: .orange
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
