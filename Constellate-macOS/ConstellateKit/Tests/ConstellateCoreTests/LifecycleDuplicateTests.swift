import Testing
import Foundation
@testable import ConstellateCore

// Kleinberg burst detection, semantic drift, duplicate grouping, and the
// hide/restore tombstones.
@Suite("Lifecycles + duplicates") struct LifecycleDuplicateTests {

    private let day = 86_400_000.0
    private let t0 = 1_700_000_000_000.0

    private func conv(_ id: String, created: Double, title: String = "",
                      text: String = "hello there", msgs: Int = 1) -> Conversation {
        let m = (0..<msgs).map { Message(role: $0 % 2 == 0 ? .user : .assistant, text: text, ts: created) }
        return finishConv(Conversation(id: id, provider: "test", title: title.isEmpty ? "conv \(id)" : title,
                                       model: "", created: created, updated: created, messages: m))
    }

    // MARK: burst detection

    @Test func plantedBurstIsFoundAtTheRightWindow() {
        // 20 events spread over 400 days, then 15 packed into 10 days
        var times: [Double] = (0..<20).map { t0 + Double($0) * 20 * day }
        let burstStart = t0 + 420 * day
        times += (0..<15).map { burstStart + Double($0) * (10.0 / 14.0) * day }
        let bursts = kleinbergBursts(times: times)
        #expect(!bursts.isEmpty)
        let b = bursts[0]
        #expect(b.intensity > 0)
        // the strongest burst covers the planted dense window
        #expect(abs(b.start - burstStart) < 30 * day)
        #expect(b.end >= burstStart + 8 * day)
    }

    @Test func uniformSeriesHasNoMeaningfulBurst() {
        let times = (0..<30).map { t0 + Double($0) * 12 * day }
        let bursts = kleinbergBursts(times: times)
        #expect(bursts.isEmpty || bursts[0].intensity < 1.0)
    }

    // MARK: lifecycle status + drift

    @Test func statusAndDriftFromSyntheticTopics() {
        // topic A: recent activity, vocabulary deliberately shifts
        // topic B: long dead, stable vocabulary
        let now = t0 + 1000 * day
        var convs: [Conversation] = []
        for i in 0..<6 {                                         // A: last event 10 days ago
            convs.append(conv("a\(i)", created: now - Double(60 - i * 10) * day))
        }
        for i in 0..<6 {                                         // B: ended 500 days ago
            convs.append(conv("b\(i)", created: now - Double(700 - i * 40) * day))
        }
        let clusters = [Cluster(label: "shifting", members: Array(0..<6)),
                        Cluster(label: "stable", members: Array(6..<12))]
        // vectors: A rotates from x to y over time; B stays on z
        let vectors: [[Float]?] = (0..<12).map { i in
            if i < 6 { return i < 3 ? [1, 0, 0] : [0, 1, 0] }
            return [0, 0, 1]
        }
        // term vectors: A's early docs say "sourdough", late say "admissions"
        let vecs: [TermVector] = (0..<12).map { i in
            var v = TermVector()
            if i < 3 { v.add("sourdough", 1); v.add("starter", 0.5) }
            else if i < 6 { v.add("admissions", 1); v.add("transfer", 0.5) }
            else { v.add("chemistry", 1) }
            return v
        }
        let cycles = topicLifecycles(clusters: clusters, convs: convs, vectors: vectors, vecs: vecs, now: now)
        #expect(cycles.count == 2)
        let a = cycles.first { $0.cluster == 0 }!
        let b = cycles.first { $0.cluster == 1 }!
        #expect(a.status == .alive)
        #expect(b.status == .dead)
        #expect(a.drift > 0.8)                                    // orthogonal centroids
        #expect(b.drift < 0.05)
        #expect(a.termsEntered.contains("admissions"))
        #expect(a.termsLeft.contains("sourdough"))
        #expect(a.sparkline.count == 24 && a.sparkline.max() == 1)
    }

    // MARK: duplicates

    @Test func exactAndNearDuplicatesGroupButRecurringQuestionsDoNot() {
        let convs = [
            conv("orig", created: t0, title: "Essay writing support", text: "identical content here", msgs: 4),
            conv("reimport", created: t0 + day, title: "Essay writing support", text: "identical content here", msgs: 4),
            conv("near", created: t0 + 2 * day, title: "Essay writing support", text: "identical content here!", msgs: 4),
            conv("ask1", created: t0 + 3 * day, title: "transcribe worksheet 1", text: "transcribe questions about rome", msgs: 2),
            conv("ask2", created: t0 + 4 * day, title: "transcribe worksheet 2", text: "transcribe questions about egypt", msgs: 2),
        ]
        let vectors: [[Float]?] = [
            [1, 0, 0], [1, 0, 0], [0.9999, 0.0141, 0],            // dupes: cos ≈ 1
            [0.6, 0.8, 0], [0.6, 0.78, 0.16],                     // recurring: cos ≈ 0.97 but titles differ
        ]
        let groups = findDuplicateGroups(convs: convs, vectors: vectors)
        #expect(groups.count == 1)
        #expect(Set(groups[0].members) == [0, 1, 2])
        #expect(groups[0].members[0] == 0)                        // earliest keeper (equal sizes)
        #expect(!groups[0].exact)                                 // one member differs
    }

    @Test func keeperPrefersTheFullestConversation() {
        let convs = [
            conv("short", created: t0, title: "same", text: "identical", msgs: 2),
            conv("full", created: t0 + day, title: "same", text: "identical", msgs: 8),
        ]
        let groups = findDuplicateGroups(convs: convs, vectors: [[1, 0], [1, 0]])
        #expect(groups.count == 1)
        #expect(groups[0].members[0] == 1)                        // more messages wins
    }

    // MARK: tombstones

    @Test func hideRemovesEverywhereAndRestoreBringsBack() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hide-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try ConversationStore(path: dir.appendingPathComponent("t.db").path)
        let a = conv("a", created: t0, title: "keep me", text: "searchable walrus")
        let b = conv("b", created: t0, title: "hide me", text: "searchable pelican")
        try store.upsert([a, b])

        try store.hide([b], reason: "duplicate", ts: t0)
        #expect(try store.loadAll().map(\.id) == ["a"])
        #expect(store.hiddenIds() == ["b"])
        #expect(store.hiddenCount() == 1)
        #expect(store.ftsSearch("pelican").isEmpty)               // search forgets it too

        let restored = try store.restoreAllHidden()
        #expect(restored.map(\.id) == ["b"])
        #expect(store.hiddenCount() == 0)
        try store.upsert(restored)
        #expect(try store.loadAll().count == 2)
        #expect(store.ftsSearch("pelican").map(\.convId) == ["b"])
    }
}

// Grounding context + citation parsing for the on-device assistant.
@Suite("Grounding") struct GroundingTests {

    @Test func contextNumbersRespectBudgetAndCitationsParse() {
        let t0 = 1_700_000_000_000.0
        let convs = (0..<10).map { i in
            finishConv(Conversation(id: "c\(i)", provider: "chatgpt", title: "Conversation number \(i)",
                                    model: "", created: t0, updated: t0, messages: [
                Message(role: .user, text: "I need help with topic \(i) in a fairly long question sentence.", ts: t0),
                Message(role: .assistant, text: "The resolution to topic \(i) was found and applied.", ts: t0),
            ]))
        }
        let (text, included) = groundingContext(convs: convs, indices: Array(0..<10), budget: 700)
        #expect(text.count <= 700)
        #expect(included.count < 10 && included.count >= 2)       // budget bit
        #expect(text.contains("[1] Conversation number 0"))
        #expect(text.contains("Asked:"))
        #expect(text.contains("Outcome:"))

        let cites = citationIndices(in: "See [2] and [1]; [2] repeats, [99] is bogus, [notnum] too.", count: included.count)
        #expect(cites == [2, 1])
    }
}
