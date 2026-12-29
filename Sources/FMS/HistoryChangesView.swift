import AppKit
import FMSCore
import SwiftUI

/// Loads something for `key` and only ever shows the result that belongs to the current key.
struct HistoryLoader<Key: Hashable, Value, Content: View>: View {
    private struct Attempt: Hashable { var key: Key; var number: Int }
    let key: Key
    let waiting: String
    let load: @MainActor () async throws -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var loaded: (attempt: Attempt, result: Result<Value, any Error>)?
    @State private var number = 0

    var body: some View {
        let attempt = Attempt(key: key, number: number)
        ZStack {
            if let loaded, loaded.attempt == attempt {
                switch loaded.result {
                case .success(let value): content(value).id(attempt)
                case .failure(let error):
                    ContentUnavailableView {
                        Label("Couldn't show this", systemImage: "exclamationmark.triangle")
                    } description: { Text(error.localizedDescription) } actions: { Button("Try Again") { number += 1 } }
                }
            } else { HistoryWaiting(text: waiting) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: attempt) {
            let result: Result<Value, any Error>
            do { result = .success(try await load()) } catch { result = .failure(error) }
            if !Task.isCancelled { loaded = (attempt, result) }
        }
    }
}

/// Stays blank for a moment, so quick loads don't flash a spinner.
struct HistoryWaiting: View {
    let text: String
    @State private var isShown = false

    var body: some View {
        ProgressView(text).opacity(isShown ? 1 : 0)
            .task { if (try? await Task.sleep(for: .milliseconds(250))) != nil { isShown = true } }
    }
}

/// Counts, filters, the changed files, and the selected file's changes. Needs a bounded height, so not inside a ScrollView.
struct HistoryChangesView: View {
    let comparison: Comparison
    /// Completes the headline, such as "in “Shop copy” compared with “Shop”".
    let context: String
    let oldName: String
    let newName: String
    @State private var kind: FileChange.Kind?
    @State private var text = ""
    @State private var selection: FileChange.ID?

    var body: some View {
        let shown = historyFilter(comparison.changes, kind: kind, text: text)
        let selected = shown.first { $0.id == selection } ?? shown.first { $0.kind == .modified } ?? shown.first
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(historySentence(comparison.changes)).font(.title3.weight(.semibold))
                    Text(context).foregroundStyle(.quiet).lineLimit(2).help(context)
                }
                .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                ViewThatFits(in: .horizontal) {
                    HStack { kinds.pickerStyle(.segmented); field.frame(minWidth: 140, maxWidth: 260) }
                    HStack { kinds.pickerStyle(.menu); field }
                }
            }
            .padding(.horizontal, Theme.padding).padding(.vertical, Theme.gap)
            Divider()
            if let selected {
                GeometryReader { area in
                    if area.size.width > 760 {
                        HSplitView {
                            files(shown, selected).frame(minWidth: 220, idealWidth: 280, maxWidth: 420)
                            diff(selected).frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else {
                        VSplitView {
                            files(shown, selected).frame(minHeight: 90, idealHeight: 150)
                            diff(selected).frame(maxWidth: .infinity, minHeight: 140, maxHeight: .infinity)
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("No matching files", systemImage: "line.3.horizontal.decrease.circle")
                } description: { Text("Nothing here fits this filter.") } actions: { Button("Show All Files") { kind = nil; text = "" } }
            }
        }
    }

    private var kinds: some View {
        Picker("Show", selection: $kind) {
            Text("All \(comparison.changes.count)").tag(FileChange.Kind?.none)
            ForEach([FileChange.Kind.modified, .added, .removed], id: \.self) { kind in
                Text("\(kind.title) \(comparison.changes.count { $0.kind == kind })").tag(Optional(kind))
            }
        }
        .labelsHidden().fixedSize()
    }

    private var field: some View {
        TextField("Filter by name", text: $text).textFieldStyle(.roundedBorder)
    }

    private func files(_ shown: [FileChange], _ selected: FileChange) -> some View {
        List(shown, selection: Binding(get: { selected.id }, set: { selection = $0 })) { change in
            HStack(spacing: 8) {
                Image(systemName: change.kind.symbol).foregroundStyle(change.kind.color)
                VStack(alignment: .leading, spacing: 1) {
                    Text(change.name).lineLimit(1).truncationMode(.middle)
                    if !change.folder.isEmpty { Text(change.folder).font(.caption).foregroundStyle(.quiet).lineLimit(1).truncationMode(.middle) }
                }
                Spacer(minLength: 4)
                Text(change.kind.title).font(.caption).foregroundStyle(.quiet)
            }
            .help(change.path)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(change.path), \(change.kind.title)")
        }
        .accessibilityLabel("Changed files")
    }

    private func diff(_ change: FileChange) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Label(change.path, systemImage: change.kind.symbol).font(.headline)
                    .lineLimit(1).truncationMode(.middle).help(change.path)
                    .accessibilityLabel("\(change.path), \(change.kind.title)")
                Group {
                    switch change.kind {
                    case .added: Text("This file is only in \(newName).")
                    case .removed: Text("This file is only in \(oldName).")
                    case .modified: HStack(spacing: Theme.gap) { // separate, so a long first name can't push out the second
                        Text("− only in \(oldName)").foregroundStyle(Theme.red).help(oldName)
                        Text("+ only in \(newName)").foregroundStyle(Theme.green).help(newName)
                    }
                    .truncationMode(.middle)
                    }
                }
                .font(.caption).foregroundStyle(.quiet).lineLimit(2)
            }
            .padding(.horizontal, Theme.padding).padding(.vertical, 10)
            Divider()
            HistoryDiffView(change: change, comparison: comparison, oldName: oldName, newName: newName)
        }
    }
}

private extension FileChange {
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
}

private struct HistoryDiffView: View {
    let change: FileChange
    let comparison: Comparison
    let oldName: String
    let newName: String
    @Environment(AppModel.self) private var model
    private static let letter = ("0" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)]).width

    var body: some View {
        HistoryLoader(key: change, waiting: "Reading the file…") { try await Self.diff(change, comparison, model) } content: { diff in
            if let diff, !diff.rows.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    if diff.isSpacingOnly, change.kind == .modified {
                        Label("The words are the same. Only spaces, blank lines or invisible line endings are different.", systemImage: "info.circle")
                            .font(.callout).padding(.horizontal, Theme.padding).padding(.vertical, 8)
                        Divider()
                    }
                    lines(diff)
                }
            } else if diff != nil {
                ContentUnavailableView("Nothing to show", systemImage: "doc", description: Text(change.kind == .modified
                    ? "This file's contents now match. It may have been edited again since the comparison."
                    : "This file is empty."))
            } else { facts }
        }
    }

    nonisolated private static func diff(_ change: FileChange, _ comparison: Comparison, _ model: AppModel) async throws -> HistoryDiff? {
        try await model.lines(for: change, in: comparison).map(HistoryDiff.init)
    }

    private func lines(_ diff: HistoryDiff) -> some View {
        let numbers = diff.rows.reduce(0) { widest, row in
            if case .line(let line) = row { max(widest, line.oldNumber ?? 0, line.newNumber ?? 0) } else { widest }
        }
        let numberWidth = CGFloat(max(3, String(numbers).count)) * Self.letter
        return GeometryReader { area in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(diff.rows.indices, id: \.self) { i in
                        switch diff.rows[i] {
                        case .line(let line): row(line, numberWidth)
                        case .gap(let n): aside("Unchanged lines hidden. Continues at line \(n).", "ellipsis")
                        case .note(let text): aside(text, "info.circle")
                        }
                    }
                }
                .frame(width: max(area.size.width, CGFloat(diff.columns + 3) * Self.letter + numberWidth * 2 + 40), alignment: .leading)
                .frame(minHeight: area.size.height, alignment: .top)
            }
            .background(.background)
        }
    }

    private func row(_ line: DiffLine, _ numberWidth: CGFloat) -> some View {
        let (sign, color, word): (String, Color, String) = switch line.kind {
        case .added: ("+", Theme.green, "Added, ")
        case .removed: ("−", Theme.red, "Removed, ")
        case .context, .hunk: (" ", .clear, "")
        }
        return HStack(spacing: 8) {
            Group {
                Text(line.oldNumber.map(String.init) ?? "").frame(width: numberWidth, alignment: .trailing)
                Text(line.newNumber.map(String.init) ?? "").frame(width: numberWidth, alignment: .trailing)
            }
            .foregroundStyle(.quiet)
            Text(sign).fontWeight(.bold).foregroundStyle(color)
            Text(line.text).fixedSize().textSelection(.enabled)
        }
        .font(.system(size: 12, design: .monospaced)).lineLimit(1)
        .padding(.leading, 8).padding(.vertical, 1.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.13))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(word)line \(line.newNumber ?? line.oldNumber ?? 0): \(line.text)")
    }

    private func aside(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.caption).foregroundStyle(.quiet)
            .padding(.horizontal, Theme.gap).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4))
    }

    /// For pictures, documents and very large files.
    private var facts: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.gap) {
                Label("This kind of file can't be shown line by line", systemImage: "doc.richtext").font(.headline)
                Text("It's either not plain text, such as a picture, or very large.").foregroundStyle(.quiet)
                Grid(alignment: .leading, horizontalSpacing: Theme.padding, verticalSpacing: 8) {
                    if let size = change.oldSize { fact(oldName, size, change.oldModified) }
                    if let size = change.newSize { fact(newName, size, change.newModified) }
                }
            }
            .card().padding(Theme.padding).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func fact(_ name: String, _ size: Int64, _ date: Date?) -> some View {
        GridRow {
            Text(name.prefix(1).uppercased() + name.dropFirst()).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(name)
            Text(formatted(bytes: size)).monospacedDigit()
            if let date { Text("Edited \(date.formatted(date: .abbreviated, time: .shortened))").foregroundStyle(.quiet) }
        }
    }
}
