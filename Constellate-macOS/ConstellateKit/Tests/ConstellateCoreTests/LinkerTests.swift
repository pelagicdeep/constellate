import Foundation
import simd
import Testing
@testable import ConstellateCore

@Suite("Tokenizer")
struct TokenizerTests {
    @Test func matchesReferenceCases() {
        for caseAny in refArray("tokenize") {
            let c = caseAny as! [String: Any]
            let input = c["input"] as! String
            let expected = stringArray(c["tokens"])
            #expect(tokenize(input) == expected, "tokenize(\(input.prefix(40))…)")
        }
    }
}

private func loadCowork() throws -> [Conversation] {
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: Fixtures.coworkURL))
    return parseUniversal(json)
}

@Suite("TF-IDF linking")
struct LinkingTests {
    @Test func crossProviderSameTopicConversationsLink() {
        // two rust-borrow-checker chats from chatgpt and claude, one sourdough chat
        let convs = parseUniversal(Fixtures.json("fixture-cross.json"))
        #expect(convs.map(\.provider) == ["chatgpt", "claude", "gemini"])
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        let refEdges = (refDict("cross")["edges"] as! [[Any]])
        #expect(link.edges.count == refEdges.count)
        let edge = link.edges.first { ($0.a, $0.b) == (0, 1) }
        #expect(edge != nil, "same-topic conversations from different providers must connect")
        if let edge, let refEdge = refEdges.first(where: { intValue($0[0]) == 0 && intValue($0[1]) == 1 }) {
            #expect(abs(edge.w - doubleValue(refEdge[2])) < 1e-9)
        }
        // the sourdough conversation stays unlinked at this threshold
        #expect(!link.edges.contains { $0.a == 2 || $0.b == 2 })
    }

    @Test func coworkEdgesMatchWebReference() throws {
        let convs = try loadCowork()
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        let ref = refDict("coworkLink")
        let refEdges = (ref["edges"] as! [[Any]]).map { (intValue($0[0]), intValue($0[1]), doubleValue($0[2])) }
        #expect(link.edges.count == refEdges.count)
        for (edge, refEdge) in zip(link.edges, refEdges) {
            #expect(edge.a == refEdge.0)
            #expect(edge.b == refEdge.1)
            #expect(abs(edge.w - refEdge.2) < 1e-9)
        }
        #expect(link.cands.map(\.count) == (ref["candCounts"] as! [Any]).map(intValue))
    }

    @Test func clustersMatchWebReference() throws {
        let convs = try loadCowork()
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        let (clusters, byConv) = buildClusters(convCount: convs.count, edges: link.edges, vecs: link.vecs)
        let ref = refArray("coworkClusters").map { $0 as! [String: Any] }
        #expect(clusters.count == ref.count)
        for (c, r) in zip(clusters, ref) {
            #expect(c.label == r["label"] as? String)
            #expect(c.members == (r["members"] as! [Any]).map(intValue))
        }
        for (ci, c) in clusters.enumerated() {
            for m in c.members { #expect(byConv[m] == ci) }
        }
    }

    @Test func topTermsMatchWebReference() throws {
        let convs = try loadCowork()
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        #expect(topTermsGlobal(link.vecs, 14) == stringArray(Fixtures.reference["topTerms"]))
    }

    @Test func edgesFromRespectsThresholdAndK() {
        let cands: [[(j: Int, s: Double)]] = [
            [(1, 0.9), (2, 0.5), (3, 0.3)],
            [(0, 0.9)],
            [(0, 0.5)],
            [(0, 0.3)]
        ]
        // duplicate pairs count against k (reference increments `taken` either way),
        // so each node's single reciprocal candidate still lands: 3 edges at k=1
        #expect(edgesFrom(cands, k: 1, threshold: 0.18).count == 3)
        #expect(edgesFrom(cands, k: 4, threshold: 0.18).count == 3)
        #expect(edgesFrom(cands, k: 4, threshold: 0.6).count == 1)
    }
}

@Suite("PCA topic axes")
struct PCATests {
    @Test func coordsAndPolesMatchWebReference() throws {
        let convs = try loadCowork()
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        let pca = pcaProject(link.vecs)
        let ref = refDict("coworkPCA")
        let refCoords = (ref["coords"] as! [[Any]]).map { (doubleValue($0[0]), doubleValue($0[1])) }
        #expect(pca.coords.count == refCoords.count)
        for (c, r) in zip(pca.coords, refCoords) {
            #expect(abs(c.0 - r.0) < 1e-6)
            #expect(abs(c.1 - r.1) < 1e-6)
        }
        let refAx1 = ref["ax1"] as! [String: Any]
        let refAx2 = ref["ax2"] as! [String: Any]
        #expect(pca.ax1.pos == stringArray(refAx1["pos"]))
        #expect(pca.ax1.neg == stringArray(refAx1["neg"]))
        #expect(pca.ax2.pos == stringArray(refAx2["pos"]))
        #expect(pca.ax2.neg == stringArray(refAx2["neg"]))
    }

    @Test func coordinatesAreNondegenerateWithDistinctPoles() throws {
        let convs = try loadCowork()
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        let pca = pcaProject(link.vecs)
        // nondegenerate: both axes spread the corpus out
        let xs = pca.coords.map(\.0), ys = pca.coords.map(\.1)
        #expect((xs.max()! - xs.min()!) > 0.01, "PC1 must separate conversations")
        #expect((ys.max()! - ys.min()!) > 0.01, "PC2 must separate conversations")
        // pole terms exist and are distinct within and across poles
        for poles in [pca.ax1, pca.ax2] {
            #expect(poles.pos.count == 3)
            #expect(poles.neg.count == 3)
            #expect(Set(poles.pos).isDisjoint(with: Set(poles.neg)), "opposite poles must name different terms")
        }
    }
}

@Suite("Axes layout")
struct AxesLayoutTests {
    @Test func xIsTimeYZAreTopicAxes() throws {
        let convs = try loadCowork()
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        let pca = pcaProject(link.vecs)
        let layout = try #require(computeAxesLayout(convs: convs, pca: pca))
        #expect(layout.targets.count == convs.count)
        // X spans -720…720 and is monotone in created time
        let sortedByTime = (0..<convs.count).sorted { convs[$0].created < convs[$1].created }
        let xs = sortedByTime.map { layout.targets[$0].x }
        #expect(xs == xs.sorted())
        #expect(xs.first! >= -720.1 && xs.last! <= 720.1)
        // Y/Z clamp to ±420·1.15
        for t in layout.targets {
            #expect(abs(t.y) <= 420 * 1.15 + 0.001)
            #expect(abs(t.z) <= 420 * 1.15 + 0.001)
        }
        #expect(layout.ax1.pos == pca.ax1.pos)
    }
}

@Suite("Galaxy simulation")
struct GalaxySimulationTests {
    @Test func similarNodesEndUpCloserThanDissimilarOnes() {
        let convs = parseUniversal(Fixtures.json("fixture-cross.json"))
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        let radii = convs.map { nodeRadius(words: $0.words) }
        let sim = GalaxySimulation(count: convs.count, radii: radii, edges: link.edges, seededTargets: nil)
        sim.reheat(1)
        let visible = Array(repeating: true, count: convs.count)
        for _ in 0..<300 { sim.tick(visible: visible) }
        let p = sim.positions
        let linked = simd_distance(p[0], p[1])       // rust ↔ rust
        let unlinked = simd_distance(p[0], p[2])     // rust ↔ sourdough
        #expect(linked < unlinked, "spring edge must pull same-topic conversations together")
    }

    @Test func simulationCoolsDown() {
        let sim = GalaxySimulation(count: 10,
                                   radii: Array(repeating: Float(5), count: 10),
                                   edges: [], seededTargets: nil)
        sim.reheat(0.5)
        let visible = Array(repeating: true, count: 10)
        for _ in 0..<600 { sim.tick(visible: visible) }
        #expect(!sim.isRunning)
    }
}

@Suite("Demo universe")
struct DemoTests {
    @Test func matchesWebReferenceExactly() {
        let ref = refDict("demo")
        let demo = demoConvs(now: 1780000000000)
        #expect(demo.count == intValue(ref["count"]))
        let first = ref["first"] as! [String: Any]
        #expect(demo[0].id == first["id"] as? String)
        #expect(demo[0].provider == first["provider"] as? String)
        #expect(demo[0].model == first["model"] as? String)
        #expect(demo[0].title == first["title"] as? String)
        #expect(demo[0].created == doubleValue(first["created"]))
        #expect(demo[0].msgCount == intValue(first["msgCount"]))
        #expect(demo[0].words == intValue(first["words"]))
        let last = ref["last"] as! [String: Any]
        #expect(demo[149].id == last["id"] as? String)
        #expect(demo[149].model == last["model"] as? String)
        #expect(demo[149].created == doubleValue(last["created"]))
        #expect(demo.reduce(0) { $0 + $1.words } == intValue(ref["totalWords"]))
        #expect(demo.reduce(0) { $0 + $1.msgCount } == intValue(ref["totalMsgs"]))
    }
}
