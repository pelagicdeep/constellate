import Foundation
import SQLite3

// Local persistence in SQLite via the system libsqlite3 — no third-party
// dependencies, full control over the file, trivially inspectable. One row per
// conversation with messages as a JSON blob: the app's only access patterns are
// "load everything at launch" and "upsert after import", so a normalized
// message table would buy nothing.

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public final class ConversationStore {
    private var db: OpaquePointer?
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private let decoder = JSONDecoder()

    public init(path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            throw StoreError.open(msg)
        }
        try exec("PRAGMA journal_mode=WAL")
        try exec("""
            CREATE TABLE IF NOT EXISTS conversations (
                id TEXT PRIMARY KEY,
                provider TEXT NOT NULL,
                title TEXT NOT NULL,
                model TEXT NOT NULL,
                created REAL NOT NULL,
                updated REAL NOT NULL,
                msg_count INTEGER NOT NULL,
                words INTEGER NOT NULL,
                messages TEXT NOT NULL
            )
            """)
        try exec("""
            CREATE TABLE IF NOT EXISTS kv (
                key TEXT PRIMARY KEY,
                value BLOB
            )
            """)
        try exec("""
            CREATE TABLE IF NOT EXISTS embeddings (
                id TEXT PRIMARY KEY,
                hash TEXT NOT NULL,
                dim INTEGER NOT NULL,
                vec BLOB NOT NULL
            )
            """)
        // Full-text index: one row per message (title repeated per row so a
        // query can AND across title and body terms), plus one msg_idx = -1
        // row per conversation so title-only matches work on empty chats.
        // System libsqlite3 ships FTS5 on macOS; bm25() weights title 4×.
        try exec("""
            CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(
                conv_id UNINDEXED, msg_idx UNINDEXED, title, body,
                tokenize='unicode61 remove_diacritics 2'
            )
            """)
        // Tombstones for merged duplicates and hidden conversations: the id
        // keeps folder re-imports from resurrecting them, and the stored JSON
        // makes every hide/merge reversible.
        try exec("""
            CREATE TABLE IF NOT EXISTS hidden (
                id TEXT PRIMARY KEY,
                reason TEXT NOT NULL,
                ts REAL NOT NULL,
                json TEXT NOT NULL
            )
            """)
    }

    deinit {
        sqlite3_close_v2(db)
    }

    public enum StoreError: Error {
        case open(String)
        case exec(String)
    }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw StoreError.exec(msg)
        }
    }

    public func loadAll() throws -> [Conversation] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, provider, title, model, created, updated, msg_count, words, messages FROM conversations ORDER BY created", -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var out: [Conversation] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            func text(_ col: Int32) -> String {
                sqlite3_column_text(stmt, col).map { String(cString: $0) } ?? ""
            }
            let messagesJSON = text(8)
            let messages = (try? decoder.decode([Message].self, from: Data(messagesJSON.utf8))) ?? []
            out.append(Conversation(
                id: text(0), provider: text(1), title: text(2), model: text(3),
                created: sqlite3_column_double(stmt, 4),
                updated: sqlite3_column_double(stmt, 5),
                messages: messages,
                msgCount: Int(sqlite3_column_int64(stmt, 6)),
                words: Int(sqlite3_column_int64(stmt, 7))
            ))
        }
        return out
    }

    public func upsert(_ convs: [Conversation]) throws {
        try exec("BEGIN")
        defer { try? exec("COMMIT") }
        try ftsReplace(convs)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            INSERT INTO conversations (id, provider, title, model, created, updated, msg_count, words, messages)
            VALUES (?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
                provider=excluded.provider, title=excluded.title, model=excluded.model,
                created=excluded.created, updated=excluded.updated,
                msg_count=excluded.msg_count, words=excluded.words, messages=excluded.messages
            """, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        for c in convs {
            let messagesJSON = String(decoding: (try? encoder.encode(c.messages)) ?? Data("[]".utf8), as: UTF8.self)
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, c.id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, c.provider, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, c.title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, c.model, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 5, c.created)
            sqlite3_bind_double(stmt, 6, c.updated)
            sqlite3_bind_int64(stmt, 7, Int64(c.msgCount))
            sqlite3_bind_int64(stmt, 8, Int64(c.words))
            sqlite3_bind_text(stmt, 9, messagesJSON, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    public func deleteAll() throws {
        try exec("DELETE FROM conversations")
        try exec("DELETE FROM fts")
    }

    public func delete(ids: [String]) throws {
        guard !ids.isEmpty else { return }
        for sql in ["DELETE FROM conversations WHERE id = ?", "DELETE FROM fts WHERE conv_id = ?"] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            for id in ids {
                sqlite3_reset(stmt)
                sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
                }
            }
        }
    }

    // MARK: tombstones (merged duplicates + hidden conversations)

    /// Hide conversations: tombstone (with full JSON for restore) + delete
    /// the live rows and their search index entries. Import paths must check
    /// hiddenIds() so re-imports of the same export don't resurrect them.
    public func hide(_ convs: [Conversation], reason: String, ts: Double) throws {
        guard !convs.isEmpty else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            INSERT INTO hidden (id, reason, ts, json) VALUES (?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET reason=excluded.reason, ts=excluded.ts, json=excluded.json
            """, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        for c in convs {
            let json = String(decoding: (try? encoder.encode(c)) ?? Data("{}".utf8), as: UTF8.self)
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, c.id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, reason, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, ts)
            sqlite3_bind_text(stmt, 4, json, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
            }
        }
        try delete(ids: convs.map(\.id))
    }

    public func hiddenIds() -> Set<String> {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id FROM hidden", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { out.insert(String(cString: c)) }
        }
        return out
    }

    public func hiddenCount() -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT count(*) FROM hidden", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// Clear all tombstones and return the decoded conversations so the
    /// caller can upsert them back through the normal pipeline.
    public func restoreAllHidden() throws -> [Conversation] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT json FROM hidden", -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
        }
        var out: [Conversation] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0),
               let conv = try? decoder.decode(Conversation.self, from: Data(String(cString: c).utf8)) {
                out.append(conv)
            }
        }
        sqlite3_finalize(stmt)
        try exec("DELETE FROM hidden")
        return out
    }

    // MARK: full-text search (FTS5)

    /// Re-index the given conversations (delete + insert their fts rows).
    /// Called inside upsert's transaction; also the migration path — existing
    /// stores from before the fts table get indexed by `ftsReindexIfNeeded`.
    private func ftsReplace(_ convs: [Conversation]) throws {
        var del: OpaquePointer?
        var ins: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM fts WHERE conv_id = ?", -1, &del, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT INTO fts (conv_id, msg_idx, title, body) VALUES (?,?,?,?)", -1, &ins, nil) == SQLITE_OK else {
            throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(del); sqlite3_finalize(ins) }
        for c in convs {
            sqlite3_reset(del)
            sqlite3_bind_text(del, 1, c.id, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(del) == SQLITE_DONE else {
                throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
            }
            func insertRow(_ msgIdx: Int, _ body: String) throws {
                sqlite3_reset(ins)
                sqlite3_bind_text(ins, 1, c.id, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(ins, 2, Int64(msgIdx))
                sqlite3_bind_text(ins, 3, c.title, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(ins, 4, body, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(ins) == SQLITE_DONE else {
                    throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
                }
            }
            try insertRow(-1, "")
            for (i, m) in c.messages.enumerated() where !m.text.isEmpty {
                try insertRow(i, m.text)
            }
        }
    }

    /// One-time migration for stores created before the fts table existed:
    /// conversations present but nothing indexed → index everything.
    /// Returns true if a rebuild happened.
    @discardableResult
    public func ftsReindexIfNeeded(_ convs: [Conversation]) -> Bool {
        guard !convs.isEmpty, ftsRowCount() == 0 else { return false }
        try? exec("BEGIN")
        try? ftsReplace(convs)
        try? exec("COMMIT")
        return true
    }

    public func ftsRowCount() -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT count(*) FROM fts", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    public struct FTSHit {
        public let convId: String
        /// Best-matching excerpt; matched terms wrapped in \u{1}…\u{2}.
        public let snippet: String
        /// Lexical goodness: -bm25 of the best row, ≥ 0, higher = better.
        public let score: Double
        /// How many indexed rows (messages) of this conversation matched.
        public let matchCount: Int
    }

    /// Full-text search over every message. The raw query is used as-is when
    /// it parses as FTS5 syntax (phrases, prefix `*`, AND/OR/NOT all work);
    /// otherwise it degrades to quoted terms with a trailing prefix star, so
    /// typing plain words (or text with stray quotes/apostrophes) never errors.
    public func ftsSearch(_ userQuery: String, limit: Int = 60) -> [FTSHit] {
        let trimmed = userQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let hits = ftsRun(ftsEffectiveQuery(trimmed), limit: limit) { return hits }
        let fallback = ftsSanitizedQuery(trimmed)
        guard !fallback.isEmpty else { return [] }
        return ftsRun(fallback, limit: limit) ?? []
    }

    /// nil = the MATCH expression failed to parse (caller falls back).
    private func ftsRun(_ match: String, limit: Int) -> [FTSHit]? {
        var stmt: OpaquePointer?
        // snippet column -1 = auto-pick the best of title/body; markers are
        // control chars no chat text contains, translated to highlights in UI
        guard sqlite3_prepare_v2(db, """
            SELECT conv_id, snippet(fts, -1, char(1), char(2), '…', 12),
                   bm25(fts, 0, 0, 4.0, 1.0) AS rank
            FROM fts WHERE fts MATCH ? ORDER BY rank LIMIT 400
            """, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, match, -1, SQLITE_TRANSIENT)
        var best: [String: (snippet: String, score: Double, count: Int)] = [:]
        var order: [String] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { return nil }   // fts5 syntax errors surface here
            guard let idC = sqlite3_column_text(stmt, 0) else { continue }
            let id = String(cString: idC)
            let snippet = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let score = -sqlite3_column_double(stmt, 2)
            if var entry = best[id] {
                entry.count += 1
                best[id] = entry            // rows arrive best-first; keep the first snippet
            } else {
                best[id] = (snippet.replacingOccurrences(of: "\n", with: " "), score, 1)
                order.append(id)
            }
        }
        return order.prefix(limit).map { id in
            let e = best[id]!
            return FTSHit(convId: id, snippet: e.snippet, score: e.score, matchCount: e.count)
        }
    }

    // MARK: embedding cache (semantic engine vectors, keyed by content hash)

    public func embeddingLoad(id: String) -> (hash: String, vector: [Float])? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT hash, dim, vec FROM embeddings WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let hashC = sqlite3_column_text(stmt, 0) else { return nil }
        let dim = Int(sqlite3_column_int64(stmt, 1))
        guard dim > 0, let blob = sqlite3_column_blob(stmt, 2),
              sqlite3_column_bytes(stmt, 2) == dim * MemoryLayout<Float>.size else { return nil }
        var vector = [Float](repeating: 0, count: dim)
        vector.withUnsafeMutableBytes { $0.copyMemory(from: UnsafeRawBufferPointer(start: blob, count: dim * MemoryLayout<Float>.size)) }
        return (String(cString: hashC), vector)
    }

    public func embeddingSave(id: String, hash: String, vector: [Float]) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            INSERT INTO embeddings (id, hash, dim, vec) VALUES (?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET hash=excluded.hash, dim=excluded.dim, vec=excluded.vec
            """, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, hash, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, Int64(vector.count))
        vector.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT)
        }
        _ = sqlite3_step(stmt)
    }

    public func embeddingsDeleteAll() {
        try? exec("DELETE FROM embeddings")
    }

    // MARK: small kv store (watched-folder bookmark, seen-file mtimes)

    public func kvGet(_ key: String) -> Data? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM kv WHERE key = ?", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, 0))
        return Data(bytes: bytes, count: count)
    }

    public func kvSet(_ key: String, _ value: Data?) {
        var stmt: OpaquePointer?
        if let value {
            guard sqlite3_prepare_v2(db, "INSERT INTO kv (key, value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
            value.withUnsafeBytes { buf in
                _ = sqlite3_bind_blob(stmt, 2, buf.baseAddress, Int32(buf.count), SQLITE_TRANSIENT)
            }
            _ = sqlite3_step(stmt)
        } else {
            guard sqlite3_prepare_v2(db, "DELETE FROM kv WHERE key = ?", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(stmt)
        }
    }
}

/// Expert syntax passes through untouched; plain text gets each token quoted
/// (implicit AND) with a prefix star on the last, so live typing matches
/// "sourdo" → sourdough. Exposed for tests.
public func ftsEffectiveQuery(_ q: String) -> String {
    let expertMarkers = ["\"", "*", "(", ")", " AND ", " OR ", " NOT ", "NEAR("]
    if expertMarkers.contains(where: { q.contains($0) }) { return q }
    return ftsSanitizedQuery(q, prefixLast: true)
}

/// Every whitespace token as a quoted phrase (embedded quotes stripped), which
/// can never be an FTS5 syntax error. Multi-part tokens like "z-score" become
/// the phrase "z score" under the unicode61 tokenizer — exactly what a user
/// searching them means. Bare uppercase operators are dropped, so a dangling
/// "fails AND" degrades to searching "fails" rather than the literal "AND".
public func ftsSanitizedQuery(_ q: String, prefixLast: Bool = false) -> String {
    let operators: Set<String> = ["AND", "OR", "NOT", "NEAR"]
    let tokens = q.split(whereSeparator: { $0.isWhitespace })
        .map { $0.replacingOccurrences(of: "\"", with: "") }
        .filter { $0.contains(where: { $0.isLetter || $0.isNumber }) && !operators.contains($0) }
    guard !tokens.isEmpty else { return "" }
    return tokens.enumerated().map { i, t in
        "\"\(t)\"" + (prefixLast && i == tokens.count - 1 ? "*" : "")
    }.joined(separator: " ")
}
