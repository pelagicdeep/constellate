import Foundation

// Context packs: a selection of conversations compressed into one compact
// markdown primer meant to be PASTED INTO A FRESH LLM CHAT — not an archive
// dump. The user's own words carry the context (intent, constraints,
// decisions, facts); assistant text is reduced to one outcome per
// conversation with the boilerplate stripped; near-identical content that
// recurs across conversations appears once; everything is chronological and
// hard-capped to a character budget.

public struct ContextPack {
    public let markdown: String
    public let chars: Int
    /// Rough LLM token estimate (chars / 4 — English prose averages ~4).
    public let approxTokens: Int
    public let conversationCount: Int
    /// User/outcome units dropped as exact or near duplicates of kept ones.
    public let droppedDuplicates: Int
    public let firstTs: Double
    public let lastTs: Double
    public let providers: [String]
}

public let contextPackBudgets = [4_000, 16_000, 64_000]

/// Build a context pack from a selection. `embed` (injectable for tests) maps
/// a text unit to a vector for near-duplicate detection; without it only
/// exact-normalized duplicates collapse.
public func buildContextPack(convs: [Conversation],
                             label: String? = nil,
                             budget: Int,
                             embed: ((String) -> [Float]?)? = nil) -> ContextPack {
    let sorted = convs.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }

    var providers: [String] = []
    for c in sorted where !providers.contains(c.provider) { providers.append(c.provider) }
    let times = sorted.map(\.created).filter { $0 != 0 }
    let firstTs = times.min() ?? 0
    let lastTs = times.max() ?? 0

    // themes for the generated summary: aggregate content tokens
    var termCounts: [String: Int] = [:]
    for c in sorted {
        for t in tokenize(convText(c)) { termCounts[t, default: 0] += 1 }
    }
    let themes = termCounts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        .prefix(6).map(\.key)

    // distill each conversation into units, deduplicating across the selection
    struct ConvBlock {
        let heading: String
        var userUnits: [String]
        var outcome: String?
    }
    var dropped = 0
    var seenNormalized = Set<String>()
    var keptVectors: [[Float]] = []
    // The budget loop re-distills up to 8 times; embedding each unit once per
    // CALL (not per iteration) is the difference between ~1 pass and ~8. The
    // 400-char prefix is plenty to recognize a near-duplicate.
    var unitVectors: [String: [Float]?] = [:]
    func vectorFor(_ norm: String) -> [Float]? {
        guard let embed else { return nil }
        let key = String(norm.prefix(400))
        if let cached = unitVectors[key] { return cached }
        let v = embed(key)
        unitVectors[key] = v
        return v
    }

    func isDuplicate(_ text: String) -> Bool {
        let norm = normalizedUnit(text)
        guard !norm.isEmpty else { return false }
        if seenNormalized.contains(norm) { return true }
        seenNormalized.insert(norm)
        // near-duplicate by embedding (raw cosine — same-unit paraphrases sit
        // high); bounded so a huge selection stays linear in practice
        if keptVectors.count < 400, let v = vectorFor(norm) {
            for kept in keptVectors where embeddingCosine(v, kept) >= 0.92 {
                return true
            }
            keptVectors.append(v)
        }
        return false
    }

    func distill(userCap: Int, outcomeCap: Int, maxUnits: Int, includeOutcome: Bool) -> [ConvBlock] {
        dropped = 0
        seenNormalized.removeAll()
        keptVectors.removeAll()
        var blocks: [ConvBlock] = []
        for c in sorted {
            var block = ConvBlock(heading: packHeading(c), userUnits: [], outcome: nil)
            for m in c.messages where m.role == .user {
                guard block.userUnits.count < maxUnits else { break }
                guard let unit = cleanUserUnit(m.text) else { continue }
                if isDuplicate(unit) { dropped += 1; continue }
                block.userUnits.append(clip(unit, userCap))
            }
            if includeOutcome,
               let last = c.messages.last(where: { $0.role == .assistant }),
               let outcome = cleanOutcome(last.text) {
                if isDuplicate(outcome) {
                    dropped += 1
                } else {
                    block.outcome = clip(outcome, outcomeCap)
                }
            }
            if !block.userUnits.isEmpty || block.outcome != nil {
                blocks.append(block)
            }
        }
        return blocks
    }

    func render(_ blocks: [ConvBlock]) -> String {
        var lines: [String] = []
        let title = label.flatMap { $0.isEmpty ? nil : $0 } ?? themes.prefix(3).joined(separator: ", ")
        lines.append("# Context pack: \(title)")
        lines.append("")
        var meta = "\(sorted.count) conversation\(sorted.count == 1 ? "" : "s") · \(providers.joined(separator: ", "))"
        if firstTs > 0 { meta += " · \(fmtDate(firstTs))–\(fmtDate(lastTs))" }
        lines.append(meta)
        if !themes.isEmpty { lines.append("Themes: \(themes.joined(separator: ", "))") }
        lines.append("")
        lines.append("Background context from my past LLM conversations, most recent last. Use it to answer without re-asking for this history.")
        for b in blocks {
            lines.append("")
            lines.append("## \(b.heading)")
            for u in b.userUnits {
                lines.append("- \(u.replacingOccurrences(of: "\n", with: "\n  "))")
            }
            if let o = b.outcome {
                lines.append("- Outcome: \(o.replacingOccurrences(of: "\n", with: "\n  "))")
            }
        }
        return lines.joined(separator: "\n")
    }

    // fit the budget: start generous, shrink caps geometrically, then drop
    // outcomes, then hard-truncate as the last resort
    var userCap = budget >= 32_000 ? 1200 : budget >= 8_000 ? 600 : 300
    var outcomeCap = userCap * 2 / 3
    var maxUnits = budget >= 32_000 ? 12 : budget >= 8_000 ? 6 : 3
    var includeOutcome = true
    var markdown = render(distill(userCap: userCap, outcomeCap: outcomeCap,
                                  maxUnits: maxUnits, includeOutcome: includeOutcome))
    var attempts = 0
    while markdown.count > budget && attempts < 8 {
        attempts += 1
        if userCap > 120 {
            userCap = max(120, userCap * 6 / 10)
            outcomeCap = max(80, outcomeCap * 6 / 10)
            maxUnits = max(1, maxUnits - 1)
        } else if includeOutcome {
            includeOutcome = false
        } else {
            break
        }
        markdown = render(distill(userCap: userCap, outcomeCap: outcomeCap,
                                  maxUnits: maxUnits, includeOutcome: includeOutcome))
    }
    if markdown.count > budget {
        let marker = "\n\n*[truncated to fit budget]*"
        let keep = max(0, budget - marker.count)
        var cut = String(markdown.prefix(keep))
        if let nl = cut.lastIndex(of: "\n") { cut = String(cut[..<nl]) }
        markdown = cut + marker
    }

    return ContextPack(markdown: markdown, chars: markdown.count,
                       approxTokens: markdown.count / 4,
                       conversationCount: sorted.count,
                       droppedDuplicates: dropped,
                       firstTs: firstTs, lastTs: lastTs, providers: providers)
}

private func packHeading(_ c: Conversation) -> String {
    var h = ""
    if c.created > 0 { h += fmtDate(c.created) + " · " }
    h += c.provider
    let t = jsTrim(c.title)
    if !t.isEmpty { h += " — " + t }
    return h
}

/// Lowercased, punctuation-free, whitespace-collapsed form used for exact
/// duplicate detection and as the embedding input.
func normalizedUnit(_ s: String) -> String {
    var out = ""
    var lastSpace = true
    for ch in s.lowercased() {
        if ch.isLetter || ch.isNumber {
            out.append(ch)
            lastSpace = false
        } else if !lastSpace {
            out.append(" ")
            lastSpace = true
        }
    }
    return out.trimmingCharacters(in: .whitespaces)
}

/// Bare acknowledgements carry no context: dropping them is what makes the
/// pack a primer instead of a transcript.
private let ackPhrases: Set<String> = [
    "thanks", "thank you", "thanks so much", "thank you so much", "ty", "thx",
    "ok", "okay", "k", "kk", "yes", "no", "yep", "yeah", "nope", "sure",
    "great", "good", "nice", "perfect", "awesome", "cool", "got it", "sounds good",
    "do it", "go ahead", "continue", "next", "please continue", "keep going",
    "yes please", "no thanks", "will do", "makes sense", "understood", "done",
    "hi", "hello", "hey",
]

/// A user message worth keeping: not an attachment marker, not a pleasantry
/// or bare acknowledgement, not empty. Short but substantive messages
/// ("use python 3.12 only") survive.
public func cleanUserUnit(_ text: String) -> String? {
    let t = jsTrim(text)
    if t.isEmpty || t == "[attachment]" { return nil }
    let norm = normalizedUnit(t)
    if norm.count < 4 { return nil }
    if ackPhrases.contains(norm) { return nil }
    return t
}

private let boilerplateOpeners = ["sure", "certainly", "of course", "absolutely",
                                  "great question", "good question", "happy to help",
                                  "i'd be happy to", "got it", "you're right", "you are right"]
private let boilerplateClosers = ["let me know", "hope this helps", "i hope this helps",
                                  "feel free", "anything else", "happy to help",
                                  "would you like", "do you want me to", "if you have any",
                                  "don't hesitate", "good luck"]

/// The assistant's final message reduced to its substance: leading filler
/// words and trailing pleasantry sentences removed. Returns nil when nothing
/// substantive remains.
public func cleanOutcome(_ text: String) -> String? {
    var t = jsTrim(text)
    guard !t.isEmpty else { return nil }
    // strip a boilerplate opener at the very start ("Sure! ", "Certainly, ")
    let lower = t.lowercased()
    for opener in boilerplateOpeners where lower.hasPrefix(opener) {
        let after = t.index(t.startIndex, offsetBy: opener.count)
        let rest = String(t[after...])
        if let first = rest.first, [",", "!", ".", ":", "—"].contains(String(first)) {
            t = jsTrim(String(rest.dropFirst()))
        } else if rest.first == " " {
            t = jsTrim(rest)
        }
        break
    }
    // drop trailing pleasantry sentences
    var sentences = splitSentences(t)
    while let last = sentences.last {
        let l = last.lowercased()
        if boilerplateClosers.contains(where: { l.contains($0) }) {
            sentences.removeLast()
        } else {
            break
        }
    }
    let out = jsTrim(sentences.joined(separator: " "))
    return out.isEmpty ? nil : out
}

private func splitSentences(_ s: String) -> [String] {
    var out: [String] = []
    var current = ""
    for ch in s {
        current.append(ch)
        if ch == "." || ch == "!" || ch == "?" || ch == "\n" {
            let t = jsTrim(current)
            if !t.isEmpty { out.append(t) }
            current = ""
        }
    }
    let t = jsTrim(current)
    if !t.isEmpty { out.append(t) }
    return out
}

private func clip(_ s: String, _ cap: Int) -> String {
    guard s.count > cap else { return s }
    var cut = String(s.prefix(cap))
    if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > cap * 6 / 10 {
        cut = String(cut[..<space])
    }
    return cut + "…"
}
