import Foundation
import Observation
import ConstellateCore
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The on-device intelligence layer: Apple's FoundationModels (macOS 26,
/// Apple Intelligence). Strictly offline — the model runs on this Mac and
/// this class never triggers a download. Everything degrades gracefully:
/// the availability reason is surfaced verbatim in the UI, and every caller
/// works (statistically or silently) without it. Compiled out entirely on
/// SDKs without the framework (CLT-only builds), same behavior.
@MainActor
@Observable
final class ArchiveAssistant {
    enum Availability: Equatable {
        case ready
        case unavailable(String)
    }
    private(set) var availability: Availability = .unavailable("Checking on-device model…")
    var isReady: Bool { availability == .ready }
    var unavailableReason: String? {
        if case .unavailable(let why) = availability { return why }
        return nil
    }

    init() {
        refreshAvailability()
    }

    func refreshAvailability() {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                availability = .ready
            case .unavailable(let reason):
                availability = .unavailable(Self.describe(reason))
            @unknown default:
                availability = .unavailable("The on-device model is unavailable.")
            }
        } else {
            availability = .unavailable("On-device intelligence needs macOS 26.")
        }
        #else
        availability = .unavailable("This build lacks the macOS 26 SDK — on-device intelligence is off.")
        #endif
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func describe(_ reason: SystemLanguageModel.Availability.UnavailableReason) -> String {
        switch reason {
        case .deviceNotEligible:
            return "This Mac can't run Apple Intelligence, so on-device answers, topic names and summaries are off."
        case .appleIntelligenceNotEnabled:
            return "Apple Intelligence is turned off. Enable it in System Settings → Apple Intelligence & Siri to get grounded answers, topic names, summaries and gap explanations — all on-device."
        case .modelNotReady:
            return "The on-device model is still getting ready — try again in a bit."
        @unknown default:
            return "The on-device model is unavailable."
        }
    }
    #endif

    enum AssistantError: Error { case unavailable }

    /// One-shot generation with fresh sessions — no cross-call context bleed,
    /// and a small window model never accumulates history it can overflow.
    private func generate(instructions: String, prompt: String) async throws -> String {
        #if canImport(FoundationModels)
        guard isReady else { throw AssistantError.unavailable }
        if #available(macOS 26.0, *) {
            let session = LanguageModelSession(instructions: instructions)
            let response = try await session.respond(to: prompt)
            return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        throw AssistantError.unavailable
        #else
        throw AssistantError.unavailable
        #endif
    }

    /// Grounded answer over numbered conversation excerpts, citing [n].
    func answer(question: String, context: String) async throws -> String {
        try await generate(
            instructions: """
            You answer the user's question using ONLY the numbered conversation \
            excerpts provided. Cite the excerpts you draw on inline as [1], [2]. \
            If the excerpts do not contain the answer, say exactly that in one \
            sentence — never invent or speculate. Be concise: at most four sentences.
            """,
            prompt: "Question: \(question)\n\nConversation excerpts:\n\(context)")
    }

    /// A 2–4 word human name for a topic community.
    func nameCluster(terms: [String], titles: [String]) async throws -> String {
        let raw = try await generate(
            instructions: """
            You name topic clusters from a personal chat archive. Reply with ONLY \
            a 2-4 word name in plain text — no quotes, no punctuation, no \
            explanation. The name must describe the shared topic.
            """,
            prompt: "Frequent terms: \(terms.joined(separator: ", "))\nConversation titles:\n"
                + titles.prefix(8).map { "- \($0)" }.joined(separator: "\n"))
        let cleaned = raw.components(separatedBy: "\n")[0]
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”.!,:; "))
        let words = cleaned.split(separator: " ")
        guard !cleaned.isEmpty, words.count <= 6, cleaned.count <= 48 else {
            throw AssistantError.unavailable    // malformed → caller keeps the term label
        }
        return cleaned
    }

    /// One-line summary of a conversation for the inspector.
    func summarize(title: String, opening: String, outcome: String) async throws -> String {
        try await generate(
            instructions: """
            Summarize a chat conversation in ONE sentence under 140 characters: \
            what the user wanted and how it resolved. Plain text, no quotes.
            """,
            prompt: "Title: \(title)\nUser asked: \(opening)\nFinal reply: \(outcome)")
    }

    /// One sentence naming the unmade connection between two topic
    /// communities, grounded in samples from each side.
    func explainGap(context: String) async throws -> String {
        try await generate(
            instructions: """
            Two clusters of a user's chats are semantically close but never \
            linked. In ONE sentence, grounded strictly in the samples given, name \
            the connection the user has not made between them. Never speculate \
            beyond the samples; no preamble.
            """,
            prompt: context)
    }
}
