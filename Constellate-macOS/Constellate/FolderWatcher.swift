import Foundation
import ConstellateCore

/// Watches one user-chosen folder via a security-scoped bookmark plus a
/// DispatchSource on the directory descriptor, with a 60-second rescan timer as
/// a safety net (an external sync job may rewrite an export file in place, which
/// a directory kqueue can miss). New or changed export files are reported for
/// import, deduped by (path, mtime); constellate-snapshot.json is written back
/// after every import and excluded from scans — the same contract as the web
/// app's folder sync.
final class FolderWatcher {
    var onFilesChanged: (([URL]) -> Void)?
    private(set) var watchedURL: URL?
    private(set) var statusText: String = "Not connected. Pick a folder and every export dropped there imports automatically; a snapshot backup is written back after each import."

    private var store: ConversationStore?
    private var dirSource: DispatchSourceFileSystemObject?
    private var dirDescriptor: CInt = -1
    private var timer: DispatchSourceTimer?
    private var debounce: DispatchWorkItem?
    /// Relative path → mtime(ms) of files whose import actually PRODUCED
    /// conversations. Written only by recordOutcome — never during the scan —
    /// so a failed import stays unseen and is retried on the next scan.
    /// (The old code marked files seen during the walk, before the import ran:
    /// a 382 MB export whose import failed was recorded as done and never
    /// attempted again on any relaunch.)
    private var seen: [String: Double] = [:]
    /// Files handed to the importer whose outcome hasn't come back yet —
    /// keeps the 60s rescan from double-importing a large archive mid-flight.
    private var pending: Set<String> = []
    private var scanning = false
    private let queue = DispatchQueue(label: "constellate.folderwatch", qos: .utility)

    private static let bookmarkKey = "watchedFolderBookmark"
    private static let seenKey = "watchedFolderSeen"
    /// Presence marks the one-time migration that cleared seen entries written
    /// by the old mark-before-import logic (they may cover failed imports).
    private static let seenRepairKey = "watchedFolderSeenV2"

    func attach(store: ConversationStore?) {
        self.store = store
    }

    /// Restore the bookmark saved in a previous session and start watching.
    func resume() {
        guard watchedURL == nil, let store,
              let bookmark = store.kvGet(Self.bookmarkKey) else { return }
        var stale = false
        let resolved = (try? URL(resolvingBookmarkData: bookmark,
                                 options: [.withSecurityScope],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &stale))
            ?? (try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale))
        guard let url = resolved else {
            statusText = "Saved folder could not be reopened — connect it again."
            return
        }
        if stale, let fresh = (try? url.bookmarkData(options: [.withSecurityScope])) ?? (try? url.bookmarkData()) {
            store.kvSet(Self.bookmarkKey, fresh)
        }
        if let seenData = store.kvGet(Self.seenKey),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: seenData) {
            seen = decoded
        }
        // One-time repair: entries written by the old mark-before-import logic
        // can cover files whose import silently failed (the user's ChatGPT.zip
        // did exactly that). Clearing them re-imports everything in the folder
        // once — merge dedupes by conversation id, so this is idempotent —
        // after which only genuinely imported files are ever marked seen.
        if store.kvGet(Self.seenRepairKey) == nil {
            seen = [:]
            store.kvSet(Self.seenKey, Data("{}".utf8))
            store.kvSet(Self.seenRepairKey, Data([1]))
        }
        start(url: url)
    }

    /// The user picked a folder: persist a security-scoped bookmark and watch it.
    func connect(url: URL) {
        // security scope requires the sandbox; the dev-harness binary falls back
        let bookmark = (try? url.bookmarkData(options: [.withSecurityScope]))
            ?? (try? url.bookmarkData())
        guard let bookmark else {
            statusText = "Couldn't create a bookmark for that folder."
            return
        }
        store?.kvSet(Self.bookmarkKey, bookmark)
        seen = [:]
        store?.kvSet(Self.seenKey, Data("{}".utf8))
        store?.kvSet(Self.seenRepairKey, Data([1]))   // fresh map needs no repair
        start(url: url)
    }

    func disconnect() {
        stopSources()
        watchedURL?.stopAccessingSecurityScopedResource()
        watchedURL = nil
        store?.kvSet(Self.bookmarkKey, nil)
        store?.kvSet(Self.seenKey, nil)
        statusText = "Not connected."
    }

    private func start(url: URL) {
        stopSources()
        pending = []
        // returns false for non-scoped URLs (unsandboxed builds) — that's fine
        _ = url.startAccessingSecurityScopedResource()
        watchedURL = url
        statusText = "Watching \(url.lastPathComponent)…"

        dirDescriptor = open(url.path, O_EVTONLY)
        if dirDescriptor >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirDescriptor,
                eventMask: [.write, .rename, .extend, .attrib],
                queue: queue)
            source.setEventHandler { [weak self] in self?.scheduleScan(after: 1.5) }
            source.setCancelHandler { [fd = dirDescriptor] in close(fd) }
            source.resume()
            dirSource = source
        }
        // periodic rescan catches in-place rewrites and nested-folder changes
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 60)
        t.setEventHandler { [weak self] in self?.scan() }
        t.resume()
        timer = t
    }

    private func stopSources() {
        dirSource?.cancel()
        dirSource = nil
        timer?.cancel()
        timer = nil
    }

    private func scheduleScan(after seconds: Double) {
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.scan() }
        debounce = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private static let importableExtensions: Set<String> = ["zip", "json", "jsonl", "md", "txt"]

    /// The app's own documentation and write-backs, never chat exports. Without
    /// this the watcher happily ingests README.md and friends from the synced
    /// folder and turns them into junk "conversations".
    static let ignoredFileNames: Set<String> = [
        "readme.md", "claude-code-prompt.txt", "notebooklm-claude-setup.md",
        "constellate-snapshot.json",
    ]
    static func isIgnoredFileName(_ name: String) -> Bool {
        let n = name.lowercased()
        return ignoredFileNames.contains(n) || n.hasSuffix("research.md")
            || importIgnoredFileName(name)   // core list: snapshot, CC /export transcripts
    }

    private func scan() {
        guard let root = watchedURL, !scanning else { return }
        scanning = true
        defer { scanning = false }
        var fresh: [URL] = []
        walk(dir: root, relative: "", depth: 0, fresh: &fresh)
        let files = seen.count
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusText = "Watching \(root.lastPathComponent) — \(files) files imported, last check \(Date().formatted(date: .omitted, time: .shortened)). Snapshot backup auto-saves there after every import."
            if !fresh.isEmpty { self.onFilesChanged?(fresh) }
        }
    }

    /// Collect candidates WITHOUT touching `seen` — a file becomes seen only
    /// when recordOutcome confirms its import produced conversations.
    private func walk(dir: URL, relative: String, depth: Int, fresh: inout [URL]) {
        guard depth <= 3 else { return }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]) else { return }
        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix(".") { continue }
            let rel = relative + "/" + name
            let values = try? item.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            if values?.isDirectory == true {
                walk(dir: item, relative: rel, depth: depth + 1, fresh: &fresh)
                continue
            }
            let ext = item.pathExtension.lowercased()
            guard Self.importableExtensions.contains(ext), !Self.isIgnoredFileName(name) else { continue }
            let mtime = (values?.contentModificationDate ?? .distantPast).timeIntervalSince1970 * 1000
            if seen[rel] != mtime, !pending.contains(rel) {
                fresh.append(item)
                pending.insert(rel)
            }
        }
    }

    /// Import finished for one URL: only now does it count as seen — and only
    /// if it actually yielded conversations. Zero or failure removes any seen
    /// entry so the next scan (or relaunch) retries the file.
    func recordOutcome(url: URL, convCount: Int) {
        guard let root = watchedURL else { return }
        let rootPath = root.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        guard filePath.hasPrefix(rootPath + "/") else { return }
        let rel = String(filePath.dropFirst(rootPath.count))
        queue.async { [weak self] in
            guard let self else { return }
            self.pending.remove(rel)
            if convCount > 0 {
                let mtime = ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast).timeIntervalSince1970 * 1000
                self.seen[rel] = mtime
            } else {
                self.seen.removeValue(forKey: rel)
            }
            if let data = try? JSONEncoder().encode(self.seen) {
                self.store?.kvSet(Self.seenKey, data)
            }
        }
    }

    /// Write constellate-snapshot.json back to the watched folder after imports.
    func writeSnapshot(_ convs: [Conversation]) {
        guard let root = watchedURL, !convs.isEmpty else { return }
        queue.async { [weak self] in
            guard let data = try? snapshotJSON(convs) else { return }
            let target = root.appendingPathComponent("constellate-snapshot.json")
            try? data.write(to: target, options: .atomic)
            // remember its mtime so the write never triggers a re-import loop
            if let mtime = (try? target.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                self?.seen["/constellate-snapshot.json"] = mtime.timeIntervalSince1970 * 1000
            }
        }
    }
}
