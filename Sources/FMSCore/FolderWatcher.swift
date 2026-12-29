import CoreServices
import Foundation

/// Reports a watched folder once it has had no changes for `quietPeriod` seconds.
public final class FolderWatcher: Sendable {
    private let core: Core

    public init(quietPeriod: TimeInterval, onQuiet: @escaping @Sendable (URL) -> Void) {
        core = Core(quietPeriod: quietPeriod, onQuiet: onQuiet)
    }

    deinit { core.stop() }

    public func watch(_ folders: [URL]) { core.watch(folders) }

    public func stop() { core.stop() }
}

/// All mutable state is confined to `queue`, which never runs caller code, so `queue.sync`
/// is safe from anywhere including `onQuiet` (which runs on `callbacks`).
private final class Core: @unchecked Sendable {
    private struct Watch {
        var path: String // as FSEvents reports it
        var since: FSEventStreamEventId // older events are replay from before this folder was added
    }

    private let quietPeriod: TimeInterval
    private let onQuiet: @Sendable (URL) -> Void
    private let queue = DispatchQueue(label: "FMS.FolderWatcher")
    private let callbacks = DispatchQueue(label: "FMS.FolderWatcher.callbacks")
    private var watches: [URL: Watch] = [:]
    private var pending: [URL: DispatchWorkItem] = [:]
    private var stream: FSEventStreamRef?
    private var lastEvent: FSEventStreamEventId = 0
    private var generation = 0

    init(quietPeriod: TimeInterval, onQuiet: @escaping @Sendable (URL) -> Void) {
        self.quietPeriod = quietPeriod
        self.onQuiet = onQuiet
    }

    func watch(_ folders: [URL]) {
        queue.sync {
            let now = FSEventsGetCurrentEventId()
            var next: [URL: Watch] = [:]
            for url in folders {
                // A fresh URL, because resource values are cached. Gives the /private form.
                let path = (try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? url.path
                next[url] = watches[url].flatMap { $0.path == path ? $0 : nil } ?? Watch(path: path, since: now)
            }
            let unchanged = stream != nil && next.mapValues(\.path) == watches.mapValues(\.path)
            for (url, item) in pending where next[url] == nil {
                item.cancel()
                pending[url] = nil
            }
            watches = next
            if unchanged { return }
            // Resume from the last delivered event so nothing is lost between the two streams.
            if stream == nil { lastEvent = now }
            closeStream()
            openStream()
        }
    }

    func stop() {
        queue.sync {
            generation += 1
            pending.values.forEach { $0.cancel() }
            pending = [:]
            watches = [:]
            closeStream()
        }
    }

    private func openStream() {
        guard !watches.isEmpty else { return }
        // The stream holds its own reference to us until it is released.
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                _ = Unmanaged<Core>.fromOpaque(info!).retain()
                return info
            },
            release: { info in Unmanaged<Core>.fromOpaque(info!).release() },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            let core = Unmanaged<Core>.fromOpaque(info!).takeUnretainedValue()
            let paths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            for i in 0..<count {
                core.handle(String(cString: paths[i]), flags: Int(flags[i]), id: ids[i])
            }
        }
        guard let new = FSEventStreamCreate(
            nil, callback, &context, watches.values.map(\.path) as CFArray, lastEvent,
            min(quietPeriod / 4, 0.5),
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer))
        else { return } // ponytail: fails only when the system is out of resources; make watch() throw if seen
        FSEventStreamSetDispatchQueue(new, queue)
        if FSEventStreamStart(new) {
            stream = new
        } else {
            FSEventStreamInvalidate(new)
            FSEventStreamRelease(new)
        }
    }

    private func closeStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func handle(_ path: String, flags: Int, id: FSEventStreamEventId) {
        if flags & kFSEventStreamEventFlagHistoryDone != 0 { return }
        // Set when events were dropped: `path` may be far above the folders and needs a rescan.
        let dropped = flags & kFSEventStreamEventFlagMustScanSubDirs != 0
        if !dropped { lastEvent = max(lastEvent, id) }
        let isDirectory = dropped || flags & kFSEventStreamEventFlagItemIsDir != 0
        let path = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        for (url, watch) in watches {
            if path == watch.path || path.hasPrefix(watch.path + "/") {
                var parts = path.dropFirst(watch.path.count).split(separator: "/").map(String.init)
                if !isDirectory, let file = parts.popLast(), JunkRules.files.contains(file) { continue }
                if parts.contains(where: JunkRules.directories.contains) { continue }
                if !dropped && id <= watch.since { continue }
            } else if !(dropped && (path == "/" || watch.path.hasPrefix(path + "/"))) {
                continue
            }
            restartTimer(url)
        }
    }

    private func restartTimer(_ url: URL) {
        pending[url]?.cancel()
        let generation = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pending[url] = nil
            callbacks.async {
                // Checked again at the last moment: stop() or watch() may have intervened.
                guard self.queue.sync(execute: { self.generation == generation && self.watches[url] != nil }) else { return }
                self.onQuiet(url)
            }
        }
        pending[url] = item
        queue.asyncAfter(deadline: .now() + quietPeriod, execute: item)
    }
}
