import CoreSpotlight
import GRDB
import NollaCore
import SwiftUI
import UniformTypeIdentifiers

/// Puts mail into the system's search. It stays on this device, and goes when the user signs out.
final class Spotlight: NSObject {
    private let database: MailDatabase
    // Mail that comes while the iPhone is locked is added too, which a stricter class would not allow.
    private static let index = CSSearchableIndex(name: "mail", protectionClass: .completeUntilFirstUserAuthentication)
    private var task: Task<Void, Never>?

    /// Nil where there is no index, such as for `swift run`.
    init?(_ database: MailDatabase) {
        guard Bundle.main.bundleIdentifier != nil, CSSearchableIndex.isIndexingAvailable() else { return nil }
        self.database = database
        super.init()
        Self.index.indexDelegate = self
        task = Task(priority: .utility) {
            while !Task.isCancelled {
                do {
                    for try await _ in database.spotlightMark().values(in: database.pool) {
                        while let batch = try await database.spotlightBatch() {
                            try Task.checkCancellation()
                            try await Self.index.indexSearchableItems(batch.mail.map(Self.item))
                            if !batch.gone.isEmpty { try await Self.index.deleteSearchableItems(withIdentifiers: batch.gone) }
                            try await database.spotlightDone(batch)
                            // Leaves room for the sync, and for the person reading.
                            try await Task.sleep(for: .milliseconds(100))
                        }
                    }
                } catch {}
                // The index did not take it. The queue still has it.
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func stop() async {
        task?.cancel()
        await task?.value
    }

    static func erase() async throws {
        guard Bundle.main.bundleIdentifier != nil, CSSearchableIndex.isIndexingAvailable() else { return }
        for _ in 0..<3 {
            do { return try await index.deleteAllSearchableItems() } catch { try? await Task.sleep(for: .milliseconds(500)) }
        }
        try await index.deleteAllSearchableItems()
    }

    /// Accounts that are gone. Their messages are in the queue too, which can take minutes.
    static func forget(_ accounts: Set<String>) {
        guard Bundle.main.bundleIdentifier != nil, CSSearchableIndex.isIndexingAvailable() else { return }
        Task { try? await index.deleteSearchableItems(withDomainIdentifiers: Array(accounts)) }
    }

    static func item(_ message: Message) -> CSSearchableItem {
        let about = CSSearchableItemAttributeSet(contentType: .emailMessage), sender = Address(message.sender)
        about.title = message.subject.isEmpty ? "(no subject)" : message.subject
        about.contentDescription = "\(sender.display)\n\(HTML.plainText(message.preview))"
        about.authorNames = [sender.display]
        about.authorEmailAddresses = [sender.email]
        about.recipientNames = message.recipients.map { Address($0).display }
        about.contentCreationDate = message.date
        let item = CSSearchableItem(uniqueIdentifier: MailDatabase.spotlightId(message.id, account: message.accountId), domainIdentifier: message.accountId, attributeSet: about)
        // Without this the system drops it after a month.
        item.expirationDate = .distantFuture
        return item
    }
}

/// The system has lost what it had.
extension Spotlight: CSSearchableIndexDelegate {
    nonisolated func searchableIndex(_ index: CSSearchableIndex, reindexAllSearchableItemsWithAcknowledgementHandler done: @escaping () -> Void) { again(nil, done) }
    nonisolated func searchableIndex(_ index: CSSearchableIndex, reindexSearchableItemsWithIdentifiers ids: [String], acknowledgementHandler done: @escaping () -> Void) { again(ids, done) }
    private nonisolated func again(_ ids: [String]?, _ done: @escaping () -> Void) {
        let database = database
        nonisolated(unsafe) let done = done
        Task {
            try? await database.spotlightAgain(ids)
            done()
        }
    }
}

/// Opens what was chosen in the system's search, or searches here for the same words.
struct SpotlightAnswers: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String { AppModel.shared.open(spotlight: id) }
            }
            .onContinueUserActivity(CSQueryContinuationActionType) { activity in
                if let text = activity.userInfo?[CSSearchQueryString] as? String { AppModel.shared.pendingSearch = text }
            }
    }
}
