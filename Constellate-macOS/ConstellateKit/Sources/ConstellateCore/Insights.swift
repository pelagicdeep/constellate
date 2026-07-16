import Foundation

// Insights over the linked archive, all local math:
// — structural gaps: pairs of topic communities that are conceptually adjacent
//   (high centroid similarity) yet nearly untouched by edges (observed
//   inter-community edges far below the configuration-model expectation
//   kA·kB/2m, the same null model modularity uses — degrees and m counted
//   unweighted so observed and expected share units);
// — recurrence: groups of conversations whose OPENING QUESTIONS are
//   near-duplicates, ranked by how often and over how long they recur.

public struct StructuralGap {
    public let communityA: Int
    public let communityB: Int
    public let centroidSimilarity: Double
    public let observedEdges: Int
    public let expectedEdges: Double
    /// centroidSimilarity × how far below expectation the connection is (0…1).
    public let score: Double
    /// Closest unlinked conversation pair across the two communities.
    public let bridge: (a: Int, b: Int, similarity: Double)?
}

public func structuralGaps(clusters: [Cluster], edges: [Edge],
                           centroidSimilarity: (Int, Int) -> Double,
                           pairSimilarity: (Int, Int) -> Double,
                           minMembers: Int = 3,
                           minCentroidSimilarity: Double = 0.5,
                           top: Int = 10) -> [StructuralGap] {
    let eligible = clusters.indices.filter { clusters[$0].members.count >= minMembers }
    guard eligible.count >= 2, !edges.isEmpty else { return [] }

    // community index per conversation, unweighted degrees, cross counts
    var community = [Int: Int]()
    for ci in eligible {
        for m in clusters[ci].members { community[m] = ci }
    }
    var degree = [Int: Int]()          // per community, sum of member degrees
    var observed = [Int: [Int: Int]]() // pair counts, smaller index first
    var totalEdges = 0
    var linked = Set<Int64>()
    for e in edges {
        totalEdges += 1
        linked.insert(Int64(min(e.a, e.b)) << 32 | Int64(max(e.a, e.b)))
        let ca = community[e.a], cb = community[e.b]
        if let ca { degree[ca, default: 0] += 1 }
        if let cb { degree[cb, default: 0] += 1 }
        if let ca, let cb, ca != cb {
            let lo = min(ca, cb), hi = max(ca, cb)
            observed[lo, default: [:]][hi, default: 0] += 1
        }
    }

    var gaps: [StructuralGap] = []
    for (i, ca) in eligible.enumerated() {
        for cb in eligible[(i + 1)...] {
            let cs = centroidSimilarity(ca, cb)
            guard cs >= minCentroidSimilarity else { continue }
            let expected = Double(degree[ca] ?? 0) * Double(degree[cb] ?? 0) / (2 * Double(totalEdges))
            let obs = observed[min(ca, cb)]?[max(ca, cb)] ?? 0
            // deficit normalized against at least one expected edge, so tiny
            // expectations don't manufacture "gaps"; ≥ expectation → no gap
            let deficit = (expected - Double(obs)) / max(expected, 1)
            guard deficit > 0 else { continue }
            gaps.append(StructuralGap(communityA: ca, communityB: cb,
                                      centroidSimilarity: cs,
                                      observedEdges: obs, expectedEdges: expected,
                                      score: cs * deficit, bridge: nil))
        }
    }
    gaps.sort { $0.score != $1.score ? $0.score > $1.score
                : ($0.communityA, $0.communityB) < ($1.communityA, $1.communityB) }
    // diversity: one theme (e.g. many photo-editing sub-communities) must not
    // monopolize the list — each community may appear at most twice
    var appearances = [Int: Int]()
    var picked: [StructuralGap] = []
    for gap in gaps where picked.count < top {
        if appearances[gap.communityA, default: 0] >= 2 { continue }
        if appearances[gap.communityB, default: 0] >= 2 { continue }
        appearances[gap.communityA, default: 0] += 1
        appearances[gap.communityB, default: 0] += 1
        picked.append(gap)
    }
    // bridges only for the returned gaps (O(|A|·|B|) each)
    return picked.map { gap in
        var best: (a: Int, b: Int, similarity: Double)? = nil
        for a in clusters[gap.communityA].members {
            for b in clusters[gap.communityB].members {
                let key = Int64(min(a, b)) << 32 | Int64(max(a, b))
                if linked.contains(key) { continue }
                let s = pairSimilarity(a, b)
                if s > (best?.similarity ?? -1) { best = (a, b, s) }
            }
        }
        return StructuralGap(communityA: gap.communityA, communityB: gap.communityB,
                             centroidSimilarity: gap.centroidSimilarity,
                             observedEdges: gap.observedEdges, expectedEdges: gap.expectedEdges,
                             score: gap.score, bridge: best)
    }
}

/// L2-normalized mean of member embedding vectors, per community.
public func communityCentroids(clusters: [Cluster], vectors: [[Float]?]) -> [[Float]?] {
    clusters.map { cluster in
        var acc: [Double]? = nil
        var n = 0
        for m in cluster.members {
            guard m < vectors.count, let v = vectors[m] else { continue }
            if acc == nil { acc = [Double](repeating: 0, count: v.count) }
            for i in 0..<v.count { acc![i] += Double(v[i]) }
            n += 1
        }
        guard var a = acc, n > 0 else { return nil }
        var norm = 0.0
        for i in 0..<a.count { a[i] /= Double(n); norm += a[i] * a[i] }
        norm = norm.squareRoot()
        guard norm > 0 else { return nil }
        return a.map { Float($0 / norm) }
    }
}

/// TF-IDF fallback centroid: normalized term-weight sum of members.
public func communityCentroidsTFIDF(clusters: [Cluster], vecs: [TermVector]) -> [TermVector] {
    clusters.map { cluster in
        var sum = TermVector()
        for m in cluster.members where m < vecs.count {
            let v = vecs[m]
            for t in 0..<v.count { sum.add(v.terms[t], v.values[t]) }
        }
        var norm = 0.0
        for t in 0..<sum.count { norm += sum.values[t] * sum.values[t] }
        norm = norm.squareRoot()
        if norm > 0 {
            for t in 0..<sum.count { sum.set(sum.terms[t], sum.values[t] / norm) }
        }
        return sum
    }
}

// MARK: - Recurrence

public struct RecurrenceGroup {
    public let members: [Int]          // conversation indices, oldest first
    public let question: String        // the oldest member's opening question
    public let firstTs: Double
    public let lastTs: Double
    public let providers: [String]     // in order of first appearance
    /// count × (1 + log(1 + span/30 days)): seven asks across fourteen months
    /// beats two asks in a day.
    public let score: Double
}

/// A conversation's opening user message, or nil when it can't define a
/// recurring question: empty, attachment-only, or trivially short.
public func openingQuestion(_ c: Conversation) -> String? {
    guard let first = c.messages.first(where: { $0.role == .user }) else { return nil }
    let t = jsTrim(first.text)
    if t.isEmpty || t == "[attachment]" { return nil }
    if t.count < 12 { return nil }
    if t.split(separator: " ").count < 3 { return nil }
    return t
}

/// Group near-duplicate opening questions: union-find over question-vector
/// pairs with cosine ≥ cutoff (top-K neighbor pools keep this near-linear in
/// practice; 1,500 × 512-dim rows are sub-second with vDSP).
public func recurrenceGroups(convs: [Conversation], questionVectors: [[Float]?],
                             cutoff: Double, minCount: Int = 2) -> [RecurrenceGroup] {
    let n = convs.count
    var parent = Array(0..<n)
    func find(_ x: Int) -> Int {
        var x = x
        while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
        return x
    }
    let pools = semanticCands(questionVectors, topK: 8, floor: cutoff, adjusted: false)
    for i in 0..<n {
        for cand in pools[i] where cand.s >= cutoff {
            let a = find(i), b = find(cand.j)
            if a != b { parent[a] = b }
        }
    }
    var groups: [Int: [Int]] = [:]
    for i in 0..<n where questionVectors[i] != nil {
        groups[find(i), default: []].append(i)
    }
    var out: [RecurrenceGroup] = []
    for members in groups.values where members.count >= minCount {
        let sorted = members.sorted { convs[$0].created != convs[$1].created
                                      ? convs[$0].created < convs[$1].created : $0 < $1 }
        var providers: [String] = []
        for m in sorted where !providers.contains(convs[m].provider) {
            providers.append(convs[m].provider)
        }
        let first = convs[sorted[0]].created
        let last = convs[sorted[sorted.count - 1]].created
        let spanDays = max(0, (last - first) / 86_400_000)
        let score = Double(sorted.count) * (1 + log(1 + spanDays / 30))
        out.append(RecurrenceGroup(members: sorted,
                                   question: openingQuestion(convs[sorted[0]]) ?? convs[sorted[0]].title,
                                   firstTs: first, lastTs: last,
                                   providers: providers, score: score))
    }
    out.sort { $0.score != $1.score ? $0.score > $1.score : $0.members[0] < $1.members[0] }
    return out
}
