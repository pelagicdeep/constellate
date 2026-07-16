import Foundation

// Authorship analysis for profile extraction. The user role is NOT one
// voice: it contains the user actually talking (short, lowercase, typo-heavy
// on this corpus), the user writing AS someone else (personas, work done on
// a friend's behalf), and long LLM-authored prompts pasted verbatim
// (polished, structured, imperative). Facts may only come from the first.

// MARK: - the user's own voice baseline

public struct VoiceBaseline: Codable, Sendable {
    /// Median character length of the user's own short messages.
    public var medianLength: Double
    /// Fraction of sentences that start uppercase.
    public var capitalizationRate: Double
    /// Informality marks (lowercase standalone "i", missing-apostrophe
    /// contractions, lowercase sentence starts) per 100 words.
    public var informalityPer100: Double
    /// Punctuation characters per 100 characters.
    public var punctuationDensity: Double
    public var sampleCount: Int
}

private let missingApostropheWords: Set<String> = [
    "im", "cant", "dont", "wont", "didnt", "isnt", "wasnt", "arent", "ive",
    "id", "ill", "thats", "theres", "youre", "hes", "shes", "its", "lets",
    "doesnt", "havent", "couldnt", "shouldnt", "wouldnt", "whats", "jsut",
]

/// Lowercase standalone "i", dropped-apostrophe words, lowercase sentence
/// starts — the marks of someone typing fast in their own voice.
public func informalityMarks(_ text: String) -> Int {
    var marks = 0
    var prevIsBoundary = true
    var word = ""
    func flushWord() {
        defer { word = "" }
        guard !word.isEmpty else { return }
        if word == "i" { marks += 1 }
        if missingApostropheWords.contains(word.lowercased()) && word == word.lowercased() {
            marks += 1
        }
    }
    for ch in text {
        if ch.isLetter {
            word.append(ch)
        } else {
            flushWord()
        }
        _ = prevIsBoundary
        prevIsBoundary = !ch.isLetter
    }
    flushWord()
    for s in sentencesOf(text) {
        if let first = s.first, first.isLetter, first.isLowercase { marks += 1 }
    }
    return marks
}

/// Baseline from the user's own short unstructured messages — the pool where
/// pasted prompts essentially never live.
public func buildVoiceBaseline(convs: [Conversation]) -> VoiceBaseline? {
    var lengths: [Int] = []
    var sentenceCount = 0, upperStarts = 0
    var words = 0, marks = 0
    var punct = 0, chars = 0
    for c in convs {
        for m in c.messages where m.role == .user {
            let t = jsTrim(m.text)
            guard !t.isEmpty, t.count <= 400, !hasMarkdownStructure(t) else { continue }
            lengths.append(t.count)
            for s in sentencesOf(t) {
                sentenceCount += 1
                if let f = s.first, f.isUppercase { upperStarts += 1 }
            }
            words += t.split(whereSeparator: \.isWhitespace).count
            marks += informalityMarks(t)
            chars += t.count
            punct += t.filter { ".,;:!?—-()".contains($0) }.count
        }
    }
    guard lengths.count >= 10, words > 0, chars > 0 else { return nil }
    let sorted = lengths.sorted()
    return VoiceBaseline(medianLength: Double(sorted[sorted.count / 2]),
                         capitalizationRate: sentenceCount == 0 ? 1 : Double(upperStarts) / Double(sentenceCount),
                         informalityPer100: Double(marks) / Double(words) * 100,
                         punctuationDensity: Double(punct) / Double(chars) * 100,
                         sampleCount: lengths.count)
}

// MARK: - per-message authorship

public struct AuthorshipSignals {
    public var structure = false   // markdown headers / lists / fences
    public var emDash = false
    public var aiVoice = false     // second-person instructions to an AI
    public var polished = false    // long, multi-paragraph, zero informality
}

private let aiVoicePhrases = [
    "you are a", "you are an", "you're a", "your task", "your job is",
    "do not ask", "don't ask for", "work autonomously", "verify with",
    "commit in logical", "you must", "do not stop", "as an ai",
    "you should always", "respond only", "output only", "follow these",
    "adhere to", "your role is", "do not wait for", "i want you to always",
    "step-by-step instructions",
]

func hasMarkdownStructure(_ text: String) -> Bool {
    if text.contains("```") { return true }
    for line in text.components(separatedBy: "\n") {
        let t = line.drop(while: { $0 == " " })
        if t.hasPrefix("# ") || t.hasPrefix("## ") || t.hasPrefix("- ") || t.hasPrefix("* ") { return true }
        if let first = t.first, first.isNumber, t.dropFirst().hasPrefix(". ") { return true }
    }
    return false
}

public func authorshipSignals(_ text: String, baseline: VoiceBaseline?) -> AuthorshipSignals {
    var s = AuthorshipSignals()
    s.structure = hasMarkdownStructure(text)
    s.emDash = text.contains("—")
    let lower = text.lowercased()
    s.aiVoice = aiVoicePhrases.contains { lower.contains($0) }
    // "polished" is judged against the USER's baseline: long, multiple
    // paragraphs, and none of the informality their own writing always
    // carries. If their own
    // style is polished (informal baseline near zero), this signal stays off
    // and only the explicit ai-voice/structure combinations can reject.
    let paragraphs = text.components(separatedBy: "\n\n").filter { !jsTrim($0).isEmpty }
    let informalBaseline = baseline.map { $0.informalityPer100 >= 0.5 } ?? true
    s.polished = text.count >= 600 && paragraphs.count >= 2
        && informalityMarks(text) == 0 && informalBaseline
    return s
}

/// The tell is polish + structure + AI-directed voice together — never
/// length alone. A genuinely long earnest message in the user's own voice carries
/// informality marks and fails the `polished` test.
public func messageLooksPasted(_ text: String, baseline: VoiceBaseline?) -> Bool {
    let s = authorshipSignals(text, baseline: baseline)
    if s.aiVoice && (s.structure || s.polished || s.emDash) { return true }
    if s.structure && s.polished { return true }
    if s.polished && s.emDash && text.count > 900 { return true }
    return false
}

// MARK: - persona / proxy cues (conversation level)

/// Proxy/persona framing. Bare relational mentions ("my girlfriend", "she
/// is") are deliberately NOT cues — a user mentions real people constantly
/// while talking about themselves, and a first pass with those cues
/// over-quarantined many of the user's own first-person conversations
/// (e.g. a durable constraint like "I cannot afford the tuition here").
/// A cue needs the work-done-for-someone-else shape; identity assertions
/// that slip past land in the consensus-conflict net instead.
public let personaCues = [
    "as if i were", "as if i was", "pretend i'm", "pretend im", "pretend i am",
    "act as if i", "roleplay", "role-play", "write as ", "answer as ",
    "for my friend", "for a friend", "on behalf of",
    "for my girlfriend", "for my boyfriend", "for my sister", "for my brother",
    "for my mom", "for my mother", "for my dad", "for my father",
    "for my wife", "for my husband",
    "my girlfriend needs", "my sister needs", "my brother needs",
    "help my girlfriend", "help my sister", "help my brother",
    "help my mom", "help my dad",
    "her gpa", "his gpa", "her resume", "his resume", "her essay", "his essay",
]

/// First persona cue found in the conversation's user messages, or nil.
public func personaCue(in conv: Conversation) -> String? {
    for m in conv.messages where m.role == .user {
        let lower = m.text.lowercased()
        for cue in personaCues where lower.contains(cue) {
            return cue
        }
    }
    return nil
}

// MARK: - identity signals + corpus consensus

public struct IdentitySignals: Sendable {
    public var age: Int? = nil
    public var sex: String? = nil          // "m" / "f"
    public var weightLbs: Double? = nil
    public var isEmpty: Bool { age == nil && sex == nil && weightLbs == nil }
}

private let ageRegex = try! NSRegularExpression(pattern: #"\b(\d{1,2})\s*(?:yo\b|-?\s*years?[- ]old)"#)
private let weightRegex = try! NSRegularExpression(pattern: #"\b(\d{2,3}(?:\.\d)?)\s*(?:lbs?\b|pounds\b)"#)
private let maleTokens: Set<String> = ["male", "man", "guy", "dude", "boy"]
private let femaleTokens: Set<String> = ["female", "woman", "girl", "gal"]

public func identitySignals(in text: String) -> IdentitySignals {
    var out = IdentitySignals()
    let lower = text.lowercased()
    let range = NSRange(lower.startIndex..., in: lower)
    if let m = ageRegex.firstMatch(in: lower, range: range),
       let r = Range(m.range(at: 1), in: lower), let age = Int(lower[r]), (10...90).contains(age) {
        out.age = age
    }
    if let m = weightRegex.firstMatch(in: lower, range: range),
       let r = Range(m.range(at: 1), in: lower), let w = Double(lower[r]), (60...500).contains(w) {
        out.weightLbs = w
    }
    let tokens = Set(lower.split(whereSeparator: { !$0.isLetter }).map(String.init))
    if !tokens.isDisjoint(with: femaleTokens) {
        out.sex = "f"
    } else if !tokens.isDisjoint(with: maleTokens) {
        out.sex = "m"
    }
    return out
}

// Identity attributes come in three kinds and each behaves differently:
//
// IMMUTABLE (sex, name) — a contradiction is real evidence of persona/proxy
// work and quarantines the conversation.
//
// MONOTONE (age, class year — anything that advances with time) — never
// compared as raw values: an archive spans years, so the same person is
// legitimately 18 in one conversation and 19 in a later one. Every age
// assertion at time T implies a date-of-birth interval (T−(N+1)y, T−Ny];
// the consensus is the INTERSECTION of those intervals, and a statement
// conflicts only when its implied interval is disjoint from it.
//
// VOLATILE (weight, GPA, body fat, budget) — never quarantine anything,
// ever; they change on purpose and resolve by recency through supersession.

public let yearMs = 365.2425 * 86_400_000.0

/// Claim of age N at time T ⇒ DOB in (T − (N+1) years, T − N years].
public func dobInterval(age: Int, at ts: Double) -> (lower: Double, upper: Double) {
    (ts - Double(age + 1) * yearMs, ts - Double(age) * yearMs)
}

private func dobDisjoint(_ a: (lower: Double, upper: Double),
                         _ b: (lower: Double, upper: Double)) -> Bool {
    a.upper <= b.lower || b.upper <= a.lower
}

/// Intersect DOB intervals, newest claim first; a claim that would empty the
/// intersection is skipped (stale restatements of an old age inside a
/// multi-year archive are expected, not evidence of a different person).
public func intersectDOBIntervals(_ claims: [(age: Int, ts: Double)]) -> (lower: Double, upper: Double)? {
    guard !claims.isEmpty else { return nil }
    var lower = -Double.infinity
    var upper = Double.infinity
    for claim in claims.sorted(by: { $0.ts != $1.ts ? $0.ts > $1.ts : $0.age > $1.age }) {
        let iv = dobInterval(age: claim.age, at: claim.ts)
        let nl = max(lower, iv.lower), nu = min(upper, iv.upper)
        if nl < nu {
            lower = nl
            upper = nu
        }
    }
    guard lower > -Double.infinity else { return nil }
    return (lower, upper)
}

/// Age implied by a DOB interval at `now` (interval midpoint — deterministic
/// even when a birthday falls inside the uncertainty window).
public func ageFromDOB(lower: Double, upper: Double, at now: Double) -> Int {
    max(0, Int(((now - (lower + upper) / 2) / yearMs).rounded(.down)))
}

public struct ConsensusIdentity: Sendable {
    public var sex: String? = nil                                  // immutable
    public var dob: (lower: Double, upper: Double)? = nil          // monotone
    public init() {}
}

/// "born May 5, 2007" in a user-authored fact pins the DOB exactly.
private let bornRegex = try! NSRegularExpression(
    pattern: #"born\s+(?:on\s+)?(january|february|march|april|may|june|july|august|september|october|november|december)\s+(\d{1,2}),?\s+(\d{4})"#,
    options: [.caseInsensitive])

public func birthDate(in text: String) -> Double? {
    let lower = text.lowercased()
    let range = NSRange(lower.startIndex..., in: lower)
    guard let m = bornRegex.firstMatch(in: lower, range: range),
          let monthR = Range(m.range(at: 1), in: lower),
          let dayR = Range(m.range(at: 2), in: lower),
          let yearR = Range(m.range(at: 3), in: lower),
          let day = Int(lower[dayR]), let year = Int(lower[yearR]) else { return nil }
    let months = ["january", "february", "march", "april", "may", "june", "july",
                  "august", "september", "october", "november", "december"]
    guard let month = months.firstIndex(of: String(lower[monthR])) else { return nil }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let d = DateComponents(calendar: cal, year: year, month: month + 1, day: day).date
    return d.map { $0.timeIntervalSince1970 * 1000 }
}

/// Consensus from corroborated identity facts (≥ 2 conversations): immutable
/// sex by majority; DOB by intersecting every (age, statement-time) pair. A
/// user-authored fact stating a birth date pins the DOB exactly and settles
/// every age question permanently.
public func consensusIdentity(facts: [ProfileFact]) -> ConsensusIdentity {
    var c = ConsensusIdentity()
    for f in facts where f.authored && !f.deleted {
        if let dob = birthDate(in: f.displayText) {
            c.dob = (dob - 1, dob)     // exact, half-open convention preserved
            break
        }
    }
    var sexes: [String] = []
    var ageClaims: [(age: Int, ts: Double)] = []
    for f in facts where f.category == .identity && f.sources.count >= 2
        && !f.deleted && f.quarantineReason == nil {
        let s = identitySignals(in: f.displayText)
        if let x = s.sex { sexes.append(x) }
        if let a = s.age {
            for src in f.sources { ageClaims.append((a, src.ts)) }
        }
    }
    var counts: [String: Int] = [:]
    for x in sexes { counts[x, default: 0] += 1 }
    c.sex = counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
    if c.dob == nil {
        c.dob = intersectDOBIntervals(ageClaims)
    }
    return c
}

/// Human-readable conflict, or nil when the signals fit the consensus.
/// Immutable attributes conflict on any mismatch; monotone age conflicts
/// only when its implied birth-date interval is disjoint from the consensus
/// interval; volatile attributes (weight, GPA) never conflict.
public func identityConflict(_ s: IdentitySignals, consensus c: ConsensusIdentity,
                             at ts: Double) -> String? {
    if let a = s.age, let dob = c.dob {
        let claim = dobInterval(age: a, at: ts)
        if dobDisjoint(claim, dob) {
            return "states age \(a), which is inconsistent with the birth-date window your corroborated statements imply"
        }
    }
    if let x = s.sex, let cx = c.sex, x != cx {
        return "states a different sex than your corroborated profile"
    }
    return nil
}
