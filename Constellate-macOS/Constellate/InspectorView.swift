import SwiftUI
import ConstellateCore

/// The trailing reading pane: full conversation with role-labeled messages,
/// provider/model badges, actions, and similar-conversation links.
struct InspectorView: View {
    @Bindable var model: AppModel
    let controller: GraphSceneController

    var body: some View {
        if let conv = model.conversation(model.selected) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16, pinnedViews: []) {
                        header(conv)
                            .id("top")
                        Divider()
                        messages(conv)
                        similar
                    }
                    .padding(16)
                }
                .onChange(of: model.selected) {
                    proxy.scrollTo("top", anchor: .top)
                }
            }
            .background(.regularMaterial)
        } else {
            ContentUnavailableView("No conversation selected",
                                   systemImage: "bubble.left.and.bubble.right",
                                   description: Text("Click a star in the map to read it here."))
        }
    }

    private func header(_ conv: Conversation) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(conv.title)
                .font(.title3.weight(.bold))
                .textSelection(.enabled)
            HStack(spacing: 6) {
                badge(conv.provider, tint: Color(nsColor: providerColor(conv.provider)))
                if !conv.model.isEmpty {
                    badge(conv.model, tint: .secondary)
                }
            }
            Text("\(fmtDate(conv.created)) · \(conv.msgCount) messages · \(conv.words) words")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let summary = model.summaryFor(model.selected) {
                Text(summary)
                    .font(.callout.italic())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            HStack(spacing: 7) {
                Button {
                    controller.focus(on: model.selected, zoom: true)
                } label: {
                    Label("Focus in graph", systemImage: "scope")
                }
                Button {
                    model.copyAsMarkdown(model.selected)
                } label: {
                    Label("Copy as Markdown", systemImage: "doc.on.doc")
                }
                Button {
                    Task { await model.hideConversations([model.selected]) }
                } label: {
                    Label("Hide", systemImage: "eye.slash")
                }
                .help("Hide from the map, search and stats — restorable from the Export menu")
                Button {
                    model.excludeConversationFromProfile(conv.id)
                } label: {
                    Label("Not me", systemImage: "person.crop.circle.badge.xmark")
                }
                .help("This conversation isn't me speaking (persona, friend's problem, pasted prompt) — permanently exclude it from the About-me profile")
            }
            .controlSize(.small)
        }
        .task(id: model.selected) {
            model.requestSummary(model.selected)
        }
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 5).fill(.quaternary))
            .foregroundStyle(tint)
    }

    private func messages(_ conv: Conversation) -> some View {
        // the web reader caps at 400 messages; Copy as Markdown gets everything
        ForEach(Array(conv.messages.prefix(400).enumerated()), id: \.offset) { _, message in
            VStack(alignment: .leading, spacing: 4) {
                Text(roleName(message.role))
                    .font(.caption2.weight(.semibold))
                    .kerning(0.4)
                    .textCase(.uppercase)
                    .foregroundStyle(message.role == .user ? Color.accentColor : Color.secondary)
                MessageBody(text: message.text)
            }
        }
    }

    private func roleName(_ role: Role) -> String {
        switch role {
        case .user: return "you"
        case .assistant: return "assistant"
        case .system: return "system"
        case .tool: return "tool"
        }
    }

    @ViewBuilder
    private var similar: some View {
        let sims = model.similarConversations(to: model.selected)
        if !sims.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                Text("Similar conversations")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(sims, id: \.index) { sim in
                    Button {
                        model.select(sim.index)
                        controller.focus(on: sim.index, zoom: true)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Text("\(Int((sim.score * 100).rounded()))%")
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                                .frame(width: 32, alignment: .leading)
                            Text(model.conversation(sim.index)?.title ?? "")
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

/// Message text with the same minimal markdown treatment as the web reader:
/// fenced blocks become monospaced panels, everything else stays literal.
struct MessageBody: View {
    let text: String

    /// Per-message character budget for rendering; see clampForDisplay. The
    /// beachball regression this guards against: selecting a conversation with
    /// a ~100 KB message froze the main thread 10s–2min in one CoreText pass.
    static let renderBudget = 12_000
    static let codeLineLimit = 2_000

    var body: some View {
        let clamped = Self.clamped(Self.split(text))
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(clamped.segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .prose(let s):
                    Text(s)
                        .font(.system(.callout, design: .serif))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                case .code(let s):
                    ScrollView(.horizontal) {
                        Text(s)
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(9)
                    }
                    .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.25)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator, lineWidth: 1))
                }
            }
            if clamped.dropped > 0 {
                Text("… \(clamped.dropped.formatted()) more characters not shown — Copy as Markdown includes the full message")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    static func clamped(_ segments: [Segment]) -> (segments: [Segment], dropped: Int) {
        var out: [Segment] = []
        var budget = renderBudget
        var dropped = 0
        for segment in segments {
            switch segment {
            case .prose(let s):
                guard budget > 0 else { dropped += s.count; continue }
                let r = clampForDisplay(s, maxLength: budget)
                dropped += r.dropped
                budget -= r.text.count
                if !r.text.isEmpty { out.append(.prose(r.text)) }
            case .code(let s):
                guard budget > 0 else { dropped += s.count; continue }
                let r = clampForDisplay(s, maxLength: budget, maxLineLength: Self.codeLineLimit)
                dropped += r.dropped
                budget -= r.text.count
                if !r.text.isEmpty { out.append(.code(r.text)) }
            }
        }
        return (out, dropped)
    }

    enum Segment {
        case prose(String)
        case code(String)
    }

    /// Split on ``` fences, tolerating an unterminated final fence.
    static func split(_ text: String) -> [Segment] {
        var segments: [Segment] = []
        var rest = Substring(text)
        while let open = rest.range(of: "```") {
            let before = rest[..<open.lowerBound]
            if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                segments.append(.prose(String(before)))
            }
            var body = rest[open.upperBound...]
            // drop the info string (```swift\n)
            if let newline = body.firstIndex(of: "\n"), body[..<newline].allSatisfy({ !$0.isWhitespace }) {
                body = body[body.index(after: newline)...]
            }
            if let close = body.range(of: "```") {
                segments.append(.code(String(body[..<close.lowerBound]).trimmingCharacters(in: .newlines)))
                rest = body[close.upperBound...]
            } else {
                segments.append(.code(String(body).trimmingCharacters(in: .newlines)))
                rest = Substring("")
            }
        }
        if !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            segments.append(.prose(String(rest)))
        }
        return segments
    }
}
