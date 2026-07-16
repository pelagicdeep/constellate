import Foundation

public enum Role: String, Codable, Sendable {
    case user, assistant, system, tool
}

public struct Message: Codable, Equatable, Sendable {
    public var role: Role
    public var text: String
    /// Milliseconds since epoch, 0 when unknown — same convention as the web app.
    public var ts: Double

    public init(role: Role, text: String, ts: Double) {
        self.role = role
        self.text = text
        self.ts = ts
    }
}

/// Unified conversation, one node in the map. `id` is always "provider:nativeId"
/// so snapshot files interoperate with the web app in both directions.
public struct Conversation: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var provider: String
    public var title: String
    public var model: String
    public var created: Double
    public var updated: Double
    public var messages: [Message]
    public var msgCount: Int
    public var words: Int

    public init(id: String, provider: String, title: String, model: String,
                created: Double, updated: Double, messages: [Message],
                msgCount: Int = 0, words: Int = 0) {
        self.id = id
        self.provider = provider
        self.title = title
        self.model = model
        self.created = created
        self.updated = updated
        self.messages = messages
        self.msgCount = msgCount
        self.words = words
    }
}

/// Port of `finishConv`: drop blank messages, count words the way JS split does,
/// then backfill title/created/updated from the messages.
public func finishConv(_ c: Conversation) -> Conversation {
    var c = c
    c.messages = c.messages.filter { !jsTrim($0.text).isEmpty }
    c.msgCount = c.messages.count
    c.words = c.messages.reduce(0) { $0 + jsWordCount($1.text) }
    if c.title.isEmpty {
        c.title = jsSlicePrefix(c.messages.first?.text ?? "untitled", 60)
    }
    if c.created == 0 {
        c.created = c.messages.first?.ts ?? 0
    }
    if c.updated == 0 {
        // JS: c.messages[last]?.ts || c.created — a 0 timestamp falls through
        let lastTs = c.messages.last?.ts ?? 0
        c.updated = lastTs != 0 ? lastTs : c.created
    }
    return c
}

/// Merge incoming conversations into an existing set, deduping by ID with the
/// newer `updated` winning — the exact rule `importFiles` uses in index.html.
public func mergeConversations(existing: [Conversation], incoming: [Conversation])
    -> (merged: [Conversation], added: Int, updated: Int) {
    var byId = [String: Conversation]()
    var order = [String]()
    for c in existing {
        if byId[c.id] == nil { order.append(c.id) }
        byId[c.id] = c
    }
    var added = 0, updatedCount = 0
    for c in incoming {
        if let prev = byId[c.id] {
            if c.updated > prev.updated {
                byId[c.id] = c
                updatedCount += 1
            }
        } else {
            byId[c.id] = c
            order.append(c.id)
            added += 1
        }
    }
    let merged = order.compactMap { byId[$0] }.sorted { $0.created < $1.created }
    return (merged, added, updatedCount)
}
