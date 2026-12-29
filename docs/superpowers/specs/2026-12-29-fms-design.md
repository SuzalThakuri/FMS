# FMS: a Mac app that shows which project copy is current and what changed

**Goal:** open one window and see, for each project, the copy you're working in, the older copies, and what changed in each over time.

## Works directly on your Mac's storage
- **No uploading or importing:** the app reads your real folders where they already are, and nothing leaves your Mac.
- **Access:** you turn on Full Disk Access once in System Settings. You may need to turn it on again after an app update.
- **Finding projects:** it scans your home folder by itself, skipping system folders, app data and iCloud files that aren't downloaded.

## What you'll see
- **Files:** browse your Mac's folders as in Finder, with badges on project copies.
- **Sidebar:** your projects, with every copy grouped together (e.g. `Shop`, `Shop copy`, `Shop 2`).
- **Project page:** a card per copy, badged **Current**, **Older**, **Identical** or **Archived**, with its last real edit. You can pin a different copy as Current.
- **Timeline:** dated entries such as "4 files changed, 1 added", plus your own notes. Click one to see the changed lines.
- **Compare:** pick any two copies and see files added, removed and changed.
- **Manage:** create, rename, move, duplicate, archive or move to Trash, all on the real folders. Also open in Finder or your editor, add notes, restore an earlier state, and search.

## How it works
- **Grouping:** by similar name, shared file contents and shared git history. You can merge or split a wrong guess.
- **Current:** the copy with the newest edit to your own files, ignoring `node_modules`, `.git` and build output.
- **History:** saves a snapshot once a folder has been quiet for 10 minutes. It uses Mac file clones, so unchanged data takes little extra space.
- **Safety:** nothing is ever permanently deleted or overwritten. Archive and Trash ask first, moves and renames can be undone, and restore always creates a new folder.
- **Disk space:** history is capped at 1 GB, and snapshots pause with a warning if the Mac drops below 3 GB free. `node_modules` and build output are never saved.
- **Limit:** edits made before you install it can't be replayed. For those it shows git history and differences between copies.

## Approach
- **Pick: native SwiftUI app** with SQLite and the built-in `git diff`, no outside packages. A small SwiftUI test app compiled here without Xcode.
- **Passed over:** Electron (heavier, and you have 7.2 GB free) and a git-only tool (misses folders without git).
- **Without full Xcode:** it runs on this Mac but isn't notarized for sharing, and it won't get the newest macOS 26 glass styling.

## Build: I orchestrate 12 agents, each owning separate files
At most 4 agents run at once, and I clear their temporary build files after each stage to save space.
1. **Me first:** set up git in `FMS`, the shared data types and an app shell that builds.
2. **Engine, 5 agents:** scanning and grouping; file actions and undo; snapshots and restore; comparing; database and folder watching.
3. **Interface, 4 agents:** file browser, sidebar and search; project page; timeline and compare; onboarding, settings and menu bar.
4. **Checks, 3 agents:** data-safety tests on throwaway folders; speed on large folders; design and accessibility review.
5. **Me last:** merge after each stage, run every test, try it on copies of real folders, then install `FMS.app`.

## Questions for you (I'll use the default unless you comment)
- Should it cover external drives too? **Default:** you can browse and manage them, but automatic history covers only your home folder.
- Are your projects mostly code, or also design and Office files? **Default:** line-by-line changes for text, and only "changed" with size and date for other files.
- How long should history be kept? **Default:** 90 days within the 1 GB cap, oldest removed first. Snapshots with your notes are kept; if those alone fill the cap, it asks you.
