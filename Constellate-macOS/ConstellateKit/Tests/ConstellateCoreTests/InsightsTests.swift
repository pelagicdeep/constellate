import Testing
import Foundation
@testable import ConstellateCore


private func normalize3(_ v: [Float]) -> [Float] {
    var norm: Double = 0
    for x in v { norm += Double(x) * Double(x) }
    let n = Float(norm.squareRoot())
    return v.map { $0 / n }
}

@Suite("Structural gaps") struct GapTests {

    // Three communities: A and B are conceptually adjacent (high centroid
    // similarity) but share ZERO edges — the planted gap. C is dissimilar to
    // both and heavily linked to A, so it must not outrank the gap.
    private func fixture() -> (clusters: [Cluster], edges: [Edge], vectors: [[Float]?]) {
        // 12 conversations: A = 0-3, B = 4-7, C = 8-11
        var vectors = [[Float]?]()
        for i in 0..<4 { vectors.append([1, Float(i) * 0.01, 0]) }          // A ~ [1,0,0]
        for i in 0..<4 { vectors.append([0.95, 0.3, Float(i) * 0.01]) }     // B close to A
        for _ in 0..<4 { vectors.append([0, 0, 1]) }                        // C orthogonal
        vectors = vectors.map { normalize3($0!) }
        let clusters = [Cluster(label: "A", members: [0, 1, 2, 3]),
                        Cluster(label: "B", members: [4, 5, 6, 7]),
                        Cluster(label: "C", members: [8, 9, 10, 11])]
        var edges: [Edge] = []
        for i in 0..<4 {           // dense intra-A, intra-B, intra-C
            for j in (i + 1)..<4 {
                edges.append(Edge(a: i, b: j, w: 0.5))
                edges.append(Edge(a: 4 + i, b: 4 + j, w: 0.5))
                edges.append(Edge(a: 8 + i, b: 8 + j, w: 0.5))
            }
        }
        edges.append(Edge(a: 0, b: 8, w: 0.3))    // A—C touch (expected, observed)
        edges.append(Edge(a: 1, b: 9, w: 0.3))
        return (clusters, edges, vectors)
    }

    @Test func plantedGapRanksFirstWithBridge() {
        let (clusters, edges, vectors) = fixture()
        let centroids = communityCentroids(clusters: clusters, vectors: vectors)
        let gaps = structuralGaps(
            clusters: clusters, edges: edges,
            centroidSimilarity: { a, b in
                guard let ca = centroids[a], let cb = centroids[b] else { return 0 }
                return embeddingCosine(ca, cb)
            },
            pairSimilarity: { a, b in
                guard let va = vectors[a], let vb = vectors[b] else { return 0 }
                return embeddingCosine(va, vb)
            },
            minMembers: 3, minCentroidSimilarity: 0.5, top: 5)
        #expect(!gaps.isEmpty)
        let top = gaps[0]
        #expect(Set([top.communityA, top.communityB]) == Set([0, 1]), "A–B must be the top gap")
        #expect(top.observedEdges == 0)
        #expect(top.expectedEdges > 1)
        #expect(top.centroidSimilarity > 0.9)
        // bridge crosses the two communities, is unlinked, and is a near pair
        let bridge = try! #require(top.bridge)
        #expect((0...3).contains(bridge.a) != (0...3).contains(bridge.b))
        #expect(bridge.similarity > 0.9)
        // the dissimilar pair (A,C or B,C) never appears above the planted gap
        for g in gaps.dropFirst() {
            #expect(g.score <= top.score)
        }
    }

    @Test func smallCommunitiesAndDissimilarPairsAreExcluded() {
        let (clusters, edges, vectors) = fixture()
        var small = clusters
        small[1] = Cluster(label: "B", members: [4, 5])   // below minMembers
        let centroids = communityCentroids(clusters: small, vectors: vectors)
        let gaps = structuralGaps(
            clusters: small, edges: edges,
            centroidSimilarity: { a, b in
                guard let ca = centroids[a], let cb = centroids[b] else { return 0 }
                return embeddingCosine(ca, cb)
            },
            pairSimilarity: { _, _ in 0 },
            minMembers: 3, minCentroidSimilarity: 0.5, top: 5)
        #expect(!gaps.contains { Set([$0.communityA, $0.communityB]) == Set([0, 1]) })
        // A–C centroid similarity ~0 → excluded by the similarity floor
        #expect(!gaps.contains { Set([$0.communityA, $0.communityB]) == Set([0, 2]) })
    }
}

@Suite("Recurrence") struct RecurrenceTests {

    private func conv(_ i: Int, _ provider: String, _ opener: String, day: Double) -> Conversation {
        let ts = 1_700_000_000_000 + day * 86_400_000
        return finishConv(Conversation(id: "\(provider):\(i)", provider: provider, title: "t\(i)",
                                       model: "", created: ts, updated: ts,
                                       messages: [Message(role: .user, text: opener, ts: ts)]))
    }

    @Test func nearDuplicateOpenersGroupAcrossProvidersAndTime() {
        let convs = [
            conv(0, "chatgpt", "how do I fix my sourdough starter not rising", day: 0),
            conv(1, "claude", "why is my sourdough starter not rising at all", day: 200),
            conv(2, "gemini", "sourdough starter still is not rising, why", day: 420),
            conv(3, "chatgpt", "best hiking trails near yosemite valley", day: 10),
            // same topic (sourdough), DIFFERENT question — must not group
            conv(4, "claude", "what hydration ratio should I use for sourdough bread", day: 30),
        ]
        // fake question vectors: 0,1,2 nearly identical; 4 same topic but apart; 3 far
        let raw: [[Float]] = [
            [1, 0, 0], [0.995, 0.0999, 0], [0.99, 0.14, 0],
            [0, 0, 1],
            [0.8, 0.6, 0],
        ]
        let q: [[Float]?] = raw.map { normalize3($0) }
        let groups = recurrenceGroups(convs: convs, questionVectors: q, cutoff: 0.95)
        #expect(groups.count == 1)
        let g = groups[0]
        #expect(g.members == [0, 1, 2])
        #expect(g.providers == ["chatgpt", "claude", "gemini"])
        #expect(abs((g.lastTs - g.firstTs) / 86_400_000 - 420) < 1)
        #expect(g.question.contains("sourdough starter"))
        // longer span must outscore the same count in a day
        let quick = [conv(5, "chatgpt", "recurring question about x y z", day: 0),
                     conv(6, "chatgpt", "recurring question about x y z again", day: 0.2),
                     conv(7, "chatgpt", "recurring question about x y z once more", day: 0.4)]
        let qv: [[Float]?] = [[1, 0, 0], [1, 0, 0], [1, 0, 0]]
        let fast = recurrenceGroups(convs: quick, questionVectors: qv, cutoff: 0.95)
        #expect(fast.count == 1 && fast[0].score < g.score)
    }

    @Test func trivialAndAttachmentOpenersAreIgnored() {
        #expect(openingQuestion(conv(0, "gemini", "[attachment]", day: 0)) == nil)
        #expect(openingQuestion(conv(1, "gemini", "hi", day: 0)) == nil)
        #expect(openingQuestion(conv(2, "gemini", "ok thanks", day: 0)) == nil)   // < 3 tokens
        #expect(openingQuestion(conv(3, "gemini", "how do I bake bread", day: 0)) != nil)
        var noUser = conv(4, "gemini", "x", day: 0)
        noUser.messages = [Message(role: .assistant, text: "hello there friend", ts: 0)]
        #expect(openingQuestion(noUser) == nil)
    }
}
