import Foundation

// Conservative provider detection for dropped .md/.txt files that carry no
// provider in their frontmatter. Native-only extension over the web reference
// (the web's markdown parser never guesses): content signatures score strong
// (role structure, model slugs) or weak (product-name mentions), the filename
// is weak evidence, and a provider is assigned only when its score reaches the
// confidence threshold with a strict lead — otherwise the neutral "markdown"
// provider stays.

private func rx(_ pattern: String, _ options: NSRegularExpression.Options = [.caseInsensitive, .anchorsMatchLines]) -> NSRegularExpression {
    try! NSRegularExpression(pattern: pattern, options: options)
}

// role/structure markers (strong)
private let chatgptSaidRegex = rx("^(You said:|ChatGPT said:)\\s*$")
private let claudePairHumanRegex = rx("^Human:")
private let claudePairAssistantRegex = rx("^Assistant:")
private let geminiRoleRegex = rx("^(Gemini|Bard):")

// model slugs (strong)
private let gptSlugRegex = rx("\\bgpt-[345][\\w.-]*\\b|\\bo[134]-mini\\b")
private let claudeSlugRegex = rx("\\bclaude-?\\s?(instant|[234][\\w.-]*|opus|sonnet|haiku)\\b")
private let geminiSlugRegex = rx("\\bgemini[- ](\\d[\\w.-]*|pro|flash|ultra|nano)\\b")

// product-name mentions (weak)
private let chatgptMentionRegex = rx("\\bChatGPT\\b")
private let claudeMentionRegex = rx("\\bClaude\\b")
private let geminiMentionRegex = rx("\\bGemini\\b|\\bBard\\b")

private func has(_ regex: NSRegularExpression, _ s: String) -> Bool {
    regex.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
}

/// Returns "chatgpt" / "claude" / "gemini" when the evidence is confident, or
/// nil to keep the neutral markdown provider.
public func detectProvider(filename: String, body: String) -> String? {
    let lowerName = filename.lowercased()
    var scores: [(provider: String, score: Int)] = []

    var chatgpt = 0
    if has(chatgptSaidRegex, body) { chatgpt += 2 }
    if has(gptSlugRegex, body) { chatgpt += 2 }
    if has(chatgptMentionRegex, body) { chatgpt += 1 }
    if lowerName.contains("chatgpt") || lowerName.contains("gpt") { chatgpt += 1 }
    scores.append(("chatgpt", chatgpt))

    var claude = 0
    if has(claudePairHumanRegex, body) && has(claudePairAssistantRegex, body) { claude += 2 }
    if has(claudeSlugRegex, body) { claude += 2 }
    if has(claudeMentionRegex, body) { claude += 1 }
    if lowerName.contains("claude") { claude += 1 }
    scores.append(("claude", claude))

    var gemini = 0
    if has(geminiRoleRegex, body) { gemini += 2 }
    if has(geminiSlugRegex, body) { gemini += 2 }
    if has(geminiMentionRegex, body) { gemini += 1 }
    if lowerName.contains("gemini") || lowerName.contains("bard") { gemini += 1 }
    scores.append(("gemini", gemini))

    let sorted = scores.sorted { $0.score > $1.score }
    let best = sorted[0], second = sorted[1]
    guard best.score >= 2, best.score > second.score else { return nil }
    return best.provider
}
