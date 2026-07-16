import Testing
import Foundation
@testable import ConstellateCore

// The on-device semantic engine: chunking, caching/invalidation, candidate
// building, and the offline-only guarantee.
@Suite("Semantic embeddings") struct EmbeddingTests {

    // MARK: offline guarantee

    @Test func neverUsesTheDownloadCapableAPI() {
        // NLEmbedding.sentenceEmbedding has no asset-request API; the only NL
        // API that can hit the network is NLContextualEmbedding, and the
        // engine is pinned to never use it.
        #expect(SemanticEmbedder.usesContextualEmbedding == false)
    }

    // MARK: chunking

    @Test func chunkingRespectsBoundsAndKeepsContent() {
        let text = (0..<40).map { "paragraph \($0) with a few words in it" }.joined(separator: "\n")
        let chunks = SemanticEmbedder.chunk(text, maxLength: 100, maxChunks: 8)
        #expect(!chunks.isEmpty && chunks.count <= 8)
        #expect(chunks.allSatisfy { $0.count <= 100 })
        #expect(chunks[0].contains("paragraph 0"))
    }

    @Test func overlongSingleLineWrapsAtWords() {
        let text = Array(repeating: "wordy", count: 500).joined(separator: " ")
        let chunks = SemanticEmbedder.chunk(text, maxLength: 80, maxChunks: 6)
        #expect(chunks.count == 6)
        #expect(chunks.allSatisfy { $0.count <= 80 && !$0.hasPrefix(" ") })
    }

    @Test func emptyAndWhitespaceTextYieldsNoChunks() {
        #expect(SemanticEmbedder.chunk("").isEmpty)
        #expect(SemanticEmbedder.chunk("  \n\n  ").isEmpty)
    }

    // MARK: cache + invalidation (fake vectors — no OS model needed)

    private func makeConv(_ id: String, _ text: String) -> Conversation {
        finishConv(Conversation(id: id, provider: "test", title: "t \(id)", model: "",
                                created: 1_700_000_000_000, updated: 1_700_000_000_000,
                                messages: [Message(role: .user, text: text, ts: 1_700_000_000_000)]))
    }

    @Test func cacheRoundTripAndInvalidationOnContentChange() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("emb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try ConversationStore(path: dir.appendingPathComponent("t.db").path)

        var convs = [makeConv("a:1", "how do I bake sourdough"), makeConv("a:2", "swift concurrency")]
        var embedCalls = 0
        let fakeEmbed: (Conversation) -> [Float]? = { c in
            embedCalls += 1
            return c.id == "a:1" ? [1, 0, 0] : [0, 1, 0]
        }

        let first = ensureEmbeddings(convs: convs, store: store, embed: fakeEmbed)
        #expect(embedCalls == 2)
        #expect(first[0] == [1, 0, 0] && first[1] == [0, 1, 0])

        // second pass: everything cached, zero embed calls
        embedCalls = 0
        let second = ensureEmbeddings(convs: convs, store: store, embed: fakeEmbed)
        #expect(embedCalls == 0)
        #expect(second[0] == [1, 0, 0] && second[1] == [0, 1, 0])

        // change one conversation's content → only that one re-embeds
        convs[1].messages[0].text = "swift concurrency and actors"
        embedCalls = 0
        _ = ensureEmbeddings(convs: convs, store: store, embed: fakeEmbed)
        #expect(embedCalls == 1)
    }

    @Test func storeVectorRoundTripPreservesValues() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("emb2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try ConversationStore(path: dir.appendingPathComponent("t.db").path)
        let v: [Float] = (0..<512).map { Float($0) / 512 }
        store.embeddingSave(id: "x", hash: "h1", vector: v)
        let back = store.embeddingLoad(id: "x")
        #expect(back?.hash == "h1")
        #expect(back?.vector == v)
        store.embeddingSave(id: "x", hash: "h2", vector: [9, 9])
        #expect(store.embeddingLoad(id: "x")?.hash == "h2")
        #expect(store.embeddingLoad(id: "x")?.vector == [9, 9])
    }

    // MARK: candidates

    @Test func semanticCandsRankByCosine() {
        let vectors: [[Float]?] = [[1, 0], [0.9, 0.435889894354], [0, 1], nil]
        // raw cosine mode (recurrence): ranks by plain cosine
        let raw = semanticCands(vectors, topK: 2, floor: 0.1, adjusted: false)
        #expect(raw[0].first?.j == 1)
        #expect(raw[3].isEmpty)                      // nil vector → no candidates
        #expect(raw[2].first?.j == 1)
        // adjusted mode (linking): cosines at/below the 0.5 anisotropy floor
        // score 0 and are filtered — [0,1]·[0.9,0.44] = 0.44 → gone
        let adj = semanticCands(vectors, topK: 2, floor: 0.03)
        #expect(adj[0].first?.j == 1)
        #expect(adj[2].isEmpty)
    }

    // MARK: the real OS model (skipped when unavailable)

    @Test func osSentenceEmbeddingIfPresent() {
        let embedder = SemanticEmbedder()
        guard embedder.isAvailable else { return }    // machine without the OS asset
        let a = embedder.embedPassage("How do I get accepted to a top university?")
        let b = embedder.embedPassage("What are my odds of grad school admission?")
        let c = embedder.embedPassage("My sourdough starter is not rising.")
        guard let a, let b, let c else {
            Issue.record("embedding available but returned nil")
            return
        }
        // normalized
        let norm = a.reduce(0.0) { $0 + Double($1) * Double($1) }
        #expect(abs(norm - 1) < 1e-3)
        // admissions questions are nearer to each other than to sourdough
        #expect(embeddingCosine(a, b) > embeddingCosine(a, c))
    }
}
