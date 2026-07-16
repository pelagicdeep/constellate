import SwiftUI
import ConstellateCore

/// Floating results panel for the blended search: ranked rows with title,
/// provider, date, highlighted snippet and per-engine scores. Clicking a row
/// opens the conversation in the inspector and focuses it in the graph; the
/// whole result set stays highlighted out there as before.
struct SearchPanelView: View {
    @Bindable var model: AppModel
    let controller: GraphSceneController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if model.isAsking || model.askAnswer != nil {
                answerCard
                Divider()
            }
            if model.searchResults.isEmpty {
                Text("No matches — try fewer words, a \"quoted phrase\", or a concept (results ranked by meaning too).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.searchResults, id: \.index) { r in
                            resultRow(r)
                        }
                    }
                    .padding(6)
                }
            }
        }
        .frame(width: 390)
        .frame(maxHeight: 470)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("\(model.searchResults.count) result\(model.searchResults.count == 1 ? "" : "s")")
                .font(.caption.weight(.semibold))
            if let ms = model.searchLatencyMS {
                Text(String(format: "%.1f ms", ms))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if !model.searchResults.isEmpty {
                if model.assistant.isReady {
                    Button {
                        model.ask()
                    } label: {
                        Label("Ask", systemImage: "sparkles")
                    }
                    .font(.caption)
                    .controlSize(.small)
                    .disabled(model.isAsking)
                    .help("Answer this question from the retrieved conversations, on-device, with citations")
                }
                Button("Context pack…") {
                    model.presentPack(members: model.searchResults.map(\.index),
                                      label: model.filters.search)
                }
                .font(.caption)
                .controlSize(.small)
                .help("Compress these results into a markdown primer for a fresh LLM chat")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    /// Grounded on-device answer with clickable citations.
    private var answerCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.isAsking {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Answering from your archive…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let answer = model.askAnswer {
                Text(answer)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if !model.askCitations.isEmpty {
                    FlowLayout(spacing: 5) {
                        ForEach(model.askCitations, id: \.self) { i in
                            Button {
                                model.select(i)
                                controller.focus(on: i, zoom: true)
                            } label: {
                                Text((model.conversation(i)?.title ?? "").prefix(30))
                                    .font(.caption2)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(.quaternary))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Text("On-device answer, grounded only in the cited conversations.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
    }

    @ViewBuilder
    private func resultRow(_ r: SearchRanked) -> some View {
        if let c = model.conversation(r.index) {
        Button {
            model.select(r.index)
            controller.focus(on: r.index, zoom: true)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(c.title.isEmpty ? "(untitled)" : c.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color(nsColor: model.effectiveProviderColor(c.provider)))
                        .frame(width: 7, height: 7)
                    Text(c.provider)
                    Text(fmtDate(c.created))
                    if r.matchCount > 1 {
                        Text("\(r.matchCount) msgs")
                    }
                    Spacer()
                    scoreBadges(r)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                if let snippet = r.snippet, !snippet.isEmpty {
                    Text(highlightedSnippet(snippet))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(model.selected == r.index ? Color.accentColor.opacity(0.18) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        }
    }

    /// Which engine surfaced this row: exact text match, meaning, or both.
    @ViewBuilder
    private func scoreBadges(_ r: SearchRanked) -> some View {
        if r.lexNorm > 0 {
            badge("match", .green)
        }
        if r.semantic >= 0.2 {
            badge("meaning \(Int((r.semantic * 100).rounded()))%", .blue)
        }
    }

    private func badge(_ text: String, _ tint: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(tint.opacity(0.18)))
            .foregroundStyle(tint)
    }
}

/// FTS snippets arrive with matched terms wrapped in \u{1}…\u{2}; render the
/// matches bold in the accent color.
func highlightedSnippet(_ s: String) -> AttributedString {
    var out = AttributedString()
    var run = ""
    var inMatch = false
    func flush() {
        guard !run.isEmpty else { return }
        var part = AttributedString(run)
        if inMatch {
            part.font = .caption.bold()
            part.foregroundColor = .accentColor
        }
        out += part
        run = ""
    }
    for ch in s {
        if ch == "\u{1}" { flush(); inMatch = true }
        else if ch == "\u{2}" { flush(); inMatch = false }
        else { run.append(ch) }
    }
    flush()
    return out
}
