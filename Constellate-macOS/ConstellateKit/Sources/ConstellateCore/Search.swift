import Foundation

// Blended search: exact text matches (FTS5 bm25) fused with semantic
// similarity over the cached conversation embeddings. The two engines find
// different things — FTS nails names, identifiers and phrases; embeddings
// surface conceptually relevant chats that share no vocabulary with the
// query — so results are the union, scored so neither buries the other.

public struct SearchRanked {
    public let index: Int
    /// Lexical strength normalized 0…1 within this query's text hits
    /// (0 = the conversation contains no textual match at all).
    public let lexNorm: Double
    /// Anisotropy-corrected embedding similarity to the query (0 = none).
    public let semantic: Double
    /// lexNorm + semantic. The best text match carries lexNorm 1.0, and a
    /// realistic semantic score tops out well under that, so an exact match
    /// can never be buried under fuzzy ones; a semantic-only hit still
    /// surfaces above weak text matches when its similarity is strong.
    public let score: Double
    public let snippet: String?      // \u{1}…\u{2} mark the matched terms
    public let matchCount: Int       // matching messages (0 = semantic-only)

    public init(index: Int, lexNorm: Double, semantic: Double, score: Double,
                snippet: String?, matchCount: Int) {
        self.index = index
        self.lexNorm = lexNorm
        self.semantic = semantic
        self.score = score
        self.snippet = snippet
        self.matchCount = matchCount
    }
}

/// Rank conversations against an embedded query, with the same anisotropy
/// correction the linking engine uses — (cos − baseline) / (1 − baseline) —
/// but the baseline MEASURED per query instead of assumed. Linking centers at
/// 0.5 because unrelated conversation-to-conversation cosines cluster there;
/// query-to-conversation cosines have a different, query-dependent baseline
/// (measured on the real corpus: median ≈ −0.05…0.19, relevant hits 0.4–0.6),
/// so a fixed 0.5 center would zero out every real result. The query's median
/// cosine over the corpus IS its unrelated-pair baseline, so we center there
/// (needs a real sample; below 8 vectors the center stays at 0).
public func semanticSearchScores(queryVector: [Float]?, vectors: [[Float]?],
                                 floor: Double = 0.15, top: Int = 60) -> [(index: Int, s: Double)] {
    guard let q = queryVector else { return [] }
    var cosines: [(index: Int, c: Double)] = []
    for (i, v) in vectors.enumerated() {
        guard let v else { continue }
        cosines.append((i, embeddingCosine(q, v)))
    }
    guard !cosines.isEmpty else { return [] }
    var center = 0.0
    if cosines.count >= 8 {
        let sorted = cosines.map(\.c).sorted()
        center = max(0, sorted[sorted.count / 2])
    }
    var scored: [(index: Int, s: Double)] = []
    for (i, c) in cosines {
        let s = max(0, (c - center) / (1 - center))
        if s > floor { scored.append((i, s)) }
    }
    scored.sort { $0.s != $1.s ? $0.s > $1.s : $0.index < $1.index }
    return Array(scored.prefix(top))
}

/// Fuse lexical hits (index-mapped FTS results, bm25 goodness) with semantic
/// scores into one ranked list.
public func blendSearchRanking(lexical: [(index: Int, score: Double, snippet: String, matchCount: Int)],
                               semantic: [(index: Int, s: Double)],
                               limit: Int = 60) -> [SearchRanked] {
    let maxLex = lexical.map(\.score).max() ?? 0
    var semByIndex = [Int: Double]()
    for s in semantic { semByIndex[s.index] = s.s }

    var out: [SearchRanked] = []
    var seen = Set<Int>()
    for (rank, hit) in lexical.enumerated() {
        // degenerate bm25 (all ~0 on tiny corpora) falls back to rank order
        let norm = maxLex > 1e-9 ? hit.score / maxLex
                                 : 1.0 - Double(rank) / Double(max(1, lexical.count))
        let sem = semByIndex[hit.index] ?? 0
        out.append(SearchRanked(index: hit.index, lexNorm: norm, semantic: sem,
                                score: norm + sem, snippet: hit.snippet,
                                matchCount: hit.matchCount))
        seen.insert(hit.index)
    }
    for s in semantic where !seen.contains(s.index) {
        out.append(SearchRanked(index: s.index, lexNorm: 0, semantic: s.s,
                                score: s.s, snippet: nil, matchCount: 0))
    }
    out.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
    return Array(out.prefix(limit))
}
