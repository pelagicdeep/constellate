import Testing
import Foundation
@testable import ConstellateCore

// Profile extraction: conservative first-person facts, hard negatives,
// authorship scoring (pasted LLM prompts yield nothing), persona/proxy
// quarantine, corroboration-gated paste block, recency contradictions,
// and curation surviving regeneration.
@Suite("Profile") struct ProfileTests {

    private let day = 86_400_000.0
    private let t0 = 1_700_000_000_000.0

    private func conv(_ id: String, created: Double, user: [String],
                      assistant: [String] = []) -> Conversation {
        var msgs = user.map { Message(role: .user, text: $0, ts: created) }
        msgs += assistant.map { Message(role: .assistant, text: $0, ts: created) }
        return finishConv(Conversation(id: id, provider: "chatgpt", title: "t-\(id)", model: "",
                                       created: created, updated: created, messages: msgs))
    }

    private let fakeEmbed: (String) -> [Float]? = { text in
        if text.contains("gpa") { return [1, 0, 0] }
        if text.contains("obsidian") || text.contains("notes") { return [0, 1, 0] }
        if text.contains("major") { return [0, 0, 1] }
        return [0.577, 0.577, 0.577]
    }

    // MARK: extraction — positives and required negatives

    @Test func extractsClearFirstPersonAssertions() {
        var rejected: [String: Int] = [:]
        let c = conv("a", created: t0, user: [
            "I'm a geology major at a community college.",
            "I use Obsidian for all my class notes.",
            "I decided to drop the statistics minor.",
            "My GPA is 3.7 right now.",
            "I plan to transfer to Northvale University next fall.",
        ])
        let facts = extractFactCandidates(c, rejected: &rejected)
        #expect(facts.count == 5)
        #expect(facts.map(\.category) == [.identity, .tools, .decisions, .identity, .goals])
    }

    @Test func neverExtractsQuestionsHypotheticalsQuotesOrAssistantText() {
        var rejected: [String: Int] = [:]
        let c = conv("neg", created: t0,
            user: [
                "What should I write for my personal statement?",          // question
                "If I were a biology major, would that help my odds",      // hypothetical
                "> I am a doctor with 20 years of experience.",            // quoted line
                "\"I am the walrus,\" the song says.",                     // quoted passage
                "Write my resume in a professional tone for me.",           // request to the model
                "The text says I am responsible for the outcome.",         // quoted material
                "```\nI use unsafe pointers here\n```",                    // code fence
            ],
            assistant: [
                "I am a large language model and I use transformers.",     // assistant, never scanned
            ])
        let facts = extractFactCandidates(c, rejected: &rejected)
        #expect(facts.isEmpty)
        #expect(rejected["question"] ?? 0 >= 1)
        #expect(rejected["hypothetical"] ?? 0 >= 1)
        #expect(rejected["quoted line"] ?? 0 >= 1)
        #expect(rejected["request to the model"] ?? 0 >= 1)
        #expect(rejected["quoted material"] ?? 0 >= 1)
    }

    // MARK: durability — conversation-local noise is not a fact

    @Test func conversationLocalConstraintsAreRejected() {
        var rejected: [String: Int] = [:]
        let noise = conv("noise", created: t0, user: [
            "I don't have time to waste.",                                        // momentary state
            "I cannot recall them precisely.",                                    // deictic object
            "I can't tell if they're serious or joking but that worries me.",     // deictic object
            "I don't have the mental willpower to do 6 more paragraphs.",         // state of mind + local unit
        ])
        #expect(extractFactCandidates(noise, rejected: &rejected).isEmpty)
        #expect(rejected[conversationLocalReason] == 4)

        // genuine durable constraints keep their concrete subjects
        var r2: [String: Int] = [:]
        let real = conv("real", created: t0, user: [
            "I can't enroll in the advanced ceramics course without the prerequisite.",
            "I cannot afford the $2,400 annual gym membership.",
            "I can't keep living in a deficit and want to budget my expenses.",
        ])
        let kept = extractFactCandidates(real, rejected: &r2)
        #expect(kept.count == 3)
        #expect(r2[conversationLocalReason] == nil)
    }

    // MARK: authorship — pasted LLM prompts yield nothing

    @Test func pastedLLMPromptYieldsZeroFacts() {
        var rejected: [String: Int] = [:]
        // polished, structured, AI-directed — despite containing sentences
        // that match assertion patterns ("I want you to always…", "I need to
        // finish…"), the whole message is not his voice
        let pasted = """
        You are an expert academic assistant. Work autonomously and do not ask questions.

        - I want you to always cite sources in APA format.
        - I need to finish the literature review by Friday.
        - Verify with the rubric before submitting.

        Adhere to the constraints above at every step.
        """
        let c = conv("pasted", created: t0, user: [pasted])
        let facts = extractFactCandidates(c, rejected: &rejected)
        #expect(facts.isEmpty)
        #expect(rejected[notHisVoiceReason] == 1)

        // his genuinely long earnest message is NOT rejected for length:
        // informal voice (lowercase i, missing apostrophes) keeps it his
        let earnest = "so i went back through the whole assist page again and i cant figure out which of these classes actually articulate. i dont want to waste a semester. " +
            String(repeating: "i keep going back and forth on this and its stressing me out. ", count: 12)
        #expect(!messageLooksPasted(earnest, baseline: nil))
        #expect(messageLooksPasted(pasted, baseline: nil))
    }

    // MARK: persona / proxy quarantine

    @Test func personaCueQuarantinesTheWholeConversation() {
        let c = conv("sara", created: t0, user: [
            "Answer these questions as if I were Sara.",
            "I am a 19 year old nursing student.",
        ])
        var profile = buildProfile(convs: [c], previous: nil, embed: nil, now: t0)
        #expect(profile.facts.filter(\.isActive).isEmpty)          // zero active facts
        #expect(profile.facts.filter(\.inPasteBlock).isEmpty)
        let q = profile.facts.first { $0.text.contains("nursing") }
        #expect(q != nil && q!.isQuarantined)
        #expect(q!.quarantineReason?.contains("persona") == true)
        #expect(profile.quarantinedConvs["sara"] != nil)
        // the user can release it
        profileRelease(&profile, id: q!.id)
        #expect(profile.facts.first { $0.id == q!.id }!.isActive)
    }

    @Test func consensusConflictQuarantinesWholeConversation() {
        // five conversations corroborate 18/male; one asserts 20/female —
        // EVERY fact from that conversation is quarantined, not just the
        // contradicting one
        var convs = (0..<5).map { i in
            conv("me\(i)", created: t0 + Double(i) * day,
                 user: ["I am an 18 year old male student at community college."])
        }
        convs.append(conv("proxy", created: t0 + 10 * day, user: [
            "I am a 20 year old, 135 pounds, female.",
            "I use TurboTax every spring to file early.",
        ]))
        let profile = buildProfile(convs: convs, previous: nil, embed: nil, now: t0 + 11 * day)
        let consensus = profile.facts.first { $0.text.contains("18 year old male") }!
        #expect(consensus.sources.count == 5)
        #expect(consensus.inPasteBlock)
        let female = profile.facts.first { $0.text.contains("female") }!
        let turbotax = profile.facts.first { $0.text.contains("TurboTax") }!
        #expect(female.isQuarantined && turbotax.isQuarantined)
        #expect(female.quarantineReason?.contains("age 20") == true)
        #expect(profile.quarantinedConvs["proxy"] != nil)
    }

    // MARK: corroboration gates the paste block

    @Test func singleSourceFactRanksBelowCorroboratedAndAwaitsConfirmation() {
        var convs = (0..<5).map { i in
            conv("obs\(i)", created: t0 + Double(i) * day,
                 user: ["I use Obsidian for all my class notes."])
        }
        convs.append(conv("relay", created: t0 + 9 * day,
                          user: ["I use Relay for my business banking."]))
        var profile = buildProfile(convs: convs, previous: nil, embed: nil, now: t0 + 10 * day)
        let obsidian = profile.facts.first { $0.text.contains("Obsidian") }!
        let relay = profile.facts.first { $0.text.contains("Relay") }!
        #expect(obsidian.sources.count == 5 && relay.sources.count == 1)
        // corroborated ranks above single-source within the category
        let tools = profile.facts.filter { $0.category == .tools }
        #expect(tools.firstIndex { $0.id == obsidian.id }! < tools.firstIndex { $0.id == relay.id }!)
        // paste block: corroborated in, single-source out until confirmed
        #expect(obsidian.inPasteBlock)
        #expect(relay.needsReview && !relay.inPasteBlock)
        var md = profileMarkdown(profile, budget: 4000)
        #expect(md.contains("Obsidian") && !md.contains("Relay"))
        profileConfirm(&profile, id: relay.id)
        md = profileMarkdown(profile, budget: 4000)
        #expect(md.contains("Relay"))
    }

    // MARK: contradiction by recency

    @Test func newerNumberSupersedesOlderButStaysVisible() {
        let older = conv("old", created: t0, user: ["My GPA is 3.7 so far."])
        let newer = conv("new", created: t0 + 365 * day, user: ["My GPA is 3.9 after this semester."])
        var profile = buildProfile(convs: [older, newer], previous: nil, embed: fakeEmbed, now: t0 + 400 * day)
        let old = profile.facts.first { $0.text.contains("3.7") }!
        let new = profile.facts.first { $0.text.contains("3.9") }!
        #expect(old.supersededBy == new.id)
        #expect(new.supersededBy == nil)
        // both single-source: the current one still needs confirmation
        profileConfirm(&profile, id: new.id)
        let md = profileMarkdown(profile, budget: 4000)
        #expect(md.contains("3.9") && !md.contains("3.7"))
    }

    @Test func pinnedFactBeatsRecency() {
        let older = conv("old", created: t0, user: ["My GPA is 3.7 so far."])
        let newer = conv("new", created: t0 + 365 * day, user: ["My GPA is 3.9 after this semester."])
        var profile = buildProfile(convs: [older, newer], previous: nil, embed: fakeEmbed, now: t0 + 400 * day)
        let old = profile.facts.first { $0.text.contains("3.7") }!
        profileTogglePin(&profile, id: old.id)
        let new = profile.facts.first { $0.text.contains("3.9") }!
        #expect(profile.facts.first { $0.id == old.id }!.supersededBy == nil)
        #expect(new.supersededBy == old.id)
        #expect(profileMarkdown(profile, budget: 4000).contains("3.7"))
    }

    // MARK: curation survives regeneration and new imports

    @Test func editsDeletionsAndPinsSurviveRegeneration() {
        let base = [conv("a", created: t0, user: ["I'm a geology major at a community college.",
                                                  "I use Obsidian for all my class notes."])]
        var profile = buildProfile(convs: base, previous: nil, embed: fakeEmbed, now: t0)
        let major = profile.facts.first { $0.text.contains("geology") }!
        let obsidian = profile.facts.first { $0.text.contains("Obsidian") }!
        profileApplyEdit(&profile, id: major.id, text: "I'm a geology major (transferring).")
        profileDelete(&profile, id: obsidian.id)

        let more = base + [conv("b", created: t0 + 10 * day,
                                user: ["I'm a geology major at a community college.",
                                       "I use Obsidian for all my class notes."])]
        let regenerated = buildProfile(convs: more, previous: profile, embed: fakeEmbed, now: t0 + 11 * day)
        let major2 = regenerated.facts.first { $0.id == major.id }!
        #expect(major2.displayText == "I'm a geology major (transferring).")   // edit kept
        #expect(regenerated.facts.first { $0.id == obsidian.id }!.deleted)        // stays deleted
        let md = profileMarkdown(regenerated, budget: 4000)
        #expect(md.contains("(transferring)"))
        #expect(!md.contains("Obsidian"))
    }

    // MARK: "Not me" exclusion

    @Test func notMeExclusionSurvivesFullRegeneration() {
        let a = conv("mine", created: t0, user: ["I use Obsidian for all my class notes."])
        var b = conv("notme", created: t0 + day, user: ["I use QuickBooks for her small business accounts."])
        var profile = buildProfile(convs: [a, b], previous: nil, embed: nil, now: t0 + 2 * day)
        #expect(profile.facts.contains { $0.text.contains("QuickBooks") })

        profileExcludeConversation(&profile, convId: "notme")
        #expect(!profile.facts.contains { $0.text.contains("QuickBooks") })

        // regeneration — even with the conversation CHANGED (new hash, would
        // normally rescan) — never resurrects anything from it
        b.messages.append(Message(role: .user, text: "I use QuickBooks and Xero for her accounts.", ts: t0 + 3 * day))
        b = finishConv(b)
        let regenerated = buildProfile(convs: [a, b], previous: profile, embed: nil, now: t0 + 4 * day)
        #expect(!regenerated.facts.contains { $0.text.contains("QuickBooks") })
        #expect(regenerated.excludedConvs.contains("notme"))
        #expect(regenerated.facts.contains { $0.text.contains("Obsidian") })
    }

    // MARK: monotone age — DOB intervals, not raw values

    private let mar15_2026 = 1_773_532_800_000.0
    private let mar20_2026 = 1_773_964_800_000.0
    private let jul10_2026 = 1_783_641_600_000.0
    private let jul12_2026 = 1_783_814_400_000.0
    private let aug1_2026 = 1_785_542_400_000.0
    private let feb10_2026 = 1_770_681_600_000.0
    private let may5_2007 = 1_178_323_200_000.0

    @Test func agingIsNotAContradiction() {
        // 18 in March 2026 (corroborated) and 19 in July 2026 coexist:
        // consistent birth-date windows, nothing quarantined
        let convs = [
            conv("m1", created: mar15_2026, user: ["I am an 18 year old college student here."]),
            conv("m2", created: mar20_2026, user: ["I am an 18 year old college student here."]),
            conv("j1", created: jul10_2026, user: ["I am a 19 year old college student here."]),
        ]
        let profile = buildProfile(convs: convs, previous: nil, embed: nil, now: aug1_2026)
        #expect(profile.facts.allSatisfy { !$0.isQuarantined })
        #expect(profile.quarantinedConvs.isEmpty)
        // the DOB interval narrowed and contains May 5, 2007
        let lo = profile.dobLowerMs!, hi = profile.dobUpperMs!
        #expect(lo < may5_2007 && may5_2007 <= hi)
        #expect(hi - lo < 0.45 * yearMs)                       // ~Mar–Jul window
    }

    @Test func disjointAgeClaimStillQuarantinesWhole() {
        // 20 in February 2026 against a corroborated 18 in March 2026 is a
        // REAL contradiction (disjoint DOB windows) — the whole conversation
        // is quarantined, including its unrelated fact
        let convs = [
            conv("m1", created: mar15_2026, user: ["I am an 18 year old college student here."]),
            conv("m2", created: mar20_2026, user: ["I am an 18 year old college student here."]),
            conv("px", created: feb10_2026, user: ["I am a 20 year old student, honestly.",
                                                   "I use Notion for planning everything."]),
        ]
        let profile = buildProfile(convs: convs, previous: nil, embed: nil, now: aug1_2026)
        let twenty = profile.facts.first { $0.text.contains("20 year old") }!
        let notion = profile.facts.first { $0.text.contains("Notion") }!
        #expect(twenty.isQuarantined && notion.isQuarantined)
        #expect(twenty.quarantineReason?.contains("age 20") == true)
        #expect(profile.quarantinedConvs["px"] != nil)
        #expect(profile.facts.first { $0.text.contains("18 year old") }!.inPasteBlock)
    }

    @Test func weightIsVolatileSupersedesAndNeverQuarantines() {
        let embed: (String) -> [Float]? = { $0.contains("powerlifter") ? [1, 0, 0] : [0, 1, 0] }
        let convs = [
            conv("w1", created: t0, user: ["I am a 250 lbs powerlifter working on strength."]),
            conv("w2", created: t0 + 100 * day, user: ["I am a 210 lbs powerlifter working on strength."]),
        ]
        let profile = buildProfile(convs: convs, previous: nil, embed: embed, now: t0 + 101 * day)
        let old = profile.facts.first { $0.text.contains("250") }!
        let new = profile.facts.first { $0.text.contains("210") }!
        #expect(old.supersededBy == new.id)                    // recency resolves it
        #expect(profile.facts.allSatisfy { $0.quarantineReason == nil })
        #expect(profile.quarantinedConvs.isEmpty)
    }

    @Test func pasteBlockReportsCurrentAgeFromDOBNotLastTypedNumber() {
        let convs = [
            conv("m1", created: mar15_2026, user: ["I am an 18 year old student at my community college."]),
            conv("m2", created: mar20_2026, user: ["I am an 18 year old student at my community college."]),
            conv("j1", created: jul10_2026, user: ["I am a 19 year old student now, still studying."]),
            conv("j2", created: jul12_2026, user: ["I am a 19 year old student now, still studying."]),
        ]
        let profile = buildProfile(convs: convs, previous: nil, embed: nil, now: aug1_2026)
        let md = profileMarkdown(profile, budget: 4000, now: aug1_2026)
        #expect(md.contains("- I am 19 years old."))           // computed from the DOB
        // the stale-18 fact shows BOTH values, never a silent rewrite
        #expect(md.contains("18 year old student"))
        #expect(md.contains("(stated when I was 18; I'm 19 now)"))
        let stale = profile.facts.first { $0.text.contains("18 year old") }!
        #expect(staleMonotoneNote(stale, profile: profile, now: aug1_2026)?.contains("19") == true)
    }

    // MARK: user-authored facts

    @Test func authoredFactSurvivesRegenerationAndSettlesAge() {
        let base = [conv("a", created: mar15_2026, user: ["I use Obsidian for all my class notes."])]
        var profile = buildProfile(convs: base, previous: nil, embed: nil, now: mar20_2026)
        profileAddAuthoredFact(&profile, text: "I was born on May 5, 2007.",
                               category: .identity, now: mar20_2026)
        let authored = profile.facts.first { $0.authored }!
        #expect(authored.inPasteBlock)

        // full regeneration with a new import — including a conversation
        // whose stated age is impossible given the authored birth date
        let more = base + [conv("b", created: jul10_2026,
                                user: ["I am a 25 year old man with a full-time job."])]
        let regen = buildProfile(convs: more, previous: profile, embed: nil, now: jul12_2026)
        let kept = regen.facts.first { $0.authored }!
        #expect(kept.inPasteBlock && !kept.isQuarantined)
        #expect(kept.displayText == "I was born on May 5, 2007.")
        // the authored DOB pinned the consensus exactly…
        #expect(abs(regen.dobUpperMs! - may5_2007) < 86_400_000)
        // …and the impossible-age conversation was caught by it
        #expect(regen.facts.first { $0.text.contains("25 year old") }!.isQuarantined)
        // rendered age comes from the pinned DOB (19 as of July 2026)
        let md = profileMarkdown(regen, budget: 4000, now: jul12_2026)
        #expect(md.contains("- I am 19 years old."))
    }

    // MARK: dedup + incremental scan

    @Test func restatementsCollapseAndUnchangedConvsAreSkipped() {
        let convs = [
            conv("a", created: t0, user: ["I use Obsidian for all my class notes."]),
            conv("b", created: t0 + day, user: ["I use Obsidian for all my class notes."]),
            conv("c", created: t0 + 2 * day, user: ["I use obsidian for my notes and journaling."]),  // paraphrase
        ]
        let p1 = buildProfile(convs: convs, previous: nil, embed: fakeEmbed, now: t0 + 3 * day)
        let toolFacts = p1.facts.filter { $0.category == .tools && !$0.deleted }
        #expect(toolFacts.count == 1)
        #expect(toolFacts[0].occurrences == 3)
        #expect(toolFacts[0].sources.count == 3)             // three distinct conversations
        #expect(toolFacts[0].sourceConvId == "c")            // most recent restatement cited

        let before = p1.candidateCount
        let p2 = buildProfile(convs: convs, previous: p1, embed: fakeEmbed, now: t0 + 4 * day)
        #expect(p2.candidateCount == before)
        #expect(p2.facts.map(\.id) == p1.facts.map(\.id))
    }

    @Test func markdownRespectsBudgetAndCategoryOrder() {
        // every fact corroborated in two conversations so it's paste-eligible
        var convs: [Conversation] = []
        for i in 0..<30 {
            for rep in 0..<2 {
                convs.append(conv("c\(i)-\(rep)", created: t0 + Double(i * 2 + rep) * day,
                                  user: ["I'm working on project number \(i) which involves several moving pieces."]))
            }
        }
        let profile = buildProfile(convs: convs, previous: nil, embed: { _ in nil }, now: t0 + 90 * day)
        let md = profileMarkdown(profile, budget: 800)
        #expect(md.count <= 800)
        #expect(md.hasPrefix("# About me"))
        #expect(md.contains("## Active projects"))
    }
}
