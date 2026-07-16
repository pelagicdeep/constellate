import Foundation
import CoreSpotlight
import ConstellateCore

/// System Spotlight integration: every conversation becomes a searchable item
/// (⌘Space finds it by title or opening question and deep-links back into the
/// app). Reindexing is hash-gated so unchanged archives cost one kv read; the
/// SPM dev harness has no bundle identifier, so indexing quietly skips there.
enum SpotlightIndexer {
    static let domain = "conversations"
    private static let stateKey = "spotlightState"

    static var available: Bool {
        Bundle.main.bundleIdentifier != nil && CSSearchableIndex.isIndexingAvailable()
    }

    /// Index all conversations if the corpus changed since the last pass.
    static func reindexIfNeeded(convs: [Conversation], store: ConversationStore?) {
        guard available else { return }
        let state = hashId(convs.map { $0.id + "\u{1}" + String($0.updated) + "\u{1}" + $0.title }
            .joined(separator: "\u{2}"))
        if let prior = store?.kvGet(stateKey), String(decoding: prior, as: UTF8.self) == state {
            return
        }
        let items = convs.map { c -> CSSearchableItem in
            let attrs = CSSearchableItemAttributeSet(contentType: .text)
            attrs.title = c.title.isEmpty ? "(untitled conversation)" : c.title
            let opening = c.messages.first { $0.role == .user }.flatMap { cleanUserUnit($0.text) }
            attrs.contentDescription = opening.map { String($0.prefix(260)) }
                ?? "\(c.provider) conversation, \(c.msgCount) messages"
            attrs.keywords = [c.provider, "constellate"] + (c.model.isEmpty ? [] : [c.model])
            if c.created > 0 {
                attrs.contentCreationDate = Date(timeIntervalSince1970: c.created / 1000)
            }
            let item = CSSearchableItem(uniqueIdentifier: c.id, domainIdentifier: domain,
                                        attributeSet: attrs)
            item.expirationDate = .distantFuture
            return item
        }
        let index = CSSearchableIndex.default()
        index.deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in
            index.indexSearchableItems(items) { error in
                if let error {
                    RenderLog.error("spotlight: indexing failed: \(error.localizedDescription)")
                } else {
                    store?.kvSet(stateKey, Data(state.utf8))
                    RenderLog.probe("spotlight: indexed \(items.count) conversations")
                }
            }
        }
    }

    static func deleteAll(store: ConversationStore?) {
        guard available else { return }
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in }
        store?.kvSet(stateKey, nil)
    }
}
