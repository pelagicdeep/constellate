import Foundation

// Snapshot + Obsidian vault exports, ported from index.html. The snapshot is
// the interop contract with the web app: same field names, ms-epoch numbers.

// Conversations encode with integral ms timestamps (never scientific notation)
// so web-side toMs() reads them back exactly.
extension Conversation {
    enum CodingKeys: String, CodingKey {
        case id, provider, title, model, created, updated, messages, msgCount, words
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(provider, forKey: .provider)
        try c.encode(title, forKey: .title)
        try c.encode(model, forKey: .model)
        try c.encode(Int64(created), forKey: .created)
        try c.encode(Int64(updated), forKey: .updated)
        try c.encode(messages, forKey: .messages)
        try c.encode(msgCount, forKey: .msgCount)
        try c.encode(words, forKey: .words)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            provider: try c.decode(String.self, forKey: .provider),
            title: try c.decode(String.self, forKey: .title),
            model: try c.decodeIfPresent(String.self, forKey: .model) ?? "",
            created: try c.decodeIfPresent(Double.self, forKey: .created) ?? 0,
            updated: try c.decodeIfPresent(Double.self, forKey: .updated) ?? 0,
            messages: try c.decodeIfPresent([Message].self, forKey: .messages) ?? [],
            msgCount: try c.decodeIfPresent(Int.self, forKey: .msgCount) ?? 0,
            words: try c.decodeIfPresent(Int.self, forKey: .words) ?? 0
        )
    }
}

extension Message {
    enum CodingKeys: String, CodingKey { case role, text, ts }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(role, forKey: .role)
        try c.encode(text, forKey: .text)
        try c.encode(Int64(ts), forKey: .ts)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            role: try c.decodeIfPresent(Role.self, forKey: .role) ?? .assistant,
            text: try c.decodeIfPresent(String.self, forKey: .text) ?? "",
            ts: try c.decodeIfPresent(Double.self, forKey: .ts) ?? 0
        )
    }
}

/// `{ app: "constellate", exported: ISO, conversations: [...] }`
public func snapshotJSON(_ convs: [Conversation], exported: Date = Date()) throws -> Data {
    struct Snapshot: Encodable {
        let app: String
        let exported: String
        let conversations: [Conversation]
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(Snapshot(
        app: "constellate",
        exported: isoString(exported.timeIntervalSince1970 * 1000),
        conversations: convs
    ))
}

// MARK: - Obsidian vault

private let unsafeNameRegex = try! NSRegularExpression(pattern: "[\\\\/:*?\"<>|#^\\[\\]]+")
private let spaceRunRegex = try! NSRegularExpression(pattern: "\\s+")
private let nonAlnumRegex = try! NSRegularExpression(pattern: "[^a-z0-9]", options: [.caseInsensitive])

public func safeName(_ s: String) -> String {
    func replace(_ re: NSRegularExpression, _ str: String) -> String {
        re.stringByReplacingMatches(in: str, range: NSRange(str.startIndex..., in: str), withTemplate: " ")
    }
    let cleaned = jsSlicePrefix(jsTrim(replace(spaceRunRegex, replace(unsafeNameRegex, s))), 80)
    return cleaned.isEmpty ? "untitled" : cleaned
}

public func convToMarkdown(_ c: Conversation, related: [String]?) -> String {
    var lines: [String] = [
        "---",
        "title: \"\(c.title.replacingOccurrences(of: "\"", with: "'"))\"",
        "provider: \(c.provider)"
    ]
    if !c.model.isEmpty { lines.append("model: \(c.model)") }
    lines.append(contentsOf: [
        "created: \(fmtDate(c.created))",
        "tags: [llm-chat, \(c.provider)]",
        "---", ""
    ])
    if let related, !related.isEmpty {
        lines.append("**Related:** " + related.map { "[[\($0)]]" }.joined(separator: " · "))
        lines.append("")
    }
    let roleName: [Role: String] = [.user: "**You:**", .assistant: "**Assistant:**", .system: "**System:**", .tool: "**Tool:**"]
    for m in c.messages {
        lines.append(contentsOf: [roleName[m.role] ?? "**?**", "", m.text, ""])
    }
    return lines.joined(separator: "\n")
}

/// One markdown note per conversation with wikilinks to its most similar peers,
/// plus a cluster index note — port of `exportObsidian`. Returns the vault zip.
public func obsidianVaultZip(convs: [Conversation], link: LinkResult, clusters: [Cluster]) -> Data {
    var taken = Set<String>()
    struct FileRef { let base: String; let path: String }
    var fileFor: [Int: FileRef] = [:]
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone.current
    for (i, c) in convs.enumerated() {
        var base = safeName(c.title)
        if taken.contains(base) {
            let suffix = String(c.id.suffix(6))
            let cleanSuffix = nonAlnumRegex.stringByReplacingMatches(
                in: suffix, range: NSRange(suffix.startIndex..., in: suffix), withTemplate: "")
            base += " " + cleanSuffix
        }
        taken.insert(base)
        let d = Date(timeIntervalSince1970: (c.created != 0 ? c.created : Date().timeIntervalSince1970 * 1000) / 1000)
        let year = cal.component(.year, from: d)
        let month = String(format: "%02d", cal.component(.month, from: d))
        fileFor[i] = FileRef(base: base, path: "\(c.provider)/\(year)/\(month)/\(base).md")
    }
    var files: [ZipFileSpec] = []
    for (i, c) in convs.enumerated() {
        // link/clusters may lag convs while a relink is in flight; degrade to
        // fewer wikilinks rather than trapping on a stale index.
        let cands = i < link.cands.count ? link.cands[i] : []
        let related = cands
            .filter { $0.s >= 0.15 }
            .prefix(5)
            .compactMap { fileFor[$0.j]?.base }
        files.append(ZipFileSpec(name: fileFor[i]!.path, text: convToMarkdown(c, related: Array(related))))
    }
    var idx = "# Constellate index\n\nOne note per conversation, related notes wikilinked by semantic similarity.\nOpen Obsidian's graph view on this folder.\n\n"
    for cl in clusters.prefix(40) {
        idx += "\n## \(cl.label) (\(cl.members.count))\n"
        for m in cl.members.prefix(50) {
            if let f = fileFor[m] { idx += "- [[\(f.base)]]\n" }
        }
    }
    files.append(ZipFileSpec(name: "_Constellate index.md", text: idx))
    return zipStore(files)
}
