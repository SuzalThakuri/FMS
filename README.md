<div align="center">
  <img src="Resources/icon.png" width="128" alt="FMS app icon: a stack of folders with the front one highlighted">
  <h1>FMS</h1>
  <p><strong>Know which copy of a project you're working in, and what changed in each one.</strong></p>
  <p>
    <img src="https://img.shields.io/badge/macOS-15%2B-blue" alt="Requires macOS 15 or later">
    <img src="https://img.shields.io/badge/Swift-6-orange" alt="Written in Swift 6">
    <img src="https://img.shields.io/badge/dependencies-none-brightgreen" alt="No third-party dependencies">
  </p>
</div>

FMS is a native Mac app for anyone whose projects end up as `Shop`, `Shop copy`, `Shop copy 2` and `Shop-old`. It finds those folders, groups them, shows which one is current, and keeps a history of what changed.

It works on your folders where they already are. Nothing is imported or uploaded.

## Contents

- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
- [Usage](#usage)
- [How it works](#how-it-works)
- [Your data and safety](#your-data-and-safety)
- [Limitations](#limitations)
- [Development](#development)
- [License](#license)

## Features

- **Finds copies for you.** Related folders are grouped into one project, even when they're in different places.
- **Shows the current copy.** Each copy is marked Current, Older, Identical or Archived. You can choose the current one yourself.
- **Keeps a timeline.** FMS saves a snapshot after you stop editing. You can add notes to snapshots and restore one as a new folder.
- **Compares any two copies.** See which files were added, removed or changed, down to the line.
- **Manages files.** Browse, create, rename, move, duplicate, archive and trash, with undo.
- **Stays out of the way.** A menu bar item gives quick access to your current copies.

## Requirements

- macOS 15 or later
- Apple's Command Line Tools with Swift 6 (full Xcode isn't needed)

If you don't have the Command Line Tools:

```sh
xcode-select --install
```

## Installation

There's no prebuilt download yet, so build the app from source:

```sh
git clone https://github.com/SuzalThakuri/FMS.git
cd FMS
./scripts/build-app.sh
cp -R FMS.app /Applications/
```

The app is signed for local use only and isn't notarized by Apple. Build it on the Mac where you'll use it.

## Usage

1. Open FMS and follow the welcome screen.
2. Turn on **Full Disk Access** for FMS in **System Settings > Privacy & Security**. You can continue without it, but some folders may be missing.
3. Pick a project in the sidebar:
   - **Copies** shows every copy and which one is current.
   - **History** shows what changed in a copy over time.
   - **Compare** shows the differences between two copies.

You can change the editor, the quiet time before a snapshot, and the history limits in **Settings**.

### File browser shortcuts

| Action | Shortcut |
| --- | --- |
| New folder | <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>N</kbd> |
| Rename | <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>R</kbd> |
| Duplicate | <kbd>⌘</kbd> <kbd>D</kbd> |
| Move to another folder | <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>M</kbd> |
| Archive | <kbd>⌃</kbd> <kbd>⌘</kbd> <kbd>A</kbd> |
| Move to Trash | <kbd>⌘</kbd> <kbd>⌫</kbd> |
| Open in your editor | <kbd>⌘</kbd> <kbd>E</kbd> |
| Show in Finder | <kbd>⌘</kbd> <kbd>R</kbd> |

## How it works

- **Finding projects:** FMS scans your home folder for signs of a project, such as `.git`, `package.json`, `pyproject.toml` or `index.html`, and for folders with similar names side by side.
- **Grouping copies:** folders belong together when they share git history or enough of the same files. A similar name alone isn't enough. You can merge or split projects by hand.
- **Choosing the current copy:** it's the one with the newest edit to your own files, unless you chose one. Folders such as `node_modules`, `.git` and build output are ignored.
- **Saving history:** a snapshot is saved after 10 minutes without changes. Files are stored once by content using APFS clones, so unchanged data takes little extra space.

## Your data and safety

| What | Where |
| --- | --- |
| History and settings | `~/Library/Application Support/FMS` |
| Archived folders | `~/FMS Archive` |

- Archive and Trash ask first, and file actions can be undone from **Activity**.
- Moving, renaming and restoring never replace an existing item.
- History is limited to 90 days and 1 GB by default. The oldest snapshots are deleted first; those with notes, and the newest of each copy, are kept.
- Snapshots pause when less than 3 GB of disk space is free.

> [!IMPORTANT]
> Snapshots are stored on the same Mac as your projects. FMS doesn't replace a backup.

## Limitations

- Changes made before you installed FMS can't be replayed. For those, compare copies or look at a project's git commits.
- Snapshots don't include `node_modules`, `.git`, build output, empty folders or symbolic links.
- Line-by-line changes are shown for text files up to 2 MB. Other files show only their size and date.
- Automatic history covers your home folder, not external drives.
- Files that are only in iCloud aren't downloaded, compared or saved.

## Development

```sh
swift build    # build
swift test     # run the tests
```

Two tests need a second disk and are skipped by default. This one creates its own temporary disk image:

```sh
FMS_TEST_DISK_IMAGE=1 swift test --filter betweenTwoDisks
```

To try the app without touching your real folders, point it at a test folder:

```sh
open -n --env FMS_TEST_HOME=/path/to/test-folder FMS.app
```

### Project structure

```text
Sources/
  FMSCore/    Scanning, grouping, snapshots, comparing, file actions and storage
  FMS/        SwiftUI app
Tests/        Swift Testing suites
scripts/      App bundle and icon scripts
docs/         Design and implementation notes
```

The app uses only Apple frameworks, the system SQLite library and the `git` that comes with the Command Line Tools.

Bug reports and suggestions are welcome in [Issues](https://github.com/SuzalThakuri/FMS/issues). For code changes, add a test for any new behaviour and run `swift test` before opening a pull request.

## License

No license has been chosen yet, so all rights are reserved.
