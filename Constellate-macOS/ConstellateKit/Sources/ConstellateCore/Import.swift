import Foundation

// The import walker: one URL (file, directory, or archive) in, parsed
// conversations AND a specific, human-readable error per failure out. No
// import path may fail silently — a swallowed read error on a 382 MB
// ChatGPT.zip cost the user their import with nothing on screen.

public struct ImportBatch {
    /// (display name, parse result) per recognized file, in walk order.
    public var results: [(name: String, result: ParseResult)] = []
    /// One "filename: reason" line per failure; empty when everything read.
    public var errors: [String] = []
    public var conversationCount: Int {
        results.reduce(0) { $0 + $1.result.convs.count }
    }
    public init() {}
}

/// App-generated and tool-generated files that must never become
/// "conversations": the app's own snapshot write-back, and Claude Code's
/// /export session transcripts (2026-07-10-150104-this-session-….txt) — one
/// of those was ingested with no parseable date, defaulted to created == 0,
/// and put a 1970 node on the time axis that compressed the real archive
/// into its last two percent. FolderWatcher.isIgnoredFileName delegates here.
private let sessionTranscriptRegex = try! NSRegularExpression(
    pattern: #"^\d{4}-\d{2}-\d{2}-\d{6}-[a-z0-9-]+\.(txt|md)$"#,
    options: [.caseInsensitive])

public func importIgnoredFileName(_ name: String) -> Bool {
    let n = name.lowercased()
    if n == "constellate-snapshot.json" || n == "claude-code-prompt.txt" { return true }
    return regexMatches(sessionTranscriptRegex, n)
}

/// No conversation may exist with a timestamp before this (2015-01-01 UTC):
/// epoch-zero dates render as 1970 and destroy every time-based view.
public let minimumPlausibleTimestamp: Double = 1_420_070_400_000

/// Enforce the timestamp invariant on freshly parsed conversations: fall
/// back to the earliest message timestamp, then the file's modification
/// date; a conversation with NO usable timestamp is rejected with a specific
/// error naming the file — never silently imported with created == 0.
public func sanitizeConversationTimestamps(_ convs: [Conversation], source: String,
                                           fileMtime: Double?,
                                           errors: inout [String]) -> [Conversation] {
    var out: [Conversation] = []
    for var c in convs {
        if c.created >= minimumPlausibleTimestamp {
            out.append(c)
            continue
        }
        let messageTs = c.messages.map(\.ts).filter { $0 >= minimumPlausibleTimestamp }.min()
        let mtime = fileMtime.flatMap { $0 >= minimumPlausibleTimestamp ? $0 : nil }
        if let t = messageTs ?? mtime {
            c.created = t
            if c.updated < minimumPlausibleTimestamp {
                c.updated = c.messages.map(\.ts).filter { $0 >= minimumPlausibleTimestamp }.max() ?? t
            }
            out.append(c)
        } else {
            errors.append("\(source): “\(String(c.title.prefix(48)))” has no usable timestamp — skipped (it would render at 1970 and break the time axis)")
        }
    }
    return out
}

/// Walk a URL and parse everything importable. Large files (archives and
/// bare JSON alike) are memory-mapped, and archive entries inflate only when
/// `parseWant` accepts them. `progress` receives short user-facing strings.
public func importURL(_ url: URL, progress: ((String) -> Void)? = nil) -> ImportBatch {
    var batch = ImportBatch()
    importInto(&batch, url, progress, depth: 0)
    return batch
}

private func importInto(_ batch: inout ImportBatch, _ url: URL,
                        _ progress: ((String) -> Void)?, depth: Int) {
    let fm = FileManager.default
    let name = url.lastPathComponent
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
        batch.errors.append("\(name): file not found or not readable")
        return
    }
    if depth == 0, importIgnoredFileName(name) {
        batch.errors.append("\(name): ignored — an app- or tool-generated transcript, not a chat export")
        return
    }
    if isDir.boolValue {
        guard depth <= 3 else { return }
        do {
            let items = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where !item.lastPathComponent.hasPrefix(".")
                && !importIgnoredFileName(item.lastPathComponent) {
                importInto(&batch, item, progress, depth: depth + 1)
            }
        } catch {
            batch.errors.append("\(name): \(error.localizedDescription)")
        }
        return
    }
    if name.lowercased().hasSuffix(".zip") {
        do {
            progress?("Reading \(name)…")
            let mtime = fileModificationMs(url)
            let entries = try unzip(url: url, want: parseWant(_:)) { entry in
                progress?("\(name): reading \((entry as NSString).lastPathComponent)…")
            }
            var found = 0
            for entry in entries {
                progress?("\(name): parsing \((entry.name as NSString).lastPathComponent)…")
                var r = parseFile(name: entry.name, content: String(decoding: entry.data, as: UTF8.self))
                r = ParseResult(convs: sanitizeConversationTimestamps(r.convs, source: "\(name)/\(entry.name)",
                                                                      fileMtime: mtime, errors: &batch.errors),
                                kind: r.kind)
                if !r.convs.isEmpty {
                    batch.results.append(("\(name)/\(entry.name)", r))
                    found += r.convs.count
                }
            }
            if entries.isEmpty {
                batch.errors.append("\(name): no importable files inside the archive")
            } else if found == 0 {
                // provider formats change without notice (OpenAI split
                // conversations.json into six files once) — when the archive
                // is recognizably a provider's export, say WHICH provider and
                // that the format likely drifted, not a generic shrug
                if let provider = exportProviderGuess(entryNames: entries.map(\.name), archiveName: name) {
                    batch.errors.append("\(name): this looks like a \(provider) export but no conversations parsed — the format may have changed")
                } else {
                    batch.errors.append("\(name): read \(entries.count) files but recognized no conversations")
                }
            }
        } catch ZipError.notAZip {
            batch.errors.append("\(name): not a valid zip archive (no central directory found)")
        } catch ZipError.inflateFailed(let why) {
            batch.errors.append("\(name): corrupt archive — \(why)")
        } catch {
            batch.errors.append("\(name): \(error.localizedDescription)")
        }
        return
    }
    do {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        progress?("Parsing \(name)…")
        var r = parseFile(name: name, content: String(decoding: data, as: UTF8.self))
        let hadConvs = !r.convs.isEmpty
        r = ParseResult(convs: sanitizeConversationTimestamps(r.convs, source: name,
                                                              fileMtime: fileModificationMs(url),
                                                              errors: &batch.errors),
                        kind: r.kind)
        if !r.convs.isEmpty {
            batch.results.append((name, r))
        } else if hadConvs {
            // parsed but every conversation was dateless — errors already name them
        } else if let provider = exportProviderGuess(entryNames: [name], archiveName: name) {
            // MyActivity.json / conversations.json that parses to nothing is
            // format drift, not an empty archive
            batch.errors.append("\(name): this looks like a \(provider) export but no conversations parsed — the format may have changed")
        }
        // a recognized-but-empty ordinary file is not an error — arbitrary
        // .md/.txt legitimately parse to nothing
    } catch {
        batch.errors.append("\(name): \(error.localizedDescription)")
    }
}

private func fileModificationMs(_ url: URL) -> Double? {
    ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
        .map { $0.timeIntervalSince1970 * 1000 }
}

/// Which provider an export archive belongs to, judged by its file names —
/// used only to make ZERO-conversation results loud and specific.
public func exportProviderGuess(entryNames: [String], archiveName: String) -> String? {
    let names = entryNames.map { ($0 as NSString).lastPathComponent.lowercased() }
    let hasConversations = names.contains { $0.hasPrefix("conversations") && $0.hasSuffix(".json") }
    if hasConversations {
        if names.contains("user.json") || names.contains("chat.html")
            || names.contains("message_feedback.json") || names.contains("shared_conversations.json") {
            return "ChatGPT"
        }
        if names.contains("users.json") || names.contains("projects.json") {
            return "Claude"
        }
    }
    if names.contains("myactivity.json") || entryNames.contains(where: { $0.lowercased().contains("gemini") }) {
        return "Gemini"
    }
    let archive = archiveName.lowercased()
    if archive.contains("chatgpt") || archive.contains("openai") { return "ChatGPT" }
    if archive.contains("claude") { return "Claude" }
    if archive.contains("gemini") || archive.contains("takeout") { return "Gemini" }
    if hasConversations { return "ChatGPT or Claude" }
    return nil
}
