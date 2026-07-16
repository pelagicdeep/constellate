import Foundation
import NaturalLanguage
import Accelerate

// On-device semantic similarity. Uses ONLY NLEmbedding.sentenceEmbedding — the
// sentence encoder that ships inside macOS. That API has no asset-download
// surface at all (unlike NLContextualEmbedding, which is deliberately not
// used), so the offline guarantee is structural: no code path in this app can
// request a model from the network. If the OS embedding is unavailable for the
// language, callers fall back to TF-IDF and say so in the UI.

public final class SemanticEmbedder {
    private let embedding: NLEmbedding?
    public let dimension: Int
    public var isAvailable: Bool { embedding != nil }
    /// Offline-only guarantee: NLContextualEmbedding (the only NL API with a
    /// network asset request) is never used. See EmbeddingTests.
    public static let usesContextualEmbedding = false

    public init(language: NLLanguage = .english) {
        embedding = NLEmbedding.sentenceEmbedding(for: language)
        dimension = embedding?.dimension ?? 0
    }

    /// Whole-conversation vector: chunk into passages, embed each, take the
    /// length-weighted mean, L2-normalize. Cosine of two such vectors is the
    /// semantic similarity.
    public func embedConversation(title: String, messages: [String]) -> [Float]? {
        embedText(([title] + messages).joined(separator: "\n"))
    }

    /// Single-passage vector (e.g. a conversation's opening question).
    public func embedPassage(_ text: String) -> [Float]? {
        embedText(text)
    }

    private func embedText(_ text: String) -> [Float]? {
        guard let embedding else { return nil }
        let chunks = Self.chunk(text)
        guard !chunks.isEmpty else { return nil }
        var acc = [Double](repeating: 0, count: dimension)
        var total = 0.0
        for chunk in chunks {
            guard let v = embedding.vector(for: chunk), v.count == dimension else { continue }
            let w = Double(chunk.count)
            for i in 0..<dimension { acc[i] += v[i] * w }
            total += w
        }
        guard total > 0 else { return nil }
        var norm = 0.0
        for i in 0..<dimension {
            acc[i] /= total
            norm += acc[i] * acc[i]
        }
        norm = norm.squareRoot()
        guard norm > 0 else { return nil }
        return acc.map { Float($0 / norm) }
    }

    /// Split text into passages of at most `maxLength` characters on line
    /// boundaries (overlong lines wrap greedily at word boundaries), capped at
    /// `maxChunks` so a pathological 100 KB message stays a bounded cost.
    public static func chunk(_ text: String, maxLength: Int = 800, maxChunks: Int = 24) -> [String] {
        var chunks: [String] = []
        var current = ""
        func emit(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty && chunks.count < maxChunks { chunks.append(t) }
        }
        func flush() {
            emit(current)
            current = ""
        }
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if chunks.count >= maxChunks { break }
            if rawLine.count <= maxLength {
                if current.count + rawLine.count + 1 > maxLength { flush() }
                current += (current.isEmpty ? "" : "\n") + rawLine
                continue
            }
            flush()
            var buffer = ""
            for word in rawLine.split(separator: " ", omittingEmptySubsequences: true) {
                if chunks.count >= maxChunks { break }
                if word.count > maxLength {
                    emit(buffer)
                    buffer = ""
                    emit(String(word.prefix(maxLength)))
                    continue
                }
                if buffer.count + word.count + 1 > maxLength {
                    emit(buffer)
                    buffer = ""
                }
                buffer += (buffer.isEmpty ? "" : " ") + word
            }
            emit(buffer)
        }
        flush()
        return chunks
    }
}

/// Cosine of two L2-normalized vectors (= dot product).
public func embeddingCosine(_ a: [Float], _ b: [Float]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 0 }
    var result: Float = 0
    vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(a.count))
    return Double(result)
}

/// Similarity for linking: static sentence embeddings are anisotropic — on a
/// real corpus UNRELATED conversations already sit near cosine 0.5, so raw
/// cosines have almost no contrast and the disparity filter's uniform-share
/// null model sees nothing significant. Centering at 0.5 and rescaling
/// restores contrast: unrelated ≈ 0, strongly related → 1.
public func semanticSimilarity(_ a: [Float], _ b: [Float]) -> Double {
    max(0, (embeddingCosine(a, b) - 0.5) * 2)
}

/// Stable per-conversation content hash for the embedding cache: any change
/// to the title or message text invalidates the cached vector.
public func embeddingContentHash(_ c: Conversation) -> String {
    hashId(c.title + "\u{1}" + c.messages.map(\.text).joined(separator: "\u{1}"))
}

/// Load cached vectors and embed whatever is missing or stale, writing new
/// vectors back to the store. `embed` is injected so tests can run without
/// the OS model. Returns one optional vector per conversation.
public func ensureEmbeddings(convs: [Conversation],
                             cachePrefix: String = "",
                             store: ConversationStore?,
                             embed: (Conversation) -> [Float]?,
                             progress: ((Int, Int) -> Void)? = nil) -> [[Float]?] {
    var out = [[Float]?](repeating: nil, count: convs.count)
    var missing: [Int] = []
    for (i, c) in convs.enumerated() {
        let hash = embeddingContentHash(c)
        if let cached = store?.embeddingLoad(id: cachePrefix + c.id), cached.hash == hash {
            out[i] = cached.vector
        } else {
            missing.append(i)
        }
    }
    for (done, i) in missing.enumerated() {
        let c = convs[i]
        if let v = embed(c) {
            out[i] = v
            store?.embeddingSave(id: cachePrefix + c.id, hash: embeddingContentHash(c), vector: v)
        }
        if done % 25 == 0 || done == missing.count - 1 {
            progress?(done + 1, missing.count)
        }
    }
    return out
}

/// Top-K nearest neighbors per conversation by embedding cosine — the
/// semantic engine's candidate lists, same shape as the TF-IDF `cands`.
/// `adjusted` selects the anisotropy-corrected similarity (linking engine);
/// pass false for raw cosine (recurrence near-duplicate detection, whose
/// cutoffs are calibrated on raw values).
public func semanticCands(_ vectors: [[Float]?], topK: Int = 12, floor: Double = 0.03,
                          adjusted: Bool = true) -> [[(j: Int, s: Double)]] {
    let n = vectors.count
    var cands = [[(j: Int, s: Double)]](repeating: [], count: n)
    for i in 0..<n {
        guard let vi = vectors[i] else { continue }
        var scored: [(j: Int, s: Double)] = []
        for j in 0..<n where j != i {
            guard let vj = vectors[j] else { continue }
            let s = adjusted ? semanticSimilarity(vi, vj) : embeddingCosine(vi, vj)
            if s > floor { scored.append((j, s)) }
        }
        scored.sort { $0.s != $1.s ? $0.s > $1.s : $0.j < $1.j }
        cands[i] = Array(scored.prefix(topK))
    }
    return cands
}

/// Blended engine: mean of the semantic cosine and the TF-IDF cosine over the
/// union of both engines' candidates — meaning plus rare-specifics.
public func blendedCands(tfidf: [[(j: Int, s: Double)]], vecs: [TermVector],
                         vectors: [[Float]?], topK: Int = 12) -> [[(j: Int, s: Double)]] {
    let semantic = semanticCands(vectors, topK: topK)
    let n = tfidf.count
    var cands = [[(j: Int, s: Double)]](repeating: [], count: n)
    for i in 0..<n {
        var partners = Set<Int>()
        for c in tfidf[i] { partners.insert(c.j) }
        if i < semantic.count { for c in semantic[i] { partners.insert(c.j) } }
        var scored: [(j: Int, s: Double)] = []
        for j in partners.sorted() {
            let lexical = dot(vecs[i], vecs[j])
            let sem: Double
            if let vi = vectors[i], let vj = vectors[j] {
                sem = semanticSimilarity(vi, vj)
            } else {
                sem = lexical
            }
            scored.append((j, (lexical + sem) / 2))
        }
        scored.sort { $0.s != $1.s ? $0.s > $1.s : $0.j < $1.j }
        cands[i] = Array(scored.prefix(topK))
    }
    return cands
}
