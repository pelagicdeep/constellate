import Testing
import Foundation
@testable import ConstellateCore

// FTS5 indexing + query correctness, and the blended lexical/semantic ranking.
@Suite("Search") struct SearchTests {

    private func makeStore() throws -> (ConversationStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try ConversationStore(path: dir.appendingPathComponent("t.db").path), dir)
    }

    private func conv(_ id: String, _ title: String, _ texts: [String], provider: String = "test") -> Conversation {
        finishConv(Conversation(id: id, provider: provider, title: title, model: "",
                                created: 1_700_000_000_000, updated: 1_700_000_000_000,
                                messages: texts.enumerated().map {
                                    Message(role: $0.offset % 2 == 0 ? .user : .assistant,
                                            text: $0.element, ts: 1_700_000_000_000)
                                }))
    }

    // MARK: indexing + basic queries

    @Test func indexesEveryMessageAndFindsTerms() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.upsert([
            conv("a", "Bread troubleshooting", ["My sourdough starter is not rising.", "Try warmer water and fresh flour."]),
            conv("b", "Tax question", ["When are quarterly filings due?"]),
        ])
        // term from message 0 and from the assistant reply both hit
        #expect(store.ftsSearch("sourdough").map(\.convId) == ["a"])
        #expect(store.ftsSearch("flour").map(\.convId) == ["a"])
        #expect(store.ftsSearch("quarterly").map(\.convId) == ["b"])
        #expect(store.ftsSearch("zeppelin").isEmpty)
        #expect(store.ftsSearch("   ").isEmpty)
        // snippet wraps the matched term in the marker control chars
        let hit = store.ftsSearch("sourdough")[0]
        #expect(hit.snippet.contains("\u{1}sourdough\u{2}"))
        #expect(hit.matchCount == 1)
    }

    @Test func phraseQueryDistinguishesAdjacency() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.upsert([
            conv("adjacent", "notes", ["the disparity filter keeps significant links"]),
            conv("scattered", "notes 2", ["filter the noise; income disparity is rising"]),
        ])
        // both contain both words; only one contains the phrase
        #expect(Set(store.ftsSearch("disparity filter").map(\.convId)) == ["adjacent", "scattered"])
        #expect(store.ftsSearch("\"disparity filter\"").map(\.convId) == ["adjacent"])
    }

    @Test func booleanOperators() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.upsert([
            conv("wheat", "loaf", ["bread with high hydration wheat"]),
            conv("rye", "loaf 2", ["bread with rye and low hydration"]),
            conv("cake", "dessert", ["chocolate cake with spelt"]),
        ])
        #expect(Set(store.ftsSearch("bread AND hydration").map(\.convId)) == ["wheat", "rye"])
        #expect(store.ftsSearch("bread NOT rye").map(\.convId) == ["wheat"])
        #expect(Set(store.ftsSearch("rye OR spelt").map(\.convId)) == ["rye", "cake"])
    }

    @Test func prefixMatching() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.upsert([conv("a", "notes", ["my sourdough starter is bubbling"])])
        // explicit star
        #expect(store.ftsSearch("sourdo*").map(\.convId) == ["a"])
        // plain typing gets an implicit trailing prefix (live type-ahead)
        #expect(store.ftsSearch("sourdo").map(\.convId) == ["a"])
        #expect(store.ftsSearch("bubbling sourdo").map(\.convId) == ["a"])
    }

    @Test func titleMatchesIncludingMessagelessAndOutranksBody() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.upsert([
            conv("titled", "Kubernetes migration plan", []),
            conv("body", "untitled chat", ["we discussed the kubernetes migration all day",
                                           "yes, kubernetes"]),
        ])
        let hits = store.ftsSearch("kubernetes")
        #expect(Set(hits.map(\.convId)) == ["titled", "body"])
        // title carries 4× bm25 weight
        #expect(hits.first?.convId == "titled")
    }

    @Test func malformedQueriesNeverErrorJustDegrade() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.upsert([conv("a", "notes", ["I don't know why the build fails"])])
        // unbalanced quote / dangling operator / stray paren all fall back to
        // sanitized quoted-term queries instead of erroring out
        #expect(store.ftsSearch("don't (").map(\.convId) == ["a"])
        #expect(store.ftsSearch("\"build").map(\.convId) == ["a"])
        #expect(store.ftsSearch("fails AND").map(\.convId) == ["a"])
        #expect(ftsSanitizedQuery("z-score means?") == "\"z-score\" \"means?\"")
        #expect(ftsEffectiveQuery("plain words") == "\"plain\" \"words\"*")
        #expect(ftsEffectiveQuery("a AND b") == "a AND b")
    }

    @Test func indexStaysInSyncThroughUpdateDeleteAndReindex() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        var c = conv("a", "notes", ["talking about zebras"])
        try store.upsert([c, conv("b", "other", ["about lions"])])
        #expect(store.ftsSearch("zebras").map(\.convId) == ["a"])

        // update replaces the old rows
        c.messages[0].text = "talking about giraffes"
        try store.upsert([c])
        #expect(store.ftsSearch("zebras").isEmpty)
        #expect(store.ftsSearch("giraffes").map(\.convId) == ["a"])

        try store.delete(ids: ["a"])
        #expect(store.ftsSearch("giraffes").isEmpty)
        #expect(store.ftsSearch("lions").map(\.convId) == ["b"])

        try store.deleteAll()
        #expect(store.ftsRowCount() == 0)

        // migration path: conversations exist but nothing is indexed
        let convs = [conv("m", "migrated", ["previously unindexed text"])]
        #expect(store.ftsReindexIfNeeded(convs) == true)
        #expect(store.ftsSearch("unindexed").map(\.convId) == ["m"])
        #expect(store.ftsReindexIfNeeded(convs) == false)   // second call is a no-op
    }

    // MARK: blended ranking

    @Test func exactMatchesAreNeverBuriedByFuzzyOnes() {
        let lexical = [(index: 0, score: 5.2, snippet: "the \u{1}exact\u{2} phrase", matchCount: 3),
                       (index: 2, score: 0.4, snippet: "weak \u{1}match\u{2}", matchCount: 1)]
        let semantic = [(index: 1, s: 0.62), (index: 0, s: 0.10)]
        let ranked = blendSearchRanking(lexical: lexical, semantic: semantic)
        // strongest text match on top, even though another conversation has a
        // much higher semantic score
        #expect(ranked[0].index == 0)
        #expect(ranked[0].score > ranked[1].score)
        // ... but the semantic-only hit outranks a weak text match
        #expect(ranked[1].index == 1)
        #expect(ranked[2].index == 2)
    }

    @Test func semanticOnlyHitsSurfaceWithNoSnippet() {
        let ranked = blendSearchRanking(lexical: [], semantic: [(index: 7, s: 0.4)])
        #expect(ranked.count == 1)
        #expect(ranked[0].index == 7 && ranked[0].snippet == nil && ranked[0].matchCount == 0)
    }

    @Test func degenerateBm25FallsBackToRankOrder() {
        // tiny corpora give bm25 ≈ 0 for everything; order must hold
        let lexical = [(index: 3, score: 0.0, snippet: "a", matchCount: 1),
                       (index: 9, score: 0.0, snippet: "b", matchCount: 1)]
        let ranked = blendSearchRanking(lexical: lexical, semantic: [])
        #expect(ranked.map(\.index) == [3, 9])
        #expect(ranked[0].lexNorm > ranked[1].lexNorm)
    }

    // MARK: semantic search with the real OS model (skipped if unavailable)

    @Test func conceptualQueryFindsChatSharingNoVocabulary() {
        let embedder = SemanticEmbedder()
        guard embedder.isAvailable else { return }
        // no token overlap between the query "how do I bake better bread" and
        // the sourdough conversation (starter/dough/loaf/flour — never "bake"
        // or "bread"); the tax conversation is the control
        let sourdough = embedder.embedConversation(
            title: "starter trouble",
            messages: ["My sourdough starter is not rising and the loaf comes out dense.",
                       "Feed it twice daily with equal parts flour and water, and keep it somewhere warm.",
                       "Should I use rye flour for the feeding or is all-purpose fine?"])
        let tax = embedder.embedConversation(
            title: "filing dates",
            messages: ["When are the quarterly estimated payments due this year?",
                       "The deadlines are April 15, June 16, September 15 and January 15.",
                       "Can I pay them online through my bank account?"])
        let query = embedder.embedPassage("how do I bake better bread")
        guard let sourdough, let tax, let query else {
            Issue.record("OS embedding present but returned nil")
            return
        }
        let hits = semanticSearchScores(queryVector: query, vectors: [tax, sourdough])
        #expect(hits.first?.index == 1)   // the bread chat, despite zero shared words
        let sourdoughScore = hits.first { $0.index == 1 }?.s ?? 0
        let taxScore = hits.first { $0.index == 0 }?.s ?? 0
        #expect(sourdoughScore > taxScore)
    }
}
