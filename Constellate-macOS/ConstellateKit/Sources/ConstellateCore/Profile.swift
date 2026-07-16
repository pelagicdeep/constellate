import Foundation

// The persistent profile: durable first-person facts the user has stated
// about themselves across their whole archive, distilled into a paste-ready
// "About me" block so no fresh chat starts from zero.
//
// Extraction is conservative and STATISTICAL-FIRST: a whitelist of
// first-person assertion patterns over USER messages only, with hard
// rejections for questions, hypotheticals, imperatives, quoted/pasted
// material and code. The user role is additionally authorship-scored
// (Authorship.swift): pasted LLM-authored prompts produce no facts, and
// conversations with persona/proxy cues — or identity assertions that
// contradict the corpus consensus — are quarantined whole.
//
// CORROBORATION is the primary confidence signal: a fact enters the
// paste-ready block only when stated in ≥ 2 distinct conversations, or when
// the user explicitly trusts it (confirm / pin / edit). Single-source facts
// wait in "Needs review". A wrong fact pasted into every future chat is far
// worse than a missing one, and every rejection is counted by reason so
// precision can be reported honestly.

public enum ProfileCategory: String, CaseIterable, Codable, Sendable {
    case identity, goals, constraints, preferences, projects, tools, decisions

    public var label: String {
        switch self {
        case .identity: return "Identity & background"
        case .goals: return "Goals & plans"
        case .constraints: return "Constraints & limits"
        case .preferences: return "Preferences & style"
        case .projects: return "Active projects"
        case .tools: return "Tools & setup"
        case .decisions: return "Decisions & ruled out"
        }
    }
}

public struct FactSource: Codable, Sendable, Equatable {
    public var convId: String
    public var ts: Double
    public init(convId: String, ts: Double) {
        self.convId = convId
        self.ts = ts
    }
}

func monthKey(_ ms: Double) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let c = cal.dateComponents([.year, .month], from: Date(timeIntervalSince1970: ms / 1000))
    return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
}

public struct ProfileFact: Codable, Identifiable, Sendable {
    /// hashId of the normalized statement — stable across regenerations,
    /// which is what lets curation survive rebuilds.
    public var id: String
    public var text: String
    public var category: ProfileCategory
    /// Canonical accepting pattern — also the subject key for contradictions.
    public var pattern: String
    /// Distinct conversations that stated this fact, chronological. The
    /// count IS the confidence: corroboration across conversations (and
    /// months) is the strongest evidence a fact is really about the user.
    public var sources: [FactSource]
    /// Total restatements (including within one conversation).
    public var occurrences: Int
    /// A newer statement about the same subject replaced this one — kept
    /// visible and marked, never silently overwritten.
    public var supersededBy: String?
    // curation — persists across regenerations by fact id
    public var pinned: Bool = false
    public var editedText: String? = nil
    public var deleted: Bool = false
    /// User confirmed a single-source fact into the paste block.
    public var confirmed: Bool = false
    /// Authorship analysis flagged this fact (persona/proxy cue or identity
    /// consensus conflict). `released` = the user overrode the flag.
    public var quarantineReason: String? = nil
    public var released: Bool = false
    /// Written by the user in the curation UI: unconditionally in the paste
    /// block, exempt from quarantine and supersession, survives everything.
    public var authored: Bool = false

    public var displayText: String { editedText ?? text }
    public var sourceConvId: String { sources.last?.convId ?? "" }
    public var sourceTs: Double { sources.last?.ts ?? 0 }
    public var firstTs: Double { sources.first?.ts ?? 0 }
    public var monthCount: Int { Set(sources.map { monthKey($0.ts) }).count }
    public var isQuarantined: Bool { quarantineReason != nil && !released }
    /// Visible and current: not deleted, superseded, or quarantined.
    public var isActive: Bool { !deleted && supersededBy == nil && !isQuarantined }
    /// Belongs in the paste-ready block: corroborated, or user-trusted.
    public var inPasteBlock: Bool {
        isActive && (authored || sources.count >= 2 || confirmed || pinned || editedText != nil)
    }
    /// Active but awaiting confirmation (single source, untouched by user).
    public var needsReview: Bool { isActive && !inPasteBlock }

    enum CodingKeys: String, CodingKey {
        case id, text, category, pattern, sources, occurrences, supersededBy
        case pinned, editedText, deleted, confirmed, quarantineReason, released
        case authored
    }
    /// schema-1 profiles stored a single source conversation.
    private enum LegacyKeys: String, CodingKey {
        case sourceConvId, sourceTs
    }

    public init(id: String, text: String, category: ProfileCategory, pattern: String,
                sources: [FactSource], occurrences: Int, supersededBy: String? = nil) {
        self.id = id
        self.text = text
        self.category = category
        self.pattern = pattern
        self.sources = sources
        self.occurrences = occurrences
        self.supersededBy = supersededBy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        category = try c.decode(ProfileCategory.self, forKey: .category)
        pattern = try c.decode(String.self, forKey: .pattern)
        if let s = try c.decodeIfPresent([FactSource].self, forKey: .sources) {
            sources = s
        } else {
            // schema 1: single source conversation
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            let convId = try legacy.decodeIfPresent(String.self, forKey: .sourceConvId) ?? ""
            let ts = try legacy.decodeIfPresent(Double.self, forKey: .sourceTs) ?? 0
            sources = convId.isEmpty ? [] : [FactSource(convId: convId, ts: ts)]
        }
        occurrences = try c.decodeIfPresent(Int.self, forKey: .occurrences) ?? sources.count
        supersededBy = try c.decodeIfPresent(String.self, forKey: .supersededBy)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        editedText = try c.decodeIfPresent(String.self, forKey: .editedText)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        confirmed = try c.decodeIfPresent(Bool.self, forKey: .confirmed) ?? false
        quarantineReason = try c.decodeIfPresent(String.self, forKey: .quarantineReason)
        released = try c.decodeIfPresent(Bool.self, forKey: .released) ?? false
        authored = try c.decodeIfPresent(Bool.self, forKey: .authored) ?? false
    }
}

public struct Profile: Codable, Sendable {
    public var facts: [ProfileFact] = []
    public var builtAt: Double = 0
    /// conv id → content hash at last scan (incremental regeneration).
    public var scanned: [String: String] = [:]
    public var candidateCount = 0
    public var rejected: [String: Int] = [:]
    /// "Not me": conversations permanently excluded from extraction.
    public var excludedConvs: Set<String> = []
    /// Conversations quarantined whole (id → reason).
    public var quarantinedConvs: [String: String] = [:]
    /// Consensus birth-date interval (ms, exclusive-lower/inclusive-upper)
    /// from intersecting every corroborated age statement — or pinned exactly
    /// by a user-authored "born …" fact. Monotone facts render from this.
    public var dobLowerMs: Double? = nil
    public var dobUpperMs: Double? = nil
    public var schemaVersion = 2
    public init() {}

    enum CodingKeys: String, CodingKey {
        case facts, builtAt, scanned, candidateCount, rejected
        case excludedConvs, quarantinedConvs, schemaVersion
        case dobLowerMs, dobUpperMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        facts = try c.decodeIfPresent([ProfileFact].self, forKey: .facts) ?? []
        builtAt = try c.decodeIfPresent(Double.self, forKey: .builtAt) ?? 0
        scanned = try c.decodeIfPresent([String: String].self, forKey: .scanned) ?? [:]
        candidateCount = try c.decodeIfPresent(Int.self, forKey: .candidateCount) ?? 0
        rejected = try c.decodeIfPresent([String: Int].self, forKey: .rejected) ?? [:]
        excludedConvs = try c.decodeIfPresent(Set<String>.self, forKey: .excludedConvs) ?? []
        quarantinedConvs = try c.decodeIfPresent([String: String].self, forKey: .quarantinedConvs) ?? [:]
        dobLowerMs = try c.decodeIfPresent(Double.self, forKey: .dobLowerMs)
        dobUpperMs = try c.decodeIfPresent(Double.self, forKey: .dobUpperMs)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
    }
}

// MARK: - sentence-level extraction

private let interrogativeStarts = ["what", "how", "why", "can", "could", "should", "would",
                                   "is ", "are ", "do ", "does", "did ", "who", "when",
                                   "where", "which", "will ", "am i"]
private let hypotheticalMarkers = ["if i ", "if i'", "suppose", "imagine", "hypothetically",
                                   "let's say", "lets say", "what if", "pretend", "roleplay",
                                   "act as", "would i "]
private let imperativeStarts = ["write", "make", "give", "create", "generate", "transcribe",
                                "explain", "summarize", "summarise", "help", "translate",
                                "fix", "draft", "convert", "list", "show", "tell", "answer",
                                "rewrite", "please", "analyze", "analyse", "check", "review",
                                "describe", "solve", "calculate", "compare", "find", "look"]
private let quotedMaterialMarkers = ["the text says", "according to", "the article",
                                     "the question asks", "the passage", "the author",
                                     "wrote:", "said:", "the prompt says"]
/// First-person drafting ("in this video I'm going to…") is the user writing
/// AS someone, not ABOUT themselves.
private let draftingMarkers = ["in this video", "in this essay", "in this paper",
                               "in this post", "in this letter", "in this speech",
                               "in this episode", "dear ", "sincerely", "to whom it may"]

/// Ordered whitelist: (pattern prefix, category). First match wins; a
/// sentence matching nothing is rejected — precision over recall.
let profilePatterns: [(pattern: String, category: ProfileCategory)] = [
    // identity & background
    ("my name is", .identity), ("i am a ", .identity), ("i am an ", .identity),
    ("i'm a ", .identity), ("i'm an ", .identity), ("i work as", .identity),
    ("i work at", .identity), ("i study", .identity), ("i'm studying", .identity),
    ("i am studying", .identity), ("i attend", .identity), ("i live in", .identity),
    ("i'm from", .identity), ("i am from", .identity), ("my major is", .identity),
    ("my gpa is", .identity), ("my degree", .identity), ("i graduated", .identity),
    ("i'm majoring", .identity), ("i am majoring", .identity), ("my background is", .identity),
    // goals & plans — deliberately narrow: "i want to"/"i'm trying to" are
    // dominated by conversation-local task intents on the real corpus
    ("my goal is", .goals), ("i plan to", .goals), ("i'm planning", .goals),
    ("i am planning", .goals), ("i hope to", .goals),
    ("i'm applying", .goals), ("i am applying", .goals), ("i intend to", .goals),
    ("my target", .goals), ("i'm transferring", .goals), ("i am transferring", .goals),
    ("i'm aiming", .goals), ("my long-term", .goals), ("my dream is", .goals),
    // constraints & limits
    ("i can't", .constraints), ("i cannot", .constraints), ("i don't have", .constraints),
    ("i only have", .constraints), ("my budget", .constraints), ("my deadline", .constraints),
    ("i'm limited", .constraints), ("i must ", .constraints), ("i have to ", .constraints),
    ("i need to finish", .constraints), ("i need to submit", .constraints),
    ("i have until", .constraints), ("i struggle with", .constraints),
    // preferences & style ("i like" is mostly local and stays out)
    ("i prefer", .preferences), ("i don't like", .preferences),
    ("i hate ", .preferences), ("i always ", .preferences), ("i never ", .preferences),
    ("i'd rather", .preferences), ("my writing style", .preferences),
    ("i want you to always", .preferences), ("i want answers", .preferences),
    ("i enjoy", .preferences),
    // active projects
    ("i'm working on", .projects), ("i am working on", .projects),
    ("i'm building", .projects), ("i am building", .projects),
    ("my project", .projects), ("i'm developing", .projects),
    ("i'm writing a", .projects), ("i am writing a", .projects),
    ("i'm making", .projects),
    // tools & setup
    ("i use ", .tools), ("i'm using", .tools), ("i am using", .tools),
    ("i run ", .tools), ("i'm on macos", .tools), ("i'm on a mac", .tools),
    ("my mac", .tools), ("my laptop", .tools), ("my phone", .tools),
    ("my setup", .tools), ("my stack", .tools), ("my editor", .tools),
    // decisions & ruled out
    ("i decided", .decisions), ("i've decided", .decisions), ("i have decided", .decisions),
    ("i chose", .decisions), ("i've chosen", .decisions), ("i ruled out", .decisions),
    ("i'm not going to", .decisions), ("i am not going to", .decisions),
    ("i already tried", .decisions), ("i've already tried", .decisions),
    ("i gave up on", .decisions), ("i switched to", .decisions),
    ("i went with", .decisions), ("i settled on", .decisions),
]

public struct FactCandidate {
    public let text: String
    public let category: ProfileCategory
    public let pattern: String
}

/// Subject key for contradiction detection: "i'm a"/"i am an"/"i am a" are
/// the same subject shape.
func canonicalPattern(_ p: String) -> String {
    var c = p.replacingOccurrences(of: "i'm", with: "i am")
        .replacingOccurrences(of: "i've", with: "i have")
    if c.hasPrefix("i am an") { c = c.replacingOccurrences(of: "i am an", with: "i am a") }
    return jsTrim(c)
}

/// The rejection reason for authorship-filtered messages — surfaced in the
/// honest precision report.
public let notHisVoiceReason = "not his voice — pasted/AI-authored"

/// Extract conservative first-person facts from ONE conversation's USER
/// messages. Messages that fail authorship scoring against the user's own
/// voice baseline are skipped whole.
public func extractFactCandidates(_ conv: Conversation,
                                  baseline: VoiceBaseline? = nil,
                                  rejected: inout [String: Int]) -> [FactCandidate] {
    var out: [FactCandidate] = []
    func reject(_ reason: String) { rejected[reason, default: 0] += 1 }

    for m in conv.messages where m.role == .user {
        if messageLooksPasted(m.text, baseline: baseline) {
            reject(notHisVoiceReason)
            continue
        }
        // strip fenced code and quoted lines: pasted material is never a self-fact
        var prose: [String] = []
        var inFence = false
        for line in m.text.components(separatedBy: "\n") {
            if line.hasPrefix("```") { inFence.toggle(); continue }
            if inFence { continue }
            if line.hasPrefix(">") { reject("quoted line"); continue }
            prose.append(line)
        }
        for raw in sentencesOf(prose.joined(separator: "\n")) {
            let sentence = jsTrim(raw)
            guard sentence.count >= 12 else { continue }        // fragments aren't facts
            guard sentence.count <= 240 else { reject("too long — likely pasted"); continue }
            var lower = sentence.lowercased()
            for filler in ["so ", "also ", "and ", "but ", "btw ", "fyi ", "ok ", "okay ", "well "] {
                if lower.hasPrefix(filler) { lower = String(lower.dropFirst(filler.count)) }
            }
            if sentence.hasSuffix("?") || interrogativeStarts.contains(where: { lower.hasPrefix($0) }) {
                reject("question"); continue
            }
            if hypotheticalMarkers.contains(where: { lower.contains($0) }) {
                reject("hypothetical"); continue
            }
            if imperativeStarts.contains(where: { lower.hasPrefix($0 + " ") || lower.hasPrefix($0 + ",") }) {
                reject("request to the model"); continue
            }
            if quotedMaterialMarkers.contains(where: { lower.contains($0) }) {
                reject("quoted material"); continue
            }
            if lower.contains("\"") || lower.contains("“") || lower.contains("”") {
                reject("quoted material"); continue        // self-facts don't quote
            }
            if draftingMarkers.contains(where: { lower.contains($0) }) {
                reject("drafting/roleplay"); continue
            }
            if lower.hasSuffix(":") || lower.hasSuffix("that") || lower.hasSuffix("the following") {
                reject("dangling fragment"); continue
            }
            if ["i have to say", "i have to admit", "i must say", "i must admit",
                "i always say", "i never know", "i'm a little ", "i am a little ",
                "i'm a bit ", "i am a bit ", "i'm a huge fan", "i'm a big fan"].contains(where: { lower.hasPrefix($0) }) {
                reject("idiom"); continue
            }
            let letters = sentence.filter(\.isLetter).count
            let loud = sentence.filter { $0.isNumber || "()=+/$%^*".contains($0) }.count
            if loud * 3 > letters {
                reject("formula/data"); continue
            }
            guard let match = profilePatterns.first(where: { lower.hasPrefix($0.pattern) }) else {
                reject("no assertion pattern"); continue
            }
            if (match.category == .preferences || match.category == .constraints)
                && sentence.count < 20 {
                reject("dangling fragment"); continue
            }
            if (match.category == .preferences || match.category == .constraints)
                && isConversationLocal(sentence: sentence, lowerSentence: lower, pattern: match.pattern) {
                reject(conversationLocalReason); continue
            }
            var text = sentence
            if !text.hasSuffix(".") && !text.hasSuffix("!") { text += "." }
            if let first = text.first, first.isLowercase {
                text = first.uppercased() + text.dropFirst()
            }
            out.append(FactCandidate(text: jsSlicePrefix(text, 220),
                                     category: match.category,
                                     pattern: canonicalPattern(match.pattern)))
        }
    }
    return out
}

public let conversationLocalReason = "conversation-local, not durable"

/// Durability filter for constraints/preferences. The strongest noise signal
/// is deictic reference — "I cannot recall THEM precisely", "I can't tell if
/// THEY'RE serious" — whose object lives only inside the conversation. The
/// second is a momentary state ("time", "willpower") with no durable anchor.
/// Finally the candidate must name something that survives outside the chat:
/// a proper noun (a certification, a school, Friday), a real amount ($2,400 —
/// but not "6 more paragraphs"), or a durable subject noun (training, budget, rent).
func isConversationLocal(sentence: String, lowerSentence: String, pattern: String) -> Bool {
    guard let r = lowerSentence.range(of: pattern) else { return false }
    let tail = String(lowerSentence[r.upperBound...])
    let tokens = tail.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)

    let deictic: Set<String> = ["that", "this", "it", "them", "these", "those",
                                "they", "he", "she", "him", "her"]
    for t in tokens.prefix(3) where deictic.contains(t) { return true }

    let localUnits: Set<String> = ["paragraph", "paragraphs", "word", "words", "sentence",
        "sentences", "character", "characters", "chars", "message", "messages", "line",
        "lines", "bullet", "bullets", "point", "points", "reply", "replies", "prompt",
        "prompts", "draft", "drafts", "version", "versions"]
    let momentary: Set<String> = ["time", "energy", "willpower", "patience", "motivation",
        "mood", "focus", "mental", "mentally", "brainpower", "headspace", "effort", "bother"]
    let durable: Set<String> = ["training", "budget", "budgeting", "money", "tuition",
        "deadline", "course", "courses", "class", "classes", "credit", "credits", "degree",
        "laptop", "computer", "car", "insurance", "rent", "income", "job", "work", "salary",
        "allergy", "allergic", "subscription", "account", "accounts", "license", "gpa",
        "unit", "units", "semester", "quarter", "apartment", "housing", "visa", "medication",
        "deficit", "expenses", "expense", "command", "commands", "school", "college",
        "university", "bank", "banking", "loan", "loans", "scholarship", "fafsa", "diet",
        "calories", "protein", "gym", "weight", "fund", "funds", "savings", "dorm",
        "printer", "phone", "macbook", "mac", "afford"]

    var digitAnchor = false
    for (i, t) in tokens.enumerated() where t.first?.isNumber == true {
        let next = i + 1 < tokens.count ? tokens[i + 1] : ""
        if !localUnits.contains(next) { digitAnchor = true }
    }
    var capAnchor = false
    let rawTokens = sentence.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    for (i, t) in rawTokens.enumerated() where i > 0 && t != "I" {
        if let f = t.first, f.isUppercase { capAnchor = true }
    }
    let hasDurable = tokens.contains { durable.contains($0) }
    let hasMomentary = tokens.contains { momentary.contains($0) }
    if hasMomentary && !hasDurable && !capAnchor { return true }         // state of mind, not a fact
    if !(digitAnchor || capAnchor || hasDurable) { return true }         // nothing survives the chat
    return false
}

func sentencesOf(_ s: String) -> [String] {
    var out: [String] = []
    var current = ""
    let chars = Array(s)
    for (i, ch) in chars.enumerated() {
        current.append(ch)
        // "." terminates only before whitespace/end — decimals must not split
        let terminates = ch == "!" || ch == "?" || ch == "\n"
            || (ch == "." && (i + 1 >= chars.count || chars[i + 1].isWhitespace))
        if terminates {
            let t = jsTrim(current)
            if !t.isEmpty { out.append(t) }
            current = ""
        }
    }
    let t = jsTrim(current)
    if !t.isEmpty { out.append(t) }
    return out
}

private func numericTokens(_ s: String) -> [String] {
    var out: [String] = []
    var current = ""
    for ch in s {
        if ch.isNumber || (ch == "." && !current.isEmpty) {
            current.append(ch)
        } else if !current.isEmpty {
            out.append(current)
            current = ""
        }
    }
    if !current.isEmpty { out.append(current) }
    return out
}

// MARK: - assembly

/// Rebuild the profile incrementally. The pipeline per changed conversation:
/// authorship-score every user message (pasted LLM prompts yield nothing) →
/// extract candidates → conversations with persona/proxy cues are quarantined
/// whole → clean candidates merge with semantic dedup and recency
/// supersession, tracking DISTINCT source conversations → the corpus
/// consensus on stable identity attributes then quarantines any conversation
/// that contradicts it. Curation (edit/delete/pin/confirm/release/exclude)
/// is keyed by fact id and always survives.
public func buildProfile(convs: [Conversation],
                         previous: Profile?,
                         embed: ((String) -> [Float]?)? = nil,
                         now: Double) -> Profile {
    var profile = previous ?? Profile()
    // schema 1 → 2: authorship filters and corroboration tracking need a full
    // rescan; user curation survives as overlays
    if profile.schemaVersion < 2 {
        profile.facts = profile.facts.filter { $0.deleted || $0.editedText != nil || $0.pinned }
        for i in profile.facts.indices { profile.facts[i].sources = [] }
        profile.scanned = [:]
        profile.quarantinedConvs = [:]
        profile.candidateCount = 0
        profile.rejected = [:]
        profile.schemaVersion = 2
    }
    profile.builtAt = now

    let baseline = buildVoiceBaseline(convs: convs)

    var currentHashes: [String: String] = [:]
    for c in convs { currentHashes[c.id] = embeddingContentHash(c) }
    let liveIds = Set(convs.map(\.id))
    let toScan = convs.filter {
        !profile.excludedConvs.contains($0.id) && profile.scanned[$0.id] != currentHashes[$0.id]
    }
    let rescanIds = Set(toScan.map(\.id))

    // drop source refs that are being rescanned or were excluded; facts left
    // sourceless survive only as curation overlays
    var facts = profile.facts
    for i in facts.indices {
        facts[i].sources.removeAll {
            rescanIds.contains($0.convId) || profile.excludedConvs.contains($0.convId)
        }
    }
    facts.removeAll {
        $0.sources.isEmpty && !$0.deleted && $0.editedText == nil && !$0.pinned && !$0.confirmed && !$0.released
    }

    var byId: [String: Int] = [:]
    for (i, f) in facts.enumerated() { byId[f.id] = i }

    var vectorCache: [String: [Float]?] = [:]
    func vec(_ text: String) -> [Float]? {
        guard let embed else { return nil }
        let key = String(normalizedUnit(text).prefix(300))
        if let v = vectorCache[key] { return v }
        let v = embed(key)
        vectorCache[key] = v
        return v
    }

    // Round A: extract per conversation + detect persona cues
    struct ConvScan {
        let conv: Conversation
        let candidates: [FactCandidate]
        let cue: String?
    }
    var scans: [ConvScan] = []
    for conv in toScan.sorted(by: { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }) {
        let candidates = extractFactCandidates(conv, baseline: baseline, rejected: &profile.rejected)
        profile.candidateCount += candidates.count
        scans.append(ConvScan(conv: conv, candidates: candidates, cue: personaCue(in: conv)))
        profile.scanned[conv.id] = currentHashes[conv.id]
        profile.quarantinedConvs.removeValue(forKey: conv.id)
    }

    func addSource(_ i: Int, _ conv: Conversation) {
        if !facts[i].sources.contains(where: { $0.convId == conv.id }) {
            facts[i].sources.append(FactSource(convId: conv.id, ts: conv.created))
            facts[i].sources.sort { $0.ts != $1.ts ? $0.ts < $1.ts : $0.convId < $1.convId }
        }
        facts[i].occurrences += 1
    }

    func merge(_ scan: ConvScan, quarantineReason: String?) {
        let conv = scan.conv
        let ts = conv.created
        for cand in scan.candidates {
            let id = hashId(normalizedUnit(cand.text))
            if let i = byId[id] {
                if quarantineReason != nil { continue }    // never corroborate from a flagged conv
                addSource(i, conv)
                if ts >= facts[i].sourceTs, facts[i].editedText == nil {
                    facts[i].text = cand.text
                }
                continue
            }
            var newFact = ProfileFact(id: id, text: cand.text, category: cand.category,
                                      pattern: cand.pattern,
                                      sources: [FactSource(convId: conv.id, ts: ts)],
                                      occurrences: 1)
            newFact.quarantineReason = quarantineReason
            var merged = false
            if let v = vec(cand.text) {
                for i in facts.indices where facts[i].category == cand.category && !facts[i].deleted
                    && !facts[i].authored {
                    guard let w = vec(facts[i].displayText) else { continue }
                    let cos = embeddingCosine(v, w)
                    let numsDiffer = numericTokens(cand.text) != numericTokens(facts[i].displayText)
                    if cos >= 0.92 && !numsDiffer {
                        if quarantineReason != nil { merged = true; break }   // skip: no corroboration
                        addSource(i, conv)
                        if ts >= facts[i].sourceTs && facts[i].editedText == nil {
                            facts[i].text = cand.text
                        }
                        merged = true
                        break
                    }
                    if quarantineReason != nil { continue }   // flagged convs never supersede
                    let sameSubject = (cos >= 0.92 && numsDiffer)
                        || (facts[i].pattern == cand.pattern && cos >= 0.75)
                    if sameSubject && facts[i].supersededBy == nil {
                        if facts[i].pinned {
                            newFact.supersededBy = facts[i].id   // pinned is authoritative
                        } else if ts >= facts[i].sourceTs {
                            facts[i].supersededBy = id           // recency wins
                        } else {
                            newFact.supersededBy = facts[i].id
                        }
                    }
                }
            }
            if !merged {
                byId[id] = facts.count
                facts.append(newFact)
            }
        }
    }

    // Round B: clean conversations corroborate and supersede
    for scan in scans where scan.cue == nil {
        merge(scan, quarantineReason: nil)
    }

    // Round C+D: corpus consensus on stable identity attributes, then
    // quarantine any scanned conversation that contradicts it — persona work
    // comes in clusters, so the whole conversation is suspect
    let consensus = consensusIdentity(facts: facts)
    for scan in scans where scan.cue == nil {
        let conflict = scan.candidates
            .filter { $0.category == .identity }
            .compactMap { identityConflict(identitySignals(in: $0.text), consensus: consensus,
                                           at: scan.conv.created) }
            .first
        guard let conflict else { continue }
        profile.quarantinedConvs[scan.conv.id] = conflict
        for i in facts.indices where !facts[i].released
            && facts[i].sources.count == 1 && facts[i].sources[0].convId == scan.conv.id {
            facts[i].quarantineReason = conflict
        }
    }

    // Round E: persona-cue conversations produce quarantined facts only
    for scan in scans {
        guard let cue = scan.cue else { continue }
        let reason = "persona/proxy cue: “\(cue.trimmingCharacters(in: .whitespaces))”"
        profile.quarantinedConvs[scan.conv.id] = reason
        merge(scan, quarantineReason: reason)
    }

    // a quarantined fact must not suppress the true fact it "superseded"
    for i in facts.indices where facts[i].isQuarantined {
        let qid = facts[i].id
        for j in facts.indices where facts[j].supersededBy == qid {
            facts[j].supersededBy = nil
        }
    }

    // final DOB interval: a user-authored birth date pins it exactly;
    // otherwise intersect every accepted (non-quarantined) age statement —
    // including single-source ones, which narrow the window without ever
    // defining the consensus that conflicts are judged against
    var authoredDOB: Double? = nil
    for f in facts where f.authored && !f.deleted {
        if let d = birthDate(in: f.displayText) { authoredDOB = d; break }
    }
    if let d = authoredDOB {
        profile.dobLowerMs = d - 1
        profile.dobUpperMs = d
    } else {
        var claims: [(age: Int, ts: Double)] = []
        for f in facts where f.category == .identity && !f.deleted && !f.isQuarantined
            && f.supersededBy == nil {
            if let a = identitySignals(in: f.displayText).age {
                for src in f.sources { claims.append((a, src.ts)) }
            }
        }
        if let dob = intersectDOBIntervals(claims) {
            profile.dobLowerMs = dob.lower
            profile.dobUpperMs = dob.upper
        }
    }

    profile.scanned = profile.scanned.filter { liveIds.contains($0.key) }
    profile.quarantinedConvs = profile.quarantinedConvs.filter { liveIds.contains($0.key) }
    facts.sort { a, b in
        if a.category != b.category {
            return ProfileCategory.allCases.firstIndex(of: a.category)! <
                   ProfileCategory.allCases.firstIndex(of: b.category)!
        }
        if a.pinned != b.pinned { return a.pinned }
        if a.sources.count != b.sources.count { return a.sources.count > b.sources.count }
        if a.sourceTs != b.sourceTs { return a.sourceTs > b.sourceTs }
        return a.id < b.id
    }
    profile.facts = facts
    return profile
}

// MARK: - curation

public func profileApplyEdit(_ profile: inout Profile, id: String, text: String) {
    guard let i = profile.facts.firstIndex(where: { $0.id == id }) else { return }
    profile.facts[i].editedText = jsTrim(text).isEmpty ? nil : jsTrim(text)
}

public func profileDelete(_ profile: inout Profile, id: String) {
    guard let i = profile.facts.firstIndex(where: { $0.id == id }) else { return }
    profile.facts[i].deleted = true
    for j in profile.facts.indices where profile.facts[j].supersededBy == id {
        profile.facts[j].supersededBy = nil
    }
}

public func profileTogglePin(_ profile: inout Profile, id: String) {
    guard let i = profile.facts.firstIndex(where: { $0.id == id }) else { return }
    profile.facts[i].pinned.toggle()
    guard profile.facts[i].pinned else { return }
    if let rival = profile.facts[i].supersededBy,
       let j = profile.facts.firstIndex(where: { $0.id == rival }) {
        profile.facts[j].supersededBy = id
    }
    profile.facts[i].supersededBy = nil
}

/// One-click confirm: a single-source fact the user vouches for enters the
/// paste block.
public func profileConfirm(_ profile: inout Profile, id: String) {
    guard let i = profile.facts.firstIndex(where: { $0.id == id }) else { return }
    profile.facts[i].confirmed = true
}

/// Release a quarantined fact — the user says it IS about them.
public func profileRelease(_ profile: inout Profile, id: String) {
    guard let i = profile.facts.firstIndex(where: { $0.id == id }) else { return }
    profile.facts[i].released = true
}

/// A fact the user wrote themselves: unconditionally in the paste block,
/// exempt from quarantine and supersession, persists like every other
/// curation decision. Writing "I was born on May 5, 2007." pins the DOB
/// consensus exactly and settles every future age question.
public func profileAddAuthoredFact(_ profile: inout Profile, text: String,
                                   category: ProfileCategory, now: Double) {
    let cleaned = jsTrim(text)
    guard !cleaned.isEmpty else { return }
    let id = hashId("authored:" + normalizedUnit(cleaned))
    if let i = profile.facts.firstIndex(where: { $0.id == id }) {
        profile.facts[i].deleted = false       // re-adding revives it
        return
    }
    var fact = ProfileFact(id: id, text: jsSlicePrefix(cleaned, 220), category: category,
                           pattern: "authored", sources: [], occurrences: 1)
    fact.authored = true
    fact.confirmed = true
    profile.facts.append(fact)
    if let dob = birthDate(in: cleaned) {
        profile.dobLowerMs = dob - 1
        profile.dobUpperMs = dob
    }
    _ = now
}

/// "may be out of date" marker for facts whose text embeds a stale monotone
/// value (the source text is never rewritten — both are shown).
public func staleMonotoneNote(_ fact: ProfileFact, profile: Profile, now: Double) -> String? {
    guard let lo = profile.dobLowerMs, let hi = profile.dobUpperMs,
          let stated = identitySignals(in: fact.displayText).age else { return nil }
    let current = ageFromDOB(lower: lo, upper: hi, at: now)
    guard stated != current else { return nil }
    return "may be out of date — stated at age \(stated); you're \(current) now"
}

/// "Not me": permanently exclude a conversation from profile extraction and
/// remove every fact that came from it. Persists (in the profile, which is
/// stored) and survives regeneration and new imports.
public func profileExcludeConversation(_ profile: inout Profile, convId: String) {
    profile.excludedConvs.insert(convId)
    profile.scanned.removeValue(forKey: convId)
    profile.quarantinedConvs.removeValue(forKey: convId)
    for i in profile.facts.indices {
        profile.facts[i].sources.removeAll { $0.convId == convId }
    }
    profile.facts.removeAll { $0.sources.isEmpty && !$0.deleted }
}

// MARK: - rendering

/// The paste-ready block: corroborated or user-trusted facts only. Clean
/// markdown, no citations (those live in the UI); sized to `budget` by
/// dropping the least-supported facts first (authored > pinned >
/// corroboration count > months > recency).
///
/// Monotone attributes render from the CONSENSUS, not stale text: with `now`
/// provided and a DOB interval known, the block states the current computed
/// age, and any fact whose text embeds a different age gets an explicit
/// "(stated when I was N; I'm M now)" note — never a silent rewrite.
public func profileMarkdown(_ profile: Profile, budget: Int, now: Double? = nil) -> String {
    var eligible = profile.facts.filter(\.inPasteBlock)
    guard !eligible.isEmpty else { return "" }
    eligible.sort { a, b in
        if a.authored != b.authored { return a.authored }
        if a.pinned != b.pinned { return a.pinned }
        if a.sources.count != b.sources.count { return a.sources.count > b.sources.count }
        if a.monthCount != b.monthCount { return a.monthCount > b.monthCount }
        return a.sourceTs > b.sourceTs
    }
    var currentAge: Int? = nil
    if let now, let lo = profile.dobLowerMs, let hi = profile.dobUpperMs {
        currentAge = ageFromDOB(lower: lo, upper: hi, at: now)
    }
    var kept = eligible
    func render(_ facts: [ProfileFact]) -> String {
        var lines = ["# About me", "",
                     "Standing context about me, distilled from my own past statements. Use it; don't re-ask.", ""]
        for cat in ProfileCategory.allCases {
            let inCat = facts.filter { $0.category == cat }
            let ageLine = cat == .identity && currentAge != nil
            guard !inCat.isEmpty || ageLine else { continue }
            lines.append("## \(cat.label)")
            if let age = currentAge, cat == .identity {
                lines.append("- I am \(age) years old.")
            }
            for f in inCat.sorted(by: { $0.sourceTs != $1.sourceTs ? $0.sourceTs > $1.sourceTs : $0.id < $1.id }) {
                var line = "- \(f.displayText)"
                if let age = currentAge,
                   let stated = identitySignals(in: f.displayText).age, stated != age {
                    line += " *(stated when I was \(stated); I'm \(age) now)*"
                }
                lines.append(line)
            }
            lines.append("")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var out = render(kept)
    while out.count > budget && kept.count > 1 {
        kept.removeLast()
        out = render(kept)
    }
    return out
}
