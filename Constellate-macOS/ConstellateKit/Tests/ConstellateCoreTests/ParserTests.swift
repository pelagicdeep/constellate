import Foundation
import Testing
@testable import ConstellateCore

@Suite("JS compat primitives")
struct JSCompatTests {
    @Test func hashIdMatchesReference() {
        let ref = refDict("hashId")
        for (input, expected) in ref {
            #expect(hashId(input) == expected as? String, "hashId(\(input))")
        }
    }

    @Test func toMsMatchesReference() {
        let ref = refDict("toMs")
        #expect(toMs(1720000000) == doubleValue(ref["seconds"]))
        #expect(toMs(1720000000000) == doubleValue(ref["millis"]))
        #expect(toMs("2026-07-10T00:00:00Z") == doubleValue(ref["iso"]))
        #expect(toMs("2025-01-02T03:04:05.678Z") == doubleValue(ref["isoFrac"]))
        #expect(toMs("2025-03-04") == doubleValue(ref["dateOnly"]))
        #expect(toMs("not a date") == doubleValue(ref["bad"]))
        #expect(toMs(nil) == doubleValue(ref["nul"]))
    }

    @Test func wordCountMatchesJSSplit() {
        #expect(jsWordCount("one two three") == 3)
        #expect(jsWordCount(" leading and trailing ") == 5)   // ["", ..., ""]
        #expect(jsWordCount("") == 1)
        #expect(jsWordCount("single") == 1)
    }
}

@Suite("ChatGPT export parsing")
struct ChatGPTParserTests {
    let parsed = parseChatGPT(Fixtures.json("fixture-chatgpt.json"))
    let ref = refArray("chatgpt").map { $0 as! [String: Any] }

    @Test func conversationCount() {
        #expect(parsed.count == 2)
        #expect(parsed.count == ref.count)
    }

    @Test func canonicalBranchOnly() throws {
        let c = try #require(parsed.first)
        // the regenerated-away branch (node a1) must not import
        #expect(!c.messages.contains { $0.text.contains("abandoned first answer") })
        #expect(c.msgCount == intValue(ref[0]["msgCount"]))
        #expect(c.messages.map(\.text) == (ref[0]["messages"] as! [[String: Any]]).map { $0["text"] as! String })
        #expect(c.messages.map(\.ts) == (ref[0]["messages"] as! [[String: Any]]).map { doubleValue($0["ts"]) })
        #expect(c.messages.map(\.role.rawValue) == (ref[0]["messages"] as! [[String: Any]]).map { $0["role"] as! String })
    }

    @Test func codeContentIsFenced() throws {
        let c = try #require(parsed.first)
        #expect(c.messages[1].text == "```\nxs = [1, 2, 3]\nxs.reverse()\n```")
    }

    @Test func imagePartBecomesPlaceholder() throws {
        let c = try #require(parsed.first)
        #expect(c.messages[2].text.hasPrefix("[image]\n"))
    }

    @Test func modelSlugCaptured() {
        #expect(parsed[0].model == "gpt-4o")
        #expect(parsed[1].model == "o3")
    }

    @Test func stableIds() {
        #expect(parsed[0].id == "chatgpt:abc-123-def")
        #expect(parsed[1].id == "chatgpt:fallback-456")
    }

    @Test func timesAndWords() {
        for (c, r) in zip(parsed, ref) {
            #expect(c.created == doubleValue(r["created"]))
            #expect(c.updated == doubleValue(r["updated"]))
            #expect(c.words == intValue(r["words"]))
            #expect(c.title == r["title"] as? String)
        }
    }

    @Test func fallbackWalksAllNodesByTime() {
        // second conversation's current_node is missing → both nodes import in time order
        let c = parsed[1]
        #expect(c.msgCount == 2)
        #expect(c.messages[0].role == .user)
        #expect(c.messages[1].role == .assistant)
        #expect(c.messages[0].ts < c.messages[1].ts)
    }
}

@Suite("Claude export parsing")
struct ClaudeParserTests {
    let parsed = parseClaude(Fixtures.json("fixture-claude.json"))
    let ref = refArray("claude").map { $0 as! [String: Any] }

    @Test func matchesReference() throws {
        #expect(parsed.count == 1)
        let c = try #require(parsed.first)
        let r = ref[0]
        #expect(c.id == r["id"] as? String)
        #expect(c.id == "claude:11111111-2222-3333-4444-555555555555")
        #expect(c.title == "Sourdough troubleshooting")
        #expect(c.msgCount == intValue(r["msgCount"]))
        #expect(c.words == intValue(r["words"]))
        #expect(c.created == doubleValue(r["created"]))
        #expect(c.updated == doubleValue(r["updated"]))
    }

    @Test func contentArrayFallbackJoinsTextParts() throws {
        let c = try #require(parsed.first)
        // blank-text whitespace message m4 dropped → 3 messages
        #expect(c.msgCount == 3)
        #expect(c.messages[0].role == .user)
        #expect(c.messages[0].text == "My sourdough crumb is dense and gummy. Starter doubles in 5 hours.")
        #expect(c.messages[1].text == "Dense gummy crumb usually means underproofed dough.\nTry extending bulk fermentation until the dough jiggles.")
    }

    @Test func topLevelTextWinsOverContentArray() throws {
        let c = try #require(parsed.first)
        #expect(c.messages[2].text == "Plain-text message body wins over content arrays.")
    }
}

@Suite("Gemini Takeout parsing")
struct GeminiParserTests {
    let parsed = parseGeminiTakeout(Fixtures.json("fixture-gemini.json"))
    let ref = refArray("gemini").map { $0 as! [String: Any] }

    @Test func fortyMinuteBoundarySplitsSessions() {
        // 39-min gap groups, 40-min+1ms gap splits → exactly 2 sessions
        #expect(parsed.count == 2)
        #expect(parsed[0].msgCount == intValue(ref[0]["msgCount"]))
        #expect(parsed[1].msgCount == intValue(ref[1]["msgCount"]))
    }

    @Test func promptedPrefixStrippedAndUsedRecordsDropped() {
        #expect(parsed[0].messages[0].text == "why is the sky blue during the day")
        for c in parsed {
            #expect(!c.messages.contains { $0.text.lowercased().hasPrefix("used gemini") })
            #expect(!c.messages.contains { $0.text.contains("not gemini") })
        }
    }

    @Test func subtitleBecomesAssistantReply() {
        let assistant = parsed[0].messages.filter { $0.role == .assistant }
        #expect(assistant.count == 1)
        #expect(assistant[0].text == "Rayleigh scattering favors shorter wavelengths.")
    }

    @Test func idsAndTimesMatchReference() {
        for (c, r) in zip(parsed, ref) {
            #expect(c.id == r["id"] as? String)
            #expect(c.created == doubleValue(r["created"]))
            #expect(c.updated == doubleValue(r["updated"]))
            #expect(c.title == r["title"] as? String)
        }
    }
}

@Suite("Markdown parsing")
struct MarkdownParserTests {
    let parsed = parseMarkdown(name: "grok_chat-log.md", text: Fixtures.text("fixture.md"))
    let ref = refArray("markdown").map { $0 as! [String: Any] }

    @Test func frontmatterAndRolesMatchReference() throws {
        #expect(parsed.count == 1)
        let c = try #require(parsed.first)
        let r = ref[0]
        #expect(c.id == r["id"] as? String)
        #expect(c.provider == "grok")
        #expect(c.model == "grok-3")
        #expect(c.title == "Debugging the borrow checker")
        #expect(c.created == doubleValue(r["created"]))
        #expect(c.msgCount == 2)
        #expect(c.words == intValue(r["words"]))
        #expect(c.messages[0].role == .user)
        #expect(c.messages[1].role == .assistant)
    }
}

@Suite("Universal snapshot parsing")
struct UniversalParserTests {
    @Test func idPassThroughAndPrefixing() {
        let json: [[String: Any]] = [
            ["id": "claude-desktop:local_x", "provider": "claude", "title": "a",
             "messages": [["role": "user", "text": "hello world"]]],
            ["id": "no-colon-id", "provider": "chatgpt", "title": "b",
             "messages": [["role": "user", "text": "hi there"]]],
            ["title": "c", "created": "2025-01-01T00:00:00Z",
             "messages": [["role": "user", "text": "anonymous"]]]
        ]
        let convs = parseUniversal(json)
        #expect(convs[0].id == "claude-desktop:local_x")     // ids with ":" pass through untouched
        #expect(convs[1].id == "chatgpt:no-colon-id")
        #expect(convs[2].id.hasPrefix("other:"))
        #expect(convs[2].provider == "other")
    }

    @Test func roleMapping() {
        let json: [[String: Any]] = [[
            "title": "roles", "provider": "test",
            "messages": [
                ["role": "Human", "text": "a b c"],
                ["role": "system", "text": "d e f"],
                ["role": "tool_result", "text": "g h i"],
                ["role": "model", "text": "j k l"]
            ]
        ]]
        let convs = parseUniversal(json)
        #expect(convs[0].messages.map(\.role) == [.user, .system, .tool, .assistant])
    }
}

@Suite("File router")
struct ParseFileTests {
    @Test func routesEachFormat() {
        #expect(parseFile(name: "conversations.json", content: Fixtures.text("fixture-chatgpt.json")).kind == "chatgpt")
        #expect(parseFile(name: "conversations.json", content: Fixtures.text("fixture-claude.json")).kind == "claude")
        #expect(parseFile(name: "MyActivity.json", content: Fixtures.text("fixture-gemini.json")).kind == "gemini")
        #expect(parseFile(name: "snap.json", content: Fixtures.text("fixture-cross.json")).kind == "universal")
        #expect(parseFile(name: "note.md", content: Fixtures.text("fixture.md")).kind == "markdown")
        #expect(parseFile(name: "data.bin", content: "junk").kind == "skip")
        #expect(parseFile(name: "broken.json", content: "{ nope").kind == "bad-json")
        #expect(parseFile(name: "odd.json", content: "{\"a\": 1}").kind == "unknown")
    }

    @Test func jsonlParsesLineWise() {
        let line1 = "{\"id\":\"x:1\",\"title\":\"t1\",\"provider\":\"x\",\"messages\":[{\"role\":\"user\",\"text\":\"alpha beta\"}]}"
        let line2 = "{\"id\":\"x:2\",\"title\":\"t2\",\"provider\":\"x\",\"messages\":[{\"role\":\"user\",\"text\":\"gamma delta\"}]}"
        let r = parseFile(name: "chats.jsonl", content: line1 + "\n\n" + line2 + "\n")
        #expect(r.kind == "jsonl")
        #expect(r.convs.map(\.id) == ["x:1", "x:2"])
    }

    @Test func parseWantMatchesReference() {
        let ref = refDict("parseWant")
        for (name, expected) in ref {
            #expect(parseWant(name) == (expected as? Bool ?? false), "PARSE_WANT(\(name))")
        }
    }
}

@Suite("Synthetic cowork data")
struct CoworkTests {
    @Test func allConversationsImportIdenticallyToWebReference() throws {
        let url = Fixtures.coworkURL
        try #require(FileManager.default.fileExists(atPath: url.path),
                     "synthetic cowork fixture must be bundled")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let convs = parseUniversal(json)
        let ref = refDict("cowork")
        #expect(convs.count == 12)
        #expect(convs.map(\.id) == stringArray(ref["ids"]))
        #expect(convs.map(\.msgCount) == (ref["msgCounts"] as! [Any]).map(intValue))
        #expect(convs.map(\.words) == (ref["words"] as! [Any]).map(intValue))
        #expect(convs.map(\.title) == stringArray(ref["titles"]))
        #expect(convs.map(\.created) == (ref["createds"] as! [Any]).map(doubleValue))
        #expect(convs.map(\.updated) == (ref["updateds"] as! [Any]).map(doubleValue))
    }
}
