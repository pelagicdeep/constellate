import Foundation
import Compression
import Testing
@testable import ConstellateCore

@Suite("Merge / dedupe")
struct MergeTests {
    func conv(_ id: String, updated: Double, title: String) -> Conversation {
        finishConv(Conversation(id: id, provider: "test", title: title, model: "",
                                created: 1000, updated: updated,
                                messages: [Message(role: .user, text: "hello world", ts: 1000)]))
    }

    @Test func newerVersionWins() {
        let old = conv("test:1", updated: 1000, title: "old")
        let newer = conv("test:1", updated: 2000, title: "newer")
        let r = mergeConversations(existing: [old], incoming: [newer])
        #expect(r.merged.count == 1)
        #expect(r.added == 0)
        #expect(r.updated == 1)
        #expect(r.merged[0].title == "newer")
    }

    @Test func olderVersionLoses() {
        let newer = conv("test:1", updated: 2000, title: "newer")
        let old = conv("test:1", updated: 1000, title: "old")
        let r = mergeConversations(existing: [newer], incoming: [old])
        #expect(r.updated == 0)
        #expect(r.merged[0].title == "newer")
    }

    @Test func newIdsAppendAndSortByCreated() {
        var b = conv("test:b", updated: 1, title: "b")
        b.created = 500
        let r = mergeConversations(existing: [conv("test:a", updated: 1, title: "a")], incoming: [b])
        #expect(r.added == 1)
        #expect(r.merged.map(\.id) == ["test:b", "test:a"])   // sorted by created
    }
}

@Suite("SQLite store")
struct StoreTests {
    @Test func roundTripsConversations() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try ConversationStore(path: dir.appendingPathComponent("test.db").path)
        let convs = parseUniversal(Fixtures.json("fixture-cross.json"))
        try store.upsert(convs)
        let loaded = try store.loadAll()
        #expect(loaded == convs.sorted { $0.created < $1.created })
        // upsert same ids again → still 3 rows, updated fields win
        var changed = convs
        changed[0].title = "renamed"
        try store.upsert(changed)
        let reloaded = try store.loadAll()
        #expect(reloaded.count == 3)
        #expect(reloaded.contains { $0.title == "renamed" })
        try? FileManager.default.removeItem(at: dir)
    }

    @Test func kvStoreRoundTrips() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try ConversationStore(path: dir.appendingPathComponent("test.db").path)
        #expect(store.kvGet("missing") == nil)
        store.kvSet("bookmark", Data([1, 2, 3]))
        #expect(store.kvGet("bookmark") == Data([1, 2, 3]))
        store.kvSet("bookmark", nil)
        #expect(store.kvGet("bookmark") == nil)
        try? FileManager.default.removeItem(at: dir)
    }
}

/// Build a zip with raw-deflate entries in-test, to exercise unzip's inflate path.
private func deflateZip(_ files: [(name: String, data: Data)]) -> Data {
    func rawDeflate(_ input: Data) -> Data {
        let cap = input.count + 1024
        var out = Data(count: cap)
        let n = out.withUnsafeMutableBytes { dst in
            input.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, cap,
                                          src.bindMemory(to: UInt8.self).baseAddress!, input.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        out.removeSubrange(n..<out.count)
        return out
    }
    var parts = Data(), central = Data()
    var off = 0
    func put32(_ d: inout Data, _ v: UInt32) {
        d.append(contentsOf: [UInt8(v & 255), UInt8((v >> 8) & 255), UInt8((v >> 16) & 255), UInt8((v >> 24) & 255)])
    }
    func put16(_ d: inout Data, _ v: Int) {
        d.append(contentsOf: [UInt8(v & 255), UInt8((v >> 8) & 255)])
    }
    for f in files {
        let nm = Data(f.name.utf8)
        let comp = rawDeflate(f.data)
        let crc = ConstellateCore.crc32(f.data)
        var h = Data()
        put32(&h, 0x04034b50); put16(&h, 20); put16(&h, 0); put16(&h, 8); put16(&h, 0); put16(&h, 0)
        put32(&h, crc); put32(&h, UInt32(comp.count)); put32(&h, UInt32(f.data.count)); put16(&h, nm.count); put16(&h, 0)
        parts.append(h); parts.append(nm); parts.append(comp)
        var c = Data()
        put32(&c, 0x02014b50); put16(&c, 20); put16(&c, 20); put16(&c, 0); put16(&c, 8); put16(&c, 0); put16(&c, 0)
        put32(&c, crc); put32(&c, UInt32(comp.count)); put32(&c, UInt32(f.data.count)); put16(&c, nm.count)
        put16(&c, 0); put16(&c, 0); put16(&c, 0); put16(&c, 0); put32(&c, 0); put32(&c, UInt32(off))
        central.append(c); central.append(nm)
        off += 30 + nm.count + comp.count
    }
    var e = Data()
    put32(&e, 0x06054b50); put16(&e, 0); put16(&e, 0); put16(&e, files.count); put16(&e, files.count)
    put32(&e, UInt32(central.count)); put32(&e, UInt32(off)); put16(&e, 0)
    var out = parts; out.append(central); out.append(e)
    return out
}

@Suite("Zip")
struct ZipTests {
    @Test func storeRoundTrip() throws {
        let files = [
            ZipFileSpec(name: "a/b.md", text: "# hello\nworld"),
            ZipFileSpec(name: "index.md", text: "plain")
        ]
        let entries = try unzip(zipStore(files))
        #expect(entries.map(\.name) == ["a/b.md", "index.md"])
        #expect(String(decoding: entries[0].data, as: UTF8.self) == "# hello\nworld")
    }

    @Test func deflatedProviderExportZipImports() throws {
        // a synthetic ChatGPT export ZIP: conversations.json + junk that PARSE_WANT must skip
        let zip = deflateZip([
            ("conversations.json", Fixtures.data("fixture-chatgpt.json")),
            ("user.json", Data("{\"id\":\"u\"}".utf8)),
            ("chat.html", Data("<html></html>".utf8)),
            ("__MACOSX/._junk.json", Data([0]))
        ])
        let entries = try unzip(zip, want: parseWant(_:))
        #expect(entries.map(\.name) == ["conversations.json"])
        let parsed = parseFile(name: entries[0].name, content: String(decoding: entries[0].data, as: UTF8.self))
        #expect(parsed.kind == "chatgpt")
        #expect(parsed.convs.count == 2)
        #expect(parsed.convs[0].id == "chatgpt:abc-123-def")
    }

    @Test func notAZipThrows() {
        #expect(throws: ZipError.self) {
            _ = try unzip(Data("definitely not a zip".utf8))
        }
    }
}

@Suite("Snapshot interop")
struct SnapshotTests {
    @Test func exportedSnapshotReimportsIdentically() throws {
        // web → native → web: parse the synthetic cowork fixture, write our
        // snapshot, re-parse it with the same universal parser the web app uses
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: Fixtures.coworkURL))
        let convs = parseUniversal(json)
        let snap = try snapshotJSON(convs, exported: Date(timeIntervalSince1970: 1780000000))
        let reparsed = parseFile(name: "constellate-snapshot.json",
                                 content: String(decoding: snap, as: UTF8.self))
        #expect(reparsed.kind == "universal")
        #expect(reparsed.convs.map(\.id) == convs.map(\.id))
        #expect(reparsed.convs.map(\.msgCount) == convs.map(\.msgCount))
        #expect(reparsed.convs.map(\.words) == convs.map(\.words))
        #expect(reparsed.convs.map(\.created) == convs.map(\.created))
        let obj = try JSONSerialization.jsonObject(with: snap) as! [String: Any]
        #expect(obj["app"] as? String == "constellate")
    }

    @Test func obsidianVaultHasOneNotePerConversationPlusIndex() throws {
        let convs = parseUniversal(Fixtures.json("fixture-cross.json"))
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        let (clusters, _) = buildClusters(convCount: convs.count, edges: link.edges, vecs: link.vecs)
        let vault = obsidianVaultZip(convs: convs, link: link, clusters: clusters)
        let entries = try unzip(vault)
        #expect(entries.count == convs.count + 1)
        #expect(entries.contains { $0.name == "_Constellate index.md" })
        // the two linked rust chats wikilink each other
        let rustNote = entries.first { $0.name.contains("Rust borrow checker fight") }
        let text = String(decoding: rustNote?.data ?? Data(), as: UTF8.self)
        #expect(text.contains("**Related:** [[Ownership and lifetimes in Rust]]"))
        #expect(text.contains("provider: chatgpt"))
    }
}
