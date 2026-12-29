# Interface contract

Spec: `docs/superpowers/specs/2026-12-29-fms-design.md`. Read it, `AppModel.swift`, `Theme.swift`, `FMSApp.swift` and `Models.swift` first.

## Rules for every task
- Replace only the stub views your task names. New files must be prefixed with your view's name. Don't edit shared files; report a needed change.
- Native SwiftUI for macOS 15, no packages, no Xcode (so no `#Preview` or asset catalogs). System fonts, semantic colours, SF Symbols, light and dark.
- Views call `AppModel` only, never the engine or `FileManager` for changes. Slow reads happen off the main thread, in `.task(id:)`, and cancel when the view goes away.
- Modern and calm: clear hierarchy, generous space, `card()` and `StatusBadge`, one prominent action per screen, small purposeful animation that respects Reduce Motion.
- The user isn't technical. Use plain, specific words ("4 files changed"), sentence case, and say what will happen before it does.
- Every screen handles loading, empty, error and long-name states. Middle-truncate paths, with the full path in `.help`.
- Accessibility: labels on icon-only buttons, full keyboard use, status never by colour alone.
- Archive and Trash always confirm, naming the folder and saying where it goes. Disable actions while `model.isWorking`.
- Large lists stay lazy. Never build text for thousands of rows at once.
- Check with a clean build and the full `swift test`. Don't launch the app or take screenshots of the user's screen; the orchestrator does visual checks. You may render a view offscreen with `NSHostingView` from a temporary test you don't commit.
- Commit on your branch, then report: branch, commit, test result, shared changes needed, concerns.

## U1 `SidebarView`, `FileBrowserView`
- Sidebar: Files, Activity, then projects with copy count and the current copy's name. `.searchable` filters projects by project, copy name or path. Scan progress and a Rescan button at the bottom. Context menu: rename, merge into another project.
- Browser: breadcrumb path, back/forward/up, shortcuts (Home, Desktop, Documents, Downloads, Developer when present, external drives), sortable `Table` with icon, name, status badge for known copies, date modified, size (files only), kind. Hidden files toggle. Filter field for the current folder.
- Double-click or Return opens folders in place and files in their app. Context menu, toolbar and shortcuts: New folder, Rename, Duplicate, Move to… (folder picker), Archive, Move to Trash, Show in Finder, Open in editor, Show project. Dragging onto a folder moves the item.
- Refresh after actions and when the app becomes active. A folder that needs permission explains how to allow access.

## U2 `ProjectView`
- Header: project name, a one-sentence summary ("You're working in Shop copy, edited 2 hours ago"), and a segmented control: Copies, History, Compare. History and Compare show `HistoryView(project:)` and `CompareView(project:)`.
- Copies: the current copy as a large card, others in an adaptive grid. Each shows badge, name, path, last edit, file count, size, latest snapshot summary, and any `copyProblems` text.
- Actions: Open in editor, Show in Finder, Save snapshot now (with optional note), Make this the current copy / Go back to automatic, Rename, Duplicate, Archive, Move to Trash, Split into its own project. Archived copies offer Show in Finder and Move out of archive (`move`).

## U3 `HistoryView`, `CompareView` (plus shared `HistoryChangesView`)
- History: copy picker, then a timeline grouped by day: time, note, "4 changed, 1 added, 0 removed". Selecting one shows its files and, for a file, a line diff. Actions: edit note, compare with now, restore as a new folder (pick a parent, suggest a free name, then offer Show in Finder). Label the first snapshot "First snapshot" instead of listing it as additions. Git commits appear as a separate, clearly labelled section.
- Compare: two copy pickers with swap (default: newest older copy against current), counts, filter by kind and name, file list, and the same diff view. Say plainly when copies are identical.
- Diff: line numbers, plus/minus signs as well as colour, monospaced, horizontally scrollable, lazy. Binary or large files show sizes and dates instead.

## U4 `OnboardingView`, `SettingsView`, `MenuBarView`, `ActivityView`, app icon
- Onboarding: what the app does, that it works on folders in place and uploads nothing, the Full Disk Access step (open `x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles`, detect it when the app becomes active, note that a relaunch may be needed), and Continue without it. Ends with `finishOnboarding()`.
- Settings: General (editor app picker, quiet minutes), History (age, size cap, minimum free space, space used, a warning when `historyNeedsAttention`), Access.
- Menu bar: open FMS, the most recently edited current copies with Open in editor, Save snapshot of each, Rescan, Quit.
- Activity: recent operations in plain words with Undo, and undone ones marked.
- Icon: draw with a script `scripts/make-icon.swift` (AppKit), output `Resources/AppIcon.icns`. Stacked folders with one highlighted.
