import Testing
import Foundation
@testable import ConstellateCore

// Provider export formats change without notice (OpenAI split
// conversations.json into six files and silently broke imports). These tests
// pin the CURRENT shape of every provider so drift fails a test instead of a
// user, and assert that a recognized-but-unparseable export names its
// provider loudly instead of importing nothing.
@Suite("Format drift") struct FormatDriftTests {

    private func jsonText(_ obj: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    }

    // MARK: current shapes, one per provider

    @Test func chatGPTCurrentShapeParses() {
        // bare top-level array, mapping-based thread, split-file naming
        let conv: [String: Any] = [
            "conversation_id": "abc-123", "title": "Drift check",
            "create_time": 1_760_000_000, "update_time": 1_760_000_100,
            "current_node": "n2",
            "mapping": [
                "n1": ["id": "n1", "parent": NSNull(),
                       "message": ["author": ["role": "user"], "create_time": 1_760_000_000,
                                   "content": ["content_type": "text", "parts": ["does the current format parse"]],
                                   "metadata": [:]] as [String: Any]],
                "n2": ["id": "n2", "parent": "n1",
                       "message": ["author": ["role": "assistant"], "create_time": 1_760_000_050,
                                   "content": ["content_type": "text", "parts": ["yes"]],
                                   "metadata": ["model_slug": "gpt-5"]] as [String: Any]],
            ],
        ]
        let r = parseFile(name: "conversations-003.json", content: jsonText([conv]))
        #expect(r.kind == "chatgpt")
        #expect(r.convs.count == 1)
        #expect(r.convs[0].id == "chatgpt:abc-123")
        #expect(r.convs[0].messages.count == 2)
        #expect(r.convs[0].model == "gpt-5")
    }

    @Test func claudeCurrentShapeParses() {
        // array of {uuid, name, created_at, chat_messages: [{sender, text|content}]}
        let conv: [String: Any] = [
            "uuid": "uu-1", "name": "Claude drift check",
            "created_at": "2026-05-01T10:00:00Z", "updated_at": "2026-05-01T10:05:00Z",
            "chat_messages": [
                ["sender": "human", "created_at": "2026-05-01T10:00:00Z",
                 "content": [["type": "text", "text": "content-blocks shape works?"]]] as [String: Any],
                ["sender": "assistant", "created_at": "2026-05-01T10:01:00Z",
                 "text": "plain text shape works too"] as [String: Any],
            ],
        ]
        let r = parseFile(name: "conversations.json", content: jsonText([conv]))
        #expect(r.kind == "claude")
        #expect(r.convs.count == 1)
        #expect(r.convs[0].id == "claude:uu-1")
        #expect(r.convs[0].messages.map(\.role) == [.user, .assistant])
    }

    @Test func geminiTakeoutCurrentShapeParses() {
        // MyActivity items: header "Gemini Apps", "Prompted <text>", time,
        // attachment subtitles that must NOT leak vocabulary
        let items: [[String: Any]] = [
            ["header": "Gemini Apps", "title": "Prompted what is the current takeout shape",
             "time": "2026-06-01T09:00:00.000Z",
             "subtitles": [["name": "Attached 1 file."]]],
            ["header": "Gemini Apps", "title": "Prompted a follow-up question in the same session",
             "time": "2026-06-01T09:05:00.000Z"],
        ]
        let r = parseFile(name: "MyActivity.json", content: jsonText(items))
        #expect(r.kind == "gemini")
        #expect(r.convs.count == 1)                        // 5-minute gap → one session
        #expect(r.convs[0].provider == "gemini")
        #expect(r.convs[0].messages.count == 2)
        #expect(!r.convs[0].messages[0].text.contains("Attached"))
    }

    @Test func snapshotAndMarkdownShapesParse() {
        let snapshot: [String: Any] = [
            "app": "constellate", "exported": "2026-07-01T00:00:00.000Z",
            "conversations": [["id": "chatgpt:x", "provider": "chatgpt", "title": "t",
                               "created": 1_760_000_000_000, "updated": 1_760_000_000_000,
                               "messages": [["role": "user", "text": "hello", "ts": 1_760_000_000_000]],
                               "msgCount": 1, "words": 1] as [String: Any]],
        ]
        let r = parseFile(name: "constellate-snapshot.json", content: jsonText(snapshot))
        #expect(r.convs.count == 1 && r.convs[0].id == "chatgpt:x")

        let md = "---\ntitle: \"Note\"\nprovider: claude\ncreated: 2026-06-01\n---\n\n**You:**\n\nhello there"
        let m = parseFile(name: "note.md", content: md)
        #expect(m.kind == "markdown" && m.convs.count == 1)
    }

    // MARK: drift is loud and names the provider

    @Test func recognizedProviderWithZeroParsesNamesTheProvider() throws {
        // a ChatGPT-shaped archive whose conversations schema changed
        let zip = zipStore([
            ZipFileSpec(name: "conversations-000.json",
                        text: jsonText([["thread_id": "x", "turns": [["speaker": "user", "body": "hi"]]]])),
            ZipFileSpec(name: "user.json", text: jsonText(["id": "u1"])),
            ZipFileSpec(name: "chat.html", text: "<html></html>"),
        ])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("drift-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("export.zip")
        try zip.write(to: url)
        let batch = importURL(url)
        #expect(batch.results.isEmpty)
        #expect(batch.errors.count == 1)
        #expect(batch.errors[0].contains("ChatGPT"))
        #expect(batch.errors[0].contains("format may have changed"))

        // a Gemini MyActivity file whose schema changed
        let gem = dir.appendingPathComponent("MyActivity.json")
        try Data(jsonText([["product": "Gemini", "entries": []]]).utf8).write(to: gem)
        let gemBatch = importURL(gem)
        #expect(gemBatch.errors.count == 1)
        #expect(gemBatch.errors[0].contains("Gemini"))
        #expect(gemBatch.errors[0].contains("format may have changed"))
    }

    @Test func providerGuessHeuristics() {
        #expect(exportProviderGuess(entryNames: ["conversations.json", "user.json"], archiveName: "x.zip") == "ChatGPT")
        #expect(exportProviderGuess(entryNames: ["conversations.json", "users.json", "projects.json"], archiveName: "x.zip") == "Claude")
        #expect(exportProviderGuess(entryNames: ["Takeout/My Activity/Gemini Apps/MyActivity.json"], archiveName: "takeout.zip") == "Gemini")
        #expect(exportProviderGuess(entryNames: ["notes.md"], archiveName: "notes.zip") == nil)
    }

    // MARK: second export merges; tombstones are respected

    @Test func newerExportMergesWithoutDuplicates() {
        func conv(_ id: String, updated: Double, text: String) -> Conversation {
            finishConv(Conversation(id: id, provider: "chatgpt", title: "t-\(id)", model: "",
                                    created: 1_760_000_000_000, updated: updated,
                                    messages: [Message(role: .user, text: text, ts: updated)]))
        }
        let existing = [conv("chatgpt:a", updated: 1_000, text: "old"),
                        conv("chatgpt:b", updated: 1_000, text: "kept")]
        let newerExport = [conv("chatgpt:a", updated: 2_000, text: "revised"),
                           conv("chatgpt:b", updated: 500, text: "stale copy"),
                           conv("chatgpt:c", updated: 2_000, text: "brand new")]
        let r = mergeConversations(existing: existing, incoming: newerExport)
        #expect(r.merged.count == 3)                       // nothing duplicated
        #expect(r.added == 1 && r.updated == 1)            // c added, a updated
        #expect(r.merged.first { $0.id == "chatgpt:a" }!.messages[0].text == "revised")
        #expect(r.merged.first { $0.id == "chatgpt:b" }!.messages[0].text == "kept")   // older copy loses
    }

    @Test func tombstonedIdsStayHiddenAcrossReimport() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tomb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try ConversationStore(path: dir.appendingPathComponent("t.db").path)
        let a = finishConv(Conversation(id: "chatgpt:a", provider: "chatgpt", title: "keep", model: "",
                                        created: 1, updated: 1, messages: [Message(role: .user, text: "x", ts: 1)]))
        let b = finishConv(Conversation(id: "chatgpt:b", provider: "chatgpt", title: "hidden", model: "",
                                        created: 1, updated: 1, messages: [Message(role: .user, text: "y", ts: 1)]))
        try store.upsert([a, b])
        try store.hide([b], reason: "hidden", ts: 2)

        // the exact filter importFiles applies to every re-import
        var incoming = [a, b]
        let tombstoned = store.hiddenIds()
        incoming.removeAll { tombstoned.contains($0.id) }
        #expect(incoming.map(\.id) == ["chatgpt:a"])       // b cannot resurrect
    }
}
