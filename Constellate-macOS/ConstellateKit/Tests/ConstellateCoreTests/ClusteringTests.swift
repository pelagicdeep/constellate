import Testing
@testable import ConstellateCore

// Louvain community detection + the Gemini attachment-metadata fix. Together
// these guard against the giant-blob failure: Takeout subtitles injected
// png/screenshot vocabulary into hundreds of chats, TF-IDF linked them, and
// connected-components clustering collapsed 84% of a real 1,129-conversation
// import into one cluster.
@Suite("Louvain clustering") struct ClusteringTests {

    private func vec(_ term: String) -> TermVector {
        var v = TermVector()
        v.add(term, 1.0)
        return v
    }

    @Test func separatesTopicsOnMultiTopicCorpus() {
        // 3 topic cliques × 12 nodes, plus weak cross-topic links
        var edges: [Edge] = []
        var vecs: [TermVector] = []
        for topic in 0..<3 {
            let base = topic * 12
            for i in 0..<12 {
                vecs.append(vec("topic\(topic)"))
                for j in (i + 1)..<12 {
                    edges.append(Edge(a: base + i, b: base + j, w: 0.5))
                }
            }
        }
        edges.append(Edge(a: 3, b: 14, w: 0.05))
        edges.append(Edge(a: 15, b: 27, w: 0.05))
        edges.append(Edge(a: 5, b: 29, w: 0.05))
        let (clusters, byConv) = buildClusters(convCount: 36, edges: edges, vecs: vecs)
        #expect(clusters.count >= 3)
        #expect(clusters[0].members.count <= 12)          // largest is one topic, not half the corpus
        // no community mixes topics
        for c in clusters {
            let topics = Set(c.members.map { $0 / 12 })
            #expect(topics.count == 1, "community \(c.label) mixes topics \(topics)")
        }
        // and the three topics land in three different communities
        #expect(Set([byConv[0], byConv[12], byConv[24]]).count == 3)
        #expect(clusters.contains { $0.label.contains("topic0") })
    }

    @Test func giantBlobCannotReturn() {
        // The failure shape: many real topics chained into ONE connected
        // component by weak noise bridges (what shared attachment tokens did).
        // Connected components put all 100 nodes in one cluster; modularity
        // must keep the largest community well under half the corpus.
        var edges: [Edge] = []
        var vecs: [TermVector] = []
        for topic in 0..<10 {
            let base = topic * 10
            for i in 0..<10 {
                vecs.append(vec("subject\(topic)"))
                for j in (i + 1)..<10 {
                    edges.append(Edge(a: base + i, b: base + j, w: 0.4))
                }
            }
            if topic > 0 {   // weak bridge chaining every topic into one component
                edges.append(Edge(a: (topic - 1) * 10 + 9, b: topic * 10, w: 0.05))
            }
        }
        // sanity: this IS one connected component
        var parent = Array(0..<100)
        func find(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        for e in edges { let a = find(e.a), b = find(e.b); if a != b { parent[a] = b } }
        #expect(Set((0..<100).map { find($0) }).count == 1)

        let (clusters, _) = buildClusters(convCount: 100, edges: edges, vecs: vecs)
        #expect(clusters.count >= 5)
        #expect(clusters[0].members.count < 50, "largest community must stay well under half the corpus")
        #expect(clusters[0].members.count <= 20)
    }

    @Test func isolatedNodesStayUnclustered() {
        let vecs = (0..<5).map { _ in vec("x") }
        let edges = [Edge(a: 0, b: 1, w: 0.5)]
        let (clusters, byConv) = buildClusters(convCount: 5, edges: edges, vecs: vecs)
        #expect(clusters.count == 1)
        #expect(byConv[2] == -1 && byConv[3] == -1 && byConv[4] == -1)
    }
}

@Suite("Gemini attachment metadata") struct GeminiAttachmentTests {

    private func entry(_ title: String, _ time: String, _ subtitles: [String]) -> [String: Any] {
        ["header": "Gemini", "title": title, "time": time,
         "subtitles": subtitles.map { ["name": $0] }]
    }

    @Test func attachmentSubtitlesAreRejectedProseKept() {
        let json: [Any] = [
            entry("Prompted analyze this chart", "2026-01-01T10:00:00Z",
                  ["Attached 1 file.", "-  Screenshot 2026-06-12 at 1.14.40 PM.png"]),
            entry("Prompted why is the sky blue", "2026-01-01T10:05:00Z",
                  ["Rayleigh scattering favors shorter wavelengths."]),
        ]
        let convs = parseGeminiTakeout(json)
        #expect(convs.count == 1)   // same 40-min session
        let texts = convs[0].messages.map(\.text)
        #expect(texts == ["analyze this chart",
                          "why is the sky blue",
                          "Rayleigh scattering favors shorter wavelengths."])
        #expect(!texts.joined().lowercased().contains("png"))
        #expect(!texts.joined().lowercased().contains("screenshot"))
    }

    @Test func bareFilenameSubtitlesAreRejected() {
        let json: [Any] = [
            entry("Prompted crop this photo", "2026-01-01T10:00:00Z",
                  ["IMG_2041.HEIC", "vacation-photo.jpeg", "notes.pdf", "The crop looks good now."]),
        ]
        let convs = parseGeminiTakeout(json)
        #expect(convs[0].messages.map(\.text) == ["crop this photo", "The crop looks good now."])
    }

    @Test func importedPromptPrefixIsStripped() {
        let json: [Any] = [entry("Imported prompt review my resume", "2026-01-01T10:00:00Z", [])]
        let convs = parseGeminiTakeout(json)
        #expect(convs[0].messages[0].text == "review my resume")
        #expect(convs[0].title == "review my resume")
    }

    @Test func attachmentOnlyEntryBecomesNeutralTurn() {
        let json: [Any] = [
            entry("", "2026-01-01T10:00:00Z", ["-  IMG_2041.png"]),
            entry("Prompted describe it", "2026-01-01T10:02:00Z", []),
        ]
        let convs = parseGeminiTakeout(json)
        #expect(convs.count == 1)
        #expect(convs[0].messages.map(\.text) == ["[attachment]", "describe it"])
        #expect(!convs[0].messages[0].text.lowercased().contains("img"))
    }

    @Test func emptyEntryWithoutAttachmentIsDropped() {
        let json: [Any] = [
            entry("", "2026-01-01T10:00:00Z", []),
            entry("Prompted hello there", "2026-01-01T12:00:00Z", []),
        ]
        let convs = parseGeminiTakeout(json)
        #expect(convs.count == 1)
        #expect(convs[0].messages.count == 1)
    }
}

// Link explanations for the sidebar's weakest-link preview.
@Suite("Shared terms") struct SharedTermsTests {
    @Test func rankedByContributionToSimilarity() {
        var a = TermVector()
        a.add("university", 0.6); a.add("applicant", 0.5); a.add("banana", 0.4)
        var b = TermVector()
        b.add("person", 0.9); b.add("applicant", 0.7); b.add("university", 0.3)
        // contributions: applicant 0.35, university 0.18; banana/person unshared
        #expect(sharedTopTerms(a, b, 4) == ["applicant", "university"])
        #expect(sharedTopTerms(a, b, 1) == ["applicant"])
        #expect(sharedTopTerms(TermVector(), b, 3).isEmpty)
    }
}

// Statistical link significance replaces the arbitrary global threshold.
@Suite("Disparity filter") struct DisparityTests {

    // Hand-computed on a star + pair graph. Node 0 has edges .6/.3/.1 (s=1, k=3):
    // alpha(.6)=(0.4)^2=0.16, alpha(.3)=0.49, alpha(.1)=0.81. Node 1 (s=1.1,k=2):
    // alpha(.6)=0.4545, alpha(.5)=0.5455. Node 2 (s=0.8,k=2): alpha(.5)=0.375,
    // alpha(.3)=0.625. Nodes 3,4,5 have degree 1 → their links always survive.
    private let edges = [Edge(a: 0, b: 1, w: 0.6), Edge(a: 0, b: 2, w: 0.3),
                         Edge(a: 0, b: 3, w: 0.1), Edge(a: 1, b: 2, w: 0.5),
                         Edge(a: 4, b: 5, w: 0.4)]

    private func pairs(_ es: [Edge]) -> [[Int]] { es.map { [$0.a, $0.b] } }

    @Test func handComputedAlphas() {
        #expect(pairs(disparityFilter(edges, convCount: 6, alpha: 0.05)) == [[0, 3], [4, 5]])
        #expect(pairs(disparityFilter(edges, convCount: 6, alpha: 0.2)) == [[0, 1], [0, 3], [4, 5]])
        #expect(pairs(disparityFilter(edges, convCount: 6, alpha: 0.5)) == [[0, 1], [0, 2], [0, 3], [1, 2], [4, 5]])
        // boundary: alpha(.6 at node 0) ≈ 0.16 — kept just above, dropped just below
        #expect(pairs(disparityFilter(edges, convCount: 6, alpha: 0.161)).contains([0, 1]))
        #expect(!pairs(disparityFilter(edges, convCount: 6, alpha: 0.159)).contains([0, 1]))
    }

    @Test func unionRuleKeepsEdgeSignificantForOneEndpointOnly() {
        // edge (1,2): node1 alpha=0.5455, node2 alpha=0.375 → kept at 0.4 via node2
        #expect(pairs(disparityFilter(edges, convCount: 6, alpha: 0.4)).contains([1, 2]))
    }

    @Test func matchesWebReference() {
        let ref = refDict("disparity")
        let synth = ref["synthetic"] as! [String: Any]
        let inEdges = (synth["edges"] as! [[Any]]).map {
            Edge(a: intValue($0[0]), b: intValue($0[1]), w: doubleValue($0[2]))
        }
        let n = intValue(synth["N"])
        for (key, expected) in synth["kept"] as! [String: [[Any]]] {
            let kept = disparityFilter(inEdges, convCount: n, alpha: Double(key)!)
            #expect(kept.map { [$0.a, $0.b] } == expected.map { [intValue($0[0]), intValue($0[1])] },
                    "alpha \(key)")
        }
    }
}
