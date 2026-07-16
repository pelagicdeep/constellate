import Foundation

// Deterministic halves of the on-device assistant: building the numbered
// excerpt context an answer must be grounded in, and parsing the [n]
// citations back out. The model call itself lives in the app layer behind
// availability checks; everything here is pure and tested.

/// Numbered excerpts for grounded question answering: title, provider, date,
/// the user's opening ask and the final outcome, greedily packed to `budget`
/// characters. Returns the context text and which of the given conversation
/// indices made it in (in order — citation [1] is included[0]).
public func groundingContext(convs: [Conversation], indices: [Int],
                             budget: Int) -> (text: String, included: [Int]) {
    var blocks: [String] = []
    var included: [Int] = []
    var used = 0
    for i in indices {
        guard i >= 0, i < convs.count else { continue }
        let c = convs[i]
        var lines = ["[\(included.count + 1)] \(c.title) (\(c.provider), \(fmtDate(c.created)))"]
        if let q = c.messages.first(where: { $0.role == .user }).flatMap({ cleanUserUnit($0.text) }) {
            lines.append("  Asked: \(clipLine(q, 300))")
        }
        if let a = c.messages.last(where: { $0.role == .assistant }).flatMap({ cleanOutcome($0.text) }) {
            lines.append("  Outcome: \(clipLine(a, 300))")
        }
        let block = lines.joined(separator: "\n")
        if used + block.count + 2 > budget { break }
        blocks.append(block)
        included.append(i)
        used += block.count + 2
    }
    return (blocks.joined(separator: "\n\n"), included)
}

/// Two-sided sample for explaining a structural gap: what each community is
/// about, from its members' own opening asks.
public func gapContext(convs: [Conversation], sideA: [Int], sideB: [Int],
                       labelA: String, labelB: String, budget: Int) -> String {
    func side(_ name: String, _ label: String, _ members: [Int], _ half: Int) -> String {
        var lines = ["\(name) — \"\(label)\":"]
        var used = 0
        for i in members {
            guard i >= 0, i < convs.count else { continue }
            let c = convs[i]
            let ask = c.messages.first(where: { $0.role == .user }).flatMap { cleanUserUnit($0.text) }
            let line = "- \(clipLine(c.title, 80))\(ask.map { ": \(clipLine($0, 140))" } ?? "")"
            if used + line.count > half { break }
            lines.append(line)
            used += line.count
        }
        return lines.joined(separator: "\n")
    }
    let half = budget / 2
    return side("Side A", labelA, sideA, half) + "\n\n" + side("Side B", labelB, sideB, half)
}

/// Parse inline citations like [1], [2] out of a model answer: 1-based,
/// bounded by `count`, unique, in order of first appearance.
public func citationIndices(in answer: String, count: Int) -> [Int] {
    var out: [Int] = []
    var seen = Set<Int>()
    var digits = ""
    var inBracket = false
    for ch in answer {
        if ch == "[" {
            inBracket = true
            digits = ""
        } else if inBracket, ch.isNumber {
            digits.append(ch)
        } else if inBracket, ch == "]" {
            if let n = Int(digits), n >= 1, n <= count, seen.insert(n).inserted {
                out.append(n)
            }
            inBracket = false
        } else {
            inBracket = false
        }
    }
    return out
}

private func clipLine(_ s: String, _ cap: Int) -> String {
    let one = s.replacingOccurrences(of: "\n", with: " ")
    return one.count <= cap ? one : String(one.prefix(cap)) + "…"
}
