import Foundation

// Duplicate conversations: overlapping provider exports import the same chat
// under different ids (the real corpus holds several title-identical Gemini
// re-imports). Exact duplicates share a content hash; near-duplicates are
// caught by embedding cosine with strict guards so paraphrased-but-different
// chats (recurring questions) never merge.

public struct DuplicateGroup: Sendable {
    /// Conversation indices, keeper first (most messages → most words →
    /// earliest created), then chronological.
    public let members: [Int]
    public let exact: Bool
    /// Minimum pairwise raw cosine inside the group (1.0 for exact groups).
    public let similarity: Double
}

public func findDuplicateGroups(convs: [Conversation], vectors: [[Float]?]) -> [DuplicateGroup] {
    let n = convs.count
    guard n > 1 else { return [] }
    var parent = Array(0..<n)
    func find(_ x: Int) -> Int {
        var x = x
        while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
        return x
    }
    func union(_ a: Int, _ b: Int) {
        let ra = find(a), rb = find(b)
        if ra != rb { parent[ra] = rb }
    }

    // exact: identical title + message text (the embedding-cache hash)
    var byHash: [String: [Int]] = [:]
    for (i, c) in convs.enumerated() {
        byHash[embeddingContentHash(c), default: []].append(i)
    }
    for group in byHash.values where group.count > 1 {
        for i in group.dropFirst() { union(group[0], i) }
    }

    // near: very high cosine, with guards — 0.995 alone, or 0.97 plus an
    // identical normalized title and comparable message counts. Recurring
    // questions (same ask, different content) sit well below 0.97 as whole
    // conversations and keep distinct titles.
    if !vectors.isEmpty {
        let cands = semanticCands(vectors, topK: 4, floor: 0.96, adjusted: false)
        for i in 0..<min(n, cands.count) {
            for c in cands[i] where c.j > i {
                let a = convs[i], b = convs[c.j]
                let sameTitle = normalizedUnit(a.title) == normalizedUnit(b.title)
                let comparable = max(a.msgCount, b.msgCount) <= 2 * max(1, min(a.msgCount, b.msgCount))
                if c.s >= 0.995 || (c.s >= 0.97 && sameTitle && comparable) {
                    union(i, c.j)
                }
            }
        }
    }

    var groups: [Int: [Int]] = [:]
    for i in 0..<n { groups[find(i), default: []].append(i) }

    func cosine(_ i: Int, _ j: Int) -> Double? {
        guard i < vectors.count, j < vectors.count,
              let a = vectors[i], let b = vectors[j] else { return nil }
        return embeddingCosine(a, b)
    }

    var out: [DuplicateGroup] = []
    for members in groups.values where members.count > 1 {
        let keeper = members.min { a, b in
            if convs[a].msgCount != convs[b].msgCount { return convs[a].msgCount > convs[b].msgCount }
            if convs[a].words != convs[b].words { return convs[a].words > convs[b].words }
            if convs[a].created != convs[b].created { return convs[a].created < convs[b].created }
            return a < b
        }!
        let rest = members.filter { $0 != keeper }
            .sorted { convs[$0].created != convs[$1].created ? convs[$0].created < convs[$1].created : $0 < $1 }
        let hashes = Set(members.map { embeddingContentHash(convs[$0]) })
        var minCos = 1.0
        for (x, i) in members.enumerated() {
            for j in members[(x + 1)...] {
                if let c = cosine(i, j) { minCos = min(minCos, c) }
            }
        }
        out.append(DuplicateGroup(members: [keeper] + rest,
                                  exact: hashes.count == 1,
                                  similarity: hashes.count == 1 ? 1.0 : minCos))
    }
    out.sort { a, b in
        a.members.count != b.members.count ? a.members.count > b.members.count
            : a.similarity != b.similarity ? a.similarity > b.similarity
            : a.members[0] < b.members[0]
    }
    return out
}
