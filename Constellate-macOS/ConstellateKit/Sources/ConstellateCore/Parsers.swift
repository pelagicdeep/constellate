import Foundation

// Faithful ports of the provider parsers between the PURE markers in index.html.
// They work on JSONSerialization output (Any) to keep the reference's loose-typing
// behavior: missing keys, numbers-as-strings, and truthiness all match JS.

@inline(__always) func asDict(_ v: Any?) -> [String: Any]? { v as? [String: Any] }
@inline(__always) func asArray(_ v: Any?) -> [Any]? { v as? [Any] }
@inline(__always) func asString(_ v: Any?) -> String? { v as? String }

/// JS string concatenation operand: undefined → "undefined", numbers → JS ToString.
private func concatOperand(_ v: Any?) -> String {
    guard let v, !(v is NSNull) else { return "undefined" }
    if let s = v as? String { return s }
    if let n = v as? NSNumber { return jsNumberString(n.doubleValue) }
    return "undefined"
}

// MARK: - ChatGPT

public func parseChatGPT(_ json: Any) -> [Conversation] {
    let arr = asArray(json) ?? asArray(asDict(json)?["conversations"]) ?? []
    var convs: [Conversation] = []
    for item in arr {
        guard let c = asDict(item), let mapping = asDict(c["mapping"]) else { continue }
        var model = ""
        var nodes: [Message] = []
        // Canonical thread: walk up from current_node; fall back to every node by time.
        var chain: [[String: Any]] = []
        if let start = asString(c["current_node"]), mapping[start] != nil {
            var id: String? = start
            while let cur = id, let node = asDict(mapping[cur]) {
                chain.append(node)
                id = asString(node["parent"])
            }
            chain.reverse()
        }
        if chain.count < 2 {
            // The reference sorts Object.values(mapping) by create_time with JS's
            // stable sort, which preserves file order for ties. JSONSerialization
            // loses key order, so ties break on the mapping key instead — the only
            // ordering deviation from the web app, and only for equal timestamps
            // on the degenerate no-current_node path.
            var pairs = mapping.compactMap { key, value in asDict(value).map { (key, $0) } }
            pairs.sort { lhs, rhs in
                let a = (asDict(lhs.1["message"])?["create_time"] as? NSNumber)?.doubleValue ?? 0
                let b = (asDict(rhs.1["message"])?["create_time"] as? NSNumber)?.doubleValue ?? 0
                return a != b ? a < b : lhs.0 < rhs.0
            }
            chain = pairs.map(\.1)
        }
        for n in chain {
            guard let m = asDict(n["message"]), let content = asDict(m["content"]) else { continue }
            if let slug = asString(asDict(m["metadata"])?["model_slug"]), !slug.isEmpty {
                model = slug
            }
            let role = asString(asDict(m["author"])?["role"]) ?? "assistant"
            if role == "system" && !jsTruthy(asDict(m["metadata"])?["is_user_system_message"]) {
                continue
            }
            let ct = asString(content["content_type"]) ?? ""
            var text = ""
            if ct == "text" || ct == "multimodal_text" {
                let parts = asArray(content["parts"]) ?? []
                text = jsTrim(parts.map { p -> String in
                    if let s = p as? String { return s }
                    guard let pd = asDict(p) else { return "" }
                    if asString(pd["content_type"]) == "audio_transcription" {
                        return asString(pd["text"]) ?? ""
                    }
                    if jsTruthy(pd["asset_pointer"]) { return "[image]" }
                    return ""
                }.joined(separator: "\n"))
            } else if ct == "code" {
                if let t = asString(content["text"]), !t.isEmpty { text = "```\n\(t)\n```" }
            } else if ct == "execution_output" {
                if let t = asString(content["text"]), !t.isEmpty { text = "```output\n\(t)\n```" }
            } else if ct == "user_editable_context" || ct == "model_editable_context" {
                continue
            } else if let t = asString(content["text"]), !t.isEmpty {
                text = t
            }
            if text.isEmpty { continue }
            let mappedRole: Role = role == "tool" ? .tool : (Role(rawValue: role) ?? .assistant)
            nodes.append(Message(role: mappedRole, text: text, ts: toMs(m["create_time"])))
        }
        let native = asString(c["conversation_id"]).flatMap { $0.isEmpty ? nil : $0 }
            ?? asString(c["id"]).flatMap { $0.isEmpty ? nil : $0 }
            ?? hashId(concatOperand(c["title"]) + concatOperand(c["create_time"]))
        convs.append(finishConv(Conversation(
            id: "chatgpt:" + native,
            provider: "chatgpt",
            title: asString(c["title"]) ?? "",
            model: model,
            created: toMs(c["create_time"]),
            updated: toMs(c["update_time"]),
            messages: nodes
        )))
    }
    return convs
}

// MARK: - Claude

public func parseClaude(_ json: Any) -> [Conversation] {
    let arr = asArray(json) ?? asArray(asDict(json)?["conversations"]) ?? []
    var convs: [Conversation] = []
    for item in arr {
        guard let c = asDict(item), let chatMessages = asArray(c["chat_messages"]) else { continue }
        var msgs: [Message] = []
        for mAny in chatMessages {
            guard let m = asDict(mAny) else { continue }
            var text = asString(m["text"]) ?? ""
            if text.isEmpty, let content = asArray(m["content"]) {
                text = content.compactMap { p -> String? in
                    guard let pd = asDict(p), asString(pd["type"]) == "text",
                          let t = asString(pd["text"]), !t.isEmpty else { return nil }
                    return t
                }.joined(separator: "\n")
            }
            if jsTrim(text).isEmpty { continue }
            let role: Role = asString(m["sender"]) == "human" ? .user : .assistant
            msgs.append(Message(role: role, text: text, ts: toMs(m["created_at"])))
        }
        let native = asString(c["uuid"]).flatMap { $0.isEmpty ? nil : $0 }
            ?? hashId((asString(c["name"]) ?? "") + concatOperand(c["created_at"]))
        convs.append(finishConv(Conversation(
            id: "claude:" + native,
            provider: "claude",
            title: asString(c["name"]) ?? "",
            model: asString(c["model"]) ?? "",
            created: toMs(c["created_at"]),
            updated: toMs(c["updated_at"]),
            messages: msgs
        )))
    }
    return convs
}

// MARK: - Gemini Takeout

private let geminiHeaderRegex = try! NSRegularExpression(pattern: "gemini|bard", options: [.caseInsensitive])
private let promptedRegex = try! NSRegularExpression(pattern: "^(Prompted|Imported prompt)\\s+", options: [.caseInsensitive])
private let usedGeminiRegex = try! NSRegularExpression(pattern: "^used gemini", options: [.caseInsensitive])
// Takeout subtitles are usually attachment metadata ("Attached 1 file.",
// "-  Screenshot … .png"), not the assistant's reply; only prose is ingested.
private let geminiAttachRegex = try! NSRegularExpression(pattern: "^(attached\\s+\\d+\\s+file|-\\s)", options: [.caseInsensitive])
private let geminiFilenameRegex = try! NSRegularExpression(pattern: "^\\S[^\\n]*\\.(png|jpe?g|webp|gif|heic|pdf|docx?|txt)\\s*$", options: [.caseInsensitive])

func geminiSubtitleIsProse(_ s: String) -> Bool {
    let t = jsTrim(s)
    return !t.isEmpty && !regexMatches(geminiAttachRegex, t) && !regexMatches(geminiFilenameRegex, t)
}

func regexMatches(_ re: NSRegularExpression, _ s: String) -> Bool {
    re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
}
private func regexReplace(_ re: NSRegularExpression, _ s: String, with template: String) -> String {
    re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
}

/// Google Takeout MyActivity.json — prompts only (Google omits replies).
/// Consecutive activity within 40 min groups into one session.
public func parseGeminiTakeout(_ json: Any) -> [Conversation] {
    let arr = asArray(json) ?? []
    struct Item { let text: String; let ts: Double; let extra: String }
    var items: [Item] = []
    for a in arr {
        guard let d = asDict(a) else { continue }
        let header = asString(d["header"]) ?? ""
        guard regexMatches(geminiHeaderRegex, header) else { continue }
        let subs = (asArray(d["subtitles"]) ?? [])
            .compactMap { asString(asDict($0)?["name"]) }
            .filter { !$0.isEmpty }
        let prose = subs.filter(geminiSubtitleIsProse)
        var text = jsTrim(regexReplace(promptedRegex, asString(d["title"]) ?? "", with: ""))
        // attachment-only entries still count as a turn, without filename vocabulary
        if text.isEmpty && prose.count < subs.count { text = "[attachment]" }
        items.append(Item(text: text, ts: toMs(d["time"]), extra: prose.joined(separator: "\n")))
    }
    items = items.filter { !$0.text.isEmpty && !regexMatches(usedGeminiRegex, $0.text) }
    items.sort { $0.ts < $1.ts }   // Swift sort is stable, like modern JS engines

    var convs: [Conversation] = []
    var cur: Conversation? = nil
    var last: Double = 0
    for it in items {
        if cur == nil || it.ts - last > 40 * 60 * 1000 {
            if let done = cur { convs.append(done) }
            cur = Conversation(
                id: "gemini:" + hashId(it.text + jsNumberString(it.ts)),
                provider: "gemini",
                title: jsSlicePrefix(it.text, 60),
                model: "",
                created: it.ts,
                updated: it.ts,
                messages: []
            )
        }
        cur!.messages.append(Message(role: .user, text: it.text, ts: it.ts))
        if !it.extra.isEmpty {
            cur!.messages.append(Message(role: .assistant, text: it.extra, ts: it.ts))
        }
        last = it.ts
        cur!.updated = it.ts
    }
    if let done = cur { convs.append(done) }
    return convs.map(finishConv)
}

// MARK: - Universal snapshot

private let userRoleRegex = try! NSRegularExpression(pattern: "user|human", options: [.caseInsensitive])
private let systemRoleRegex = try! NSRegularExpression(pattern: "system", options: [.caseInsensitive])
private let toolRoleRegex = try! NSRegularExpression(pattern: "tool", options: [.caseInsensitive])

/// Constellate snapshot / universal format:
/// { app?, conversations:[{ id?, title, provider?, model?, created, updated?, messages:[{role,text,ts?}] }] }
public func parseUniversal(_ json: Any) -> [Conversation] {
    let arr = asArray(json) ?? asArray(asDict(json)?["conversations"]) ?? []
    var convs: [Conversation] = []
    for item in arr {
        guard let c = asDict(item), let msgArr = asArray(c["messages"]) else { continue }
        let provider = (asString(c["provider"]).flatMap { $0.isEmpty ? nil : $0 } ?? "other").lowercased()
        let id: String
        if jsTruthy(c["id"]) {
            let idStr = concatOperand(c["id"])
            id = idStr.contains(":") ? idStr : provider + ":" + idStr
        } else {
            let createdPart: String
            if let cv = c["created"], jsTruthy(cv) { createdPart = concatOperand(cv) } else { createdPart = "" }
            id = provider + ":" + hashId((asString(c["title"]) ?? "") + createdPart)
        }
        let messages = msgArr.compactMap { mAny -> Message? in
            guard let m = asDict(mAny) else { return nil }
            let roleStr = asString(m["role"]) ?? ""
            let role: Role = regexMatches(userRoleRegex, roleStr) ? .user
                : regexMatches(systemRoleRegex, roleStr) ? .system
                : regexMatches(toolRoleRegex, roleStr) ? .tool
                : .assistant
            let rawText = m["text"] ?? m["content"]
            let text: String
            if let s = rawText as? String { text = s }
            else if let n = rawText as? NSNumber { text = jsNumberString(n.doubleValue) }
            else if rawText == nil || rawText is NSNull { text = "" }
            else { text = "[object Object]" }
            let ts = toMs(firstNonNil(m["ts"], m["created"], m["time"]))
            return Message(role: role, text: text, ts: ts)
        }
        convs.append(finishConv(Conversation(
            id: id,
            provider: provider,
            title: asString(c["title"]) ?? "",
            model: asString(c["model"]) ?? "",
            created: toMs(c["created"]),
            updated: toMs(c["updated"]),
            messages: messages
        )))
    }
    return convs
}

private func firstNonNil(_ values: Any?...) -> Any? {
    for v in values where v != nil && !(v is NSNull) { return v }
    return nil
}

// MARK: - Markdown

private let frontmatterRegex = try! NSRegularExpression(pattern: "^---\\n([\\s\\S]*?)\\n---\\n?")
private let fmLineRegex = try! NSRegularExpression(pattern: "^(\\w[\\w ]*):\\s*(.+)$")
private let h1Regex = try! NSRegularExpression(pattern: "^#\\s+(.+)$", options: [.anchorsMatchLines])
private let roleSplitterRegex = try! NSRegularExpression(
    pattern: "^(?:#{1,4}\\s*|\\*\\*)(user|you|human|prompt|assistant|ai|claude|chatgpt|gpt|gemini|model|response)\\b[:*\\s]*(?:\\*\\*)?\\s*$",
    options: [.caseInsensitive, .anchorsMatchLines])
private let userishRegex = try! NSRegularExpression(pattern: "user|you|human|prompt", options: [.caseInsensitive])
private let mdExtRegex = try! NSRegularExpression(pattern: "\\.(md|txt)$", options: [.caseInsensitive])
private let sepRunRegex = try! NSRegularExpression(pattern: "[_-]+")

/// Markdown: optional frontmatter; body split on role headings if present.
public func parseMarkdown(name: String, text: String) -> [Conversation] {
    var title = jsTrim(regexReplace(sepRunRegex, regexReplace(mdExtRegex, name, with: ""), with: " "))
    var provider = "markdown"
    var model = ""
    var created: Double = 0
    var body = text

    let ns = text as NSString
    if let fm = frontmatterRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
       fm.range.location == 0 {
        body = ns.substring(from: fm.range.length)
        let block = ns.substring(with: fm.range(at: 1))
        for line in block.components(separatedBy: "\n") {
            let lns = line as NSString
            guard let m = fmLineRegex.firstMatch(in: line, range: NSRange(location: 0, length: lns.length)) else { continue }
            let k = lns.substring(with: m.range(at: 1)).lowercased()
            var v = jsTrim(lns.substring(with: m.range(at: 2)))
            // strip one leading and trailing quote, like the reference's replace
            if v.hasPrefix("\"") || v.hasPrefix("'") { v.removeFirst() }
            if v.hasSuffix("\"") || v.hasSuffix("'") { v.removeLast() }
            switch k {
            case "title": title = v
            case "provider", "source": provider = v.lowercased()
            case "model": model = v
            case "date", "created", "create_time": created = toMs(v)
            default: break
            }
        }
    }

    // Native extension: files without a frontmatter provider get a
    // conservative content-signature sniff (see Detection.swift)
    if provider == "markdown", let detected = detectProvider(filename: name, body: body) {
        provider = detected
    }

    let bodyNS = body as NSString
    if let h1 = h1Regex.firstMatch(in: body, range: NSRange(location: 0, length: bodyNS.length)),
       jsLength(title) < 4 {
        title = jsTrim(bodyNS.substring(with: h1.range(at: 1)))
    }

    var msgs: [Message] = []
    var last = 0
    var lastRole: Role? = nil
    roleSplitterRegex.enumerateMatches(in: body, range: NSRange(location: 0, length: bodyNS.length)) { match, _, _ in
        guard let match else { return }
        let chunk = jsTrim(bodyNS.substring(with: NSRange(location: last, length: match.range.location - last)))
        if !chunk.isEmpty, let role = lastRole {
            msgs.append(Message(role: role, text: chunk, ts: created))
        }
        let token = bodyNS.substring(with: match.range(at: 1))
        lastRole = regexMatches(userishRegex, token) ? .user : .assistant
        last = match.range.location + match.range.length
    }
    let tail = jsTrim(bodyNS.substring(from: last))
    if !tail.isEmpty, let role = lastRole {
        msgs.append(Message(role: role, text: tail, ts: created))
    }
    if msgs.isEmpty && !jsTrim(body).isEmpty {
        msgs.append(Message(role: .user, text: jsTrim(body), ts: created))
    }
    return [finishConv(Conversation(
        id: provider + ":" + hashId(title + jsNumberString(created) + String(jsLength(body))),
        provider: provider,
        title: title,
        model: model,
        created: created,
        updated: created,
        messages: msgs
    ))]
}

// MARK: - File router

public struct ParseResult {
    public let convs: [Conversation]
    public let kind: String
}

/// Route a single file (already unzipped) to the right parser — port of `parseFile`.
public func parseFile(name: String, content: String) -> ParseResult {
    let baseName = name.components(separatedBy: "/").last ?? name
    let base = baseName.lowercased()
    if base.hasSuffix(".md") || base.hasSuffix(".txt") {
        return ParseResult(convs: parseMarkdown(name: baseName, text: content), kind: "markdown")
    }
    if base.hasSuffix(".jsonl") {
        var convs: [Conversation] = []
        for line in content.components(separatedBy: "\n") {
            let t = jsTrim(line)
            if t.isEmpty { continue }
            if let data = t.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                convs.append(contentsOf: parseUniversal([obj]))
            }
        }
        return ParseResult(convs: convs, kind: "jsonl")
    }
    guard base.hasSuffix(".json") else { return ParseResult(convs: [], kind: "skip") }
    guard let data = content.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
        return ParseResult(convs: [], kind: "bad-json")
    }
    // sniff the shape
    let first = asArray(json)?.first.flatMap(asDict)
    if let first {
        if first["mapping"] != nil { return ParseResult(convs: parseChatGPT(json), kind: "chatgpt") }
        if first["chat_messages"] != nil { return ParseResult(convs: parseClaude(json), kind: "claude") }
        if let header = asString(first["header"]), regexMatches(geminiHeaderRegex, header) {
            return ParseResult(convs: parseGeminiTakeout(json), kind: "gemini")
        }
        if asArray(first["messages"]) != nil { return ParseResult(convs: parseUniversal(json), kind: "universal") }
    }
    if let dict = asDict(json), let conversations = asArray(dict["conversations"]) {
        let f2 = conversations.first.flatMap(asDict)
        if let f2, f2["mapping"] != nil { return ParseResult(convs: parseChatGPT(conversations), kind: "chatgpt") }
        if let f2, f2["chat_messages"] != nil { return ParseResult(convs: parseClaude(conversations), kind: "claude") }
        return ParseResult(convs: parseUniversal(json), kind: "universal")
    }
    return ParseResult(convs: [], kind: "unknown")
}

private let parseWantExtRegex = try! NSRegularExpression(pattern: "\\.(json|jsonl|md|txt)$", options: [.caseInsensitive])
private let parseWantJunkRegex = try! NSRegularExpression(pattern: "__MACOSX|\\.DS_Store")
private let parseWantMetaRegex = try! NSRegularExpression(
    pattern: "(^|/)(user|message_feedback|shared_conversations|model_comparisons|chat\\.html|users|projects|memories)\\.json$",
    options: [.caseInsensitive])

/// Port of PARSE_WANT — which zip entries are worth inflating.
public func parseWant(_ name: String) -> Bool {
    regexMatches(parseWantExtRegex, name)
        && !regexMatches(parseWantJunkRegex, name)
        && !regexMatches(parseWantMetaRegex, name)
}
