import Testing
import Foundation
@testable import ConstellateCore

// Context packs: dedup, budget enforcement, chronology, boilerplate filters.
@Suite("Context packs") struct ContextPackTests {

    private func conv(_ id: String, _ title: String, created: Double,
                      provider: String = "chatgpt",
                      user: [String], assistant: String? = nil) -> Conversation {
        var msgs: [Message] = []
        for (i, u) in user.enumerated() {
            msgs.append(Message(role: .user, text: u, ts: created + Double(i)))
            if i < user.count - 1 { msgs.append(Message(role: .assistant, text: "intermediate reply \(i)", ts: created + Double(i))) }
        }
        if let assistant { msgs.append(Message(role: .assistant, text: assistant, ts: created + 99)) }
        return finishConv(Conversation(id: id, provider: provider, title: title, model: "",
                                       created: created, updated: created, messages: msgs))
    }

    private let day = 86_400_000.0
    private let t0 = 1_700_000_000_000.0

    // MARK: dedup

    @Test func exactRepeatsAcrossConversationsAppearOnce() {
        let convs = [
            conv("a", "first ask", created: t0,
                 user: ["Transcribe the exact questions from this worksheet into a document."]),
            conv("b", "second ask", created: t0 + day,
                 user: ["Transcribe the exact questions from this worksheet into a document!"]),
            conv("c", "third ask", created: t0 + 2 * day,
                 user: ["transcribe the exact questions   from this worksheet into a document"]),
        ]
        let pack = buildContextPack(convs: convs, budget: 16_000)
        let occurrences = pack.markdown.components(separatedBy: "Transcribe the exact questions").count - 1
            + pack.markdown.components(separatedBy: "transcribe the exact questions").count - 1
        #expect(occurrences == 1)
        #expect(pack.droppedDuplicates == 2)
        #expect(pack.conversationCount == 3)
    }

    @Test func nearDuplicatesCollapseViaEmbeddings() {
        // fake embedder: bread-themed units share a vector, the tax unit is
        // orthogonal — paraphrases collapse, distinct content survives
        let embed: (String) -> [Float]? = { text in
            text.contains("bread") || text.contains("loaf") ? [0.99, 0.14, 0] : [0, 0, 1]
        }
        let convs = [
            conv("a", "bread 1", created: t0, user: ["Why is my bread coming out dense?"]),
            conv("b", "bread 2", created: t0 + day, user: ["Why does my loaf of bread come out so dense?"]),
            conv("c", "tax", created: t0 + 2 * day, user: ["When are quarterly tax payments due?"]),
        ]
        let with = buildContextPack(convs: convs, budget: 16_000, embed: embed)
        #expect(with.droppedDuplicates == 1)
        #expect(with.markdown.contains("quarterly tax payments"))
        // without the embedder, both bread paraphrases stay (not exact dupes)
        let without = buildContextPack(convs: convs, budget: 16_000)
        #expect(without.droppedDuplicates == 0)
    }

    // MARK: budget

    @Test func budgetIsAHardCapAtEverySize() {
        // 60 long-winded conversations — far more than any budget can hold
        let filler = (0..<40).map { "sentence \($0) about a distinct topic with plenty of extra words to fill space" }
            .joined(separator: ". ")
        let convs = (0..<60).map { i in
            conv("c\(i)", "conversation \(i)", created: t0 + Double(i) * day,
                 user: ["Question \(i): \(filler)", "Follow-up \(i) with more detail: \(filler)"],
                 assistant: "Answer \(i): \(filler)")
        }
        for budget in contextPackBudgets {
            let pack = buildContextPack(convs: convs, budget: budget)
            #expect(pack.chars <= budget, "budget \(budget) → \(pack.chars)")
            #expect(pack.chars == pack.markdown.count)
            #expect(pack.approxTokens == pack.chars / 4)
            // the pack actually uses the room it is given
            #expect(pack.chars > budget / 3, "budget \(budget) underfilled: \(pack.chars)")
        }
    }

    @Test func smallSelectionFitsWithoutTruncation() {
        let convs = [conv("a", "quick", created: t0, user: ["How do I bake sourdough?"],
                          assistant: "Use a starter and bake at high heat.")]
        let pack = buildContextPack(convs: convs, budget: 4_000)
        #expect(!pack.markdown.contains("[truncated"))
        #expect(pack.markdown.contains("How do I bake sourdough?"))
        #expect(pack.markdown.contains("Outcome: Use a starter"))
    }

    // MARK: structure

    @Test func chronologicalOrderAndHeader() {
        let convs = [
            conv("late", "The Later Chat", created: t0 + 30 * day, provider: "claude",
                 user: ["Second thing I asked about."]),
            conv("early", "The Earlier Chat", created: t0, provider: "gemini",
                 user: ["First thing I asked about."]),
        ]
        let pack = buildContextPack(convs: convs, label: "my test topic", budget: 16_000)
        #expect(pack.markdown.hasPrefix("# Context pack: my test topic"))
        #expect(pack.markdown.contains("2 conversations · gemini, claude"))
        let early = pack.markdown.range(of: "The Earlier Chat")!.lowerBound
        let late = pack.markdown.range(of: "The Later Chat")!.lowerBound
        #expect(early < late)
        #expect(pack.providers == ["gemini", "claude"])   // order of first appearance
        #expect(pack.firstTs == t0 && pack.lastTs == t0 + 30 * day)
    }

    // MARK: filters

    @Test func pleasantriesAndAttachmentMarkersAreDropped() {
        let convs = [conv("a", "mixed", created: t0,
                          user: ["thanks!", "[attachment]", "ok", "use python 3.12 only", "Hey"])]
        let pack = buildContextPack(convs: convs, budget: 16_000)
        #expect(pack.markdown.contains("use python 3.12 only"))
        #expect(!pack.markdown.contains("thanks"))
        #expect(!pack.markdown.contains("[attachment]"))
        #expect(!pack.markdown.contains("- ok"))
        #expect(!pack.markdown.contains("Hey"))
    }

    @Test func assistantBoilerplateIsStripped() {
        let convs = [conv("a", "plan", created: t0,
                          user: ["Draft the migration plan."],
                          assistant: "Sure! The migration happens in three phases starting with the database. Let me know if you need anything else!")]
        let pack = buildContextPack(convs: convs, budget: 16_000)
        #expect(pack.markdown.contains("Outcome: The migration happens in three phases"))
        #expect(!pack.markdown.contains("Sure!"))
        #expect(!pack.markdown.contains("Let me know"))
    }

    @Test func outcomeThatIsAllBoilerplateVanishes() {
        #expect(cleanOutcome("Hope this helps! Let me know if you need anything else.") == nil)
        #expect(cleanOutcome("Sure!") == nil)
        #expect(cleanUserUnit("  thanks!! ") == nil)
        #expect(cleanUserUnit("[attachment]") == nil)
        #expect(cleanUserUnit("Use tabs, not spaces.") != nil)
    }
}
