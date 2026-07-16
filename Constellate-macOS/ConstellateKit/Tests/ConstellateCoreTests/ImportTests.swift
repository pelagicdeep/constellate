import Testing
import Foundation
@testable import ConstellateCore

// The import walker against OpenAI's split export format and against broken
// inputs. The split format (conversations-000.json … conversations-005.json
// plus ads.json / library_files.json / user_settings.json /
// export_manifest.json and hundreds of .dat attachments) silently regressed
// once; these tests pin it.
@Suite("Import pipeline") struct ImportTests {

    // MARK: fixture builders

    private func chatGPTConv(_ id: String, _ title: String, _ ask: String) -> [String: Any] {
        [
            "conversation_id": "conv-\(id)",
            "title": title,
            "create_time": 1_710_000_000,
            "update_time": 1_710_000_100,
            "current_node": "n2",
            "mapping": [
                "n1": ["id": "n1", "parent": NSNull(),
                       "message": ["author": ["role": "user"], "create_time": 1_710_000_000,
                                   "content": ["content_type": "text", "parts": [ask]],
                                   "metadata": [:]] as [String: Any]],
                "n2": ["id": "n2", "parent": "n1",
                       "message": ["author": ["role": "assistant"], "create_time": 1_710_000_050,
                                   "content": ["content_type": "text", "parts": ["Here is the answer."]],
                                   "metadata": ["model_slug": "gpt-5"]] as [String: Any]],
            ],
        ]
    }

    private func jsonText(_ obj: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    }

    /// A synthetic multi-part OpenAI export with the real noise files and a
    /// few hundred attachment blobs.
    private func splitExportZip() -> Data {
        var files: [ZipFileSpec] = [
            ZipFileSpec(name: "conversations-000.json", text: jsonText([
                chatGPTConv("a", "First split-part chat", "How do split exports work?"),
                chatGPTConv("b", "Second chat in part zero", "And multi-part archives?"),
            ])),
            ZipFileSpec(name: "conversations-001.json", text: jsonText([
                chatGPTConv("c", "Chat in part one", "Does part one import too?"),
            ])),
            ZipFileSpec(name: "ads.json", text: jsonText([["ad_id": "x", "clicked": false]])),
            ZipFileSpec(name: "library_files.json", text: jsonText(["files": [["id": "f1"]]])),
            ZipFileSpec(name: "user_settings.json", text: jsonText(["settings": ["theme": "dark"]])),
            ZipFileSpec(name: "export_manifest.json", text: jsonText(["version": 2, "parts": 2])),
            ZipFileSpec(name: "chat.html", text: "<html><body>viewer</body></html>"),
        ]
        for i in 0..<300 {
            files.append(ZipFileSpec(name: String(format: "attachments/file-%04d-aaaa.dat", i),
                                     text: "binaryish attachment payload \(i)"))
        }
        return zipStore(files)
    }

    private func tempFile(_ data: Data, name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    // MARK: the split-format regression pin

    @Test func splitExportImportsEveryPartAndIgnoresNoise() throws {
        let url = try tempFile(splitExportZip(), name: "ChatGPT.zip")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        var progressMessages: [String] = []
        let batch = importURL(url) { progressMessages.append($0) }

        #expect(batch.errors.isEmpty)
        #expect(batch.conversationCount == 3)
        let convs = batch.results.flatMap(\.result.convs)
        #expect(Set(convs.map(\.id)) == ["chatgpt:conv-a", "chatgpt:conv-b", "chatgpt:conv-c"])
        #expect(convs.allSatisfy { $0.provider == "chatgpt" })
        // conversations came from BOTH parts
        #expect(batch.results.contains { $0.name.hasSuffix("conversations-000.json") })
        #expect(batch.results.contains { $0.name.hasSuffix("conversations-001.json") })
        // noise json files parsed to nothing and produced no results
        #expect(!batch.results.contains { $0.name.contains("ads") || $0.name.contains("manifest")
            || $0.name.contains("settings") || $0.name.contains("library") })
        #expect(!progressMessages.isEmpty)
    }

    @Test func attachmentBlobsAreNeverInflated() throws {
        let zip = splitExportZip()          // built once — JSON key order varies per call
        let url = try tempFile(zip, name: "ChatGPT.zip")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let entries = try unzip(url: url, want: parseWant(_:))
        // exactly the six .json files — none of the 300 .dat blobs, no chat.html
        #expect(entries.count == 6)
        #expect(entries.allSatisfy { $0.name.hasSuffix(".json") })
        // and the mapped-file walker returns byte-identical output to the
        // in-memory one
        let inMemory = try unzip(zip, want: parseWant(_:))
        #expect(inMemory.map(\.name) == entries.map(\.name))
        #expect(inMemory.map(\.data) == entries.map(\.data))
    }

    // MARK: app/tool transcripts and the timestamp invariant

    @Test func sessionExportTranscriptsAreNeverImported() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript = "2026-07-10-150104-this-session-is-being-continued-from-a-previous-c.txt"
        try Data("user: hello\nassistant: hi — a fake CC /export transcript".utf8)
            .write(to: dir.appendingPathComponent(transcript))
        try Data("plain shopping notes, definitely not a chat".utf8)
            .write(to: dir.appendingPathComponent("notes.txt"))
        #expect(importIgnoredFileName(transcript))
        #expect(importIgnoredFileName("constellate-snapshot.json"))
        #expect(!importIgnoredFileName("MyActivity.json"))
        // folder walk skips it silently
        let batch = importURL(dir)
        #expect(!batch.results.contains { $0.name.contains("this-session") })
        // an explicit single-file drop says WHY instead of ghosting
        let direct = importURL(dir.appendingPathComponent(transcript))
        #expect(direct.results.isEmpty)
        #expect(direct.errors.count == 1 && direct.errors[0].contains("tool-generated"))
    }

    @Test func datelessConversationsFallBackThenReject() throws {
        let t = 1_760_000_000_000.0
        func conv(_ id: String, created: Double, msgTs: Double) -> Conversation {
            finishConv(Conversation(id: id, provider: "test", title: "conv \(id)", model: "",
                                    created: created, updated: created,
                                    messages: [Message(role: .user, text: "hello there world", ts: msgTs)]))
        }
        var errors: [String] = []
        // fallback 1: earliest valid message timestamp
        let viaMessage = sanitizeConversationTimestamps([conv("a", created: 0, msgTs: t)],
                                                        source: "x.json", fileMtime: nil, errors: &errors)
        #expect(viaMessage.count == 1 && viaMessage[0].created == t)
        // fallback 2: file modification date
        let viaMtime = sanitizeConversationTimestamps([conv("b", created: 0, msgTs: 0)],
                                                      source: "x.json", fileMtime: t + 1, errors: &errors)
        #expect(viaMtime.count == 1 && viaMtime[0].created == t + 1)
        // no fallback at all: REJECTED with a named error, never created == 0
        #expect(errors.isEmpty)
        let rejected = sanitizeConversationTimestamps([conv("c", created: 0, msgTs: 0)],
                                                      source: "broken.json", fileMtime: nil, errors: &errors)
        #expect(rejected.isEmpty)
        #expect(errors.count == 1)
        #expect(errors[0].contains("broken.json") && errors[0].contains("no usable timestamp"))
        // pre-2015 counts as unusable too
        var e2: [String] = []
        let early = sanitizeConversationTimestamps([conv("d", created: 100_000, msgTs: 100_000)],
                                                   source: "old.json", fileMtime: nil, errors: &e2)
        #expect(early.isEmpty && e2.count == 1)
    }

    @Test func timeAxisIgnoresASingleOutlier() {
        let day = 86_400_000.0
        let t0 = 1_760_000_000_000.0
        // thirty real conversations across a year, one epoch-zero relic
        var times = (0..<30).map { t0 + Double($0) * 12 * day }
        times.append(0)
        let fence = robustTimeOutliers(times)
        #expect(fence.outliers == [30])
        #expect(fence.lo >= t0 - 40 * day)                 // range hugs the real data
        #expect(fence.hi <= t0 + 400 * day)
        // clamping the outlier leaves the span identical to the clean span
        let clamped = times.enumerated().map { fence.outliers.contains($0.offset)
            ? max(fence.lo, min(fence.hi, $0.element)) : $0.element }
        let cleanSpan = times.dropLast().max()! - times.dropLast().min()!
        let clampedSpan = clamped.max()! - clamped.min()!
        #expect(abs(clampedSpan - cleanSpan) < 40 * day)
        // a wild FUTURE date is fenced too
        var future = (0..<30).map { t0 + Double($0) * 12 * day }
        future.append(t0 + 40_000 * day)
        #expect(robustTimeOutliers(future).outliers == [30])
    }

    // MARK: broken inputs surface errors instead of vanishing

    @Test func corruptArchiveSurfacesASpecificError() throws {
        let garbage = Data((0..<4096).map { _ in UInt8.random(in: 0...255) })
        let url = try tempFile(garbage, name: "broken.zip")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let batch = importURL(url)
        #expect(batch.results.isEmpty)
        #expect(batch.errors.count == 1)
        #expect(batch.errors[0].contains("broken.zip"))
        #expect(batch.errors[0].contains("zip"))
    }

    @Test func truncatedArchiveSurfacesAnError() throws {
        let whole = splitExportZip()
        let url = try tempFile(whole.prefix(whole.count / 2), name: "cut.zip")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let batch = importURL(url)
        #expect(batch.results.isEmpty)
        #expect(!batch.errors.isEmpty)
        #expect(batch.errors[0].contains("cut.zip"))
    }

    @Test func missingFileSurfacesAnError() {
        let batch = importURL(URL(fileURLWithPath: "/nonexistent/nowhere/gone.json"))
        #expect(batch.results.isEmpty)
        #expect(batch.errors == ["gone.json: file not found or not readable"])
    }

    @Test func directoryWalkReportsPartialFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mixed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("garbage".utf8).write(to: dir.appendingPathComponent("bad.zip"))
        try Data(jsonText([chatGPTConv("z", "good one", "works?")]).utf8)
            .write(to: dir.appendingPathComponent("good.json"))
        let batch = importURL(dir)
        // the good file imports AND the bad one is reported — not either/or
        #expect(batch.conversationCount == 1)
        #expect(batch.errors.count == 1 && batch.errors[0].contains("bad.zip"))
    }
}
