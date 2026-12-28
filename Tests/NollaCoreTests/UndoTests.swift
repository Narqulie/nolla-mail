import Foundation
import GRDB
import Testing
@testable import NollaCore

/// Undo puts every message of a conversation back where that message was.
@Suite struct UndoTests {
    private let db: MailDatabase
    private let service: MailService

    /// A received message, the user's reply, and an older message that was archived and has the label.
    init() async throws {
        db = try MailDatabase()
        service = MailService(server: StubServer.server(UUID().uuidString.lowercased()) { _, _ in nil }, database: db)
        try await db.pool.write { [db] db_ in
            func add(_ id: String, _ at: Int, roles: String, labels: String = "", read: Bool = true) throws {
                let json = """
                    {"kind":"message_patch","key":{"accountId":"a","messageId":"\(id)"},"reference":{"accountId":"a","conversationId":"t"},
                    "fields":{"receivedAtMs":\(at),"roles":[\(roles)],"labelIds":[\(labels)],"read":\(read)}}
                    """
                try db.apply([JSONDecoder().decode(ProviderChange.self, from: Data(json.utf8))], bodies: [], account: "a", in: db_)
            }
            try add("old", 1, roles: "", labels: "\"L\"")
            try add("reply", 2, roles: "\"sent\"")
            try add("new", 3, roles: "\"inbox\"", read: false)
        }
    }

    private struct State: Equatable { var id: String; var inbox, sent, trash, spam, read, starred, labelled: Bool; var snoozedUntil: Int64? }

    private func state() async throws -> [State] {
        let messages = try await db.messages(in: ThreadID(accountId: "a", threadId: "t"))
        let labelled = try await db.state(of: messages, label: .label(id: "L", present: true)).1
        return messages.map { State(id: $0.id, inbox: $0.inbox, sent: $0.sent, trash: $0.trash, spam: $0.spam, read: $0.read, starred: $0.starred, labelled: labelled.contains($0.pk), snoozedUntil: $0.snoozedUntil) }
    }

    private func all() async throws -> [Message] { try await db.messages(in: ThreadID(accountId: "a", threadId: "t")) }

    @Test(arguments: [Change.trash, .archive, .unarchive, .read(true), .read(false), .starred(true), .spam(true), .label(id: "L", present: true),
                      .label(id: "L", present: false), .snooze(untilMs: 9_999_999_999_999)])
    func undoRestoresEachMessage(change: Change) async throws {
        let before = try await state()
        let undo = try #require(try await service.perform(change, on: try await all()))
        #expect(try await state() != before)
        for step in undo { try await service.perform(step.change, on: step.messages) }
        #expect(try await state() == before)
    }

    /// Undo of what takes mail out of the trash and out of spam.
    @Test(arguments: [(Change.trash, Change.restore), (.spam(true), .spam(false))]) func undoPutsMailBackIntoTheTrashAndSpam(into: Change, out: Change) async throws {
        try await service.perform(into, on: try await all())
        let before = try await state()
        for step in try #require(try await service.perform(out, on: try await all())) { try await service.perform(step.change, on: step.messages) }
        #expect(try await state() == before)
    }

    /// The same, after the server has confirmed everything.
    @Test func undoOfTheTrashHoldsOnceTheServerHasTakenIt() async throws {
        let before = try await state()
        let undo = try #require(try await service.perform(.trash, on: try await all()))
        for step in undo { try await service.perform(step.change, on: step.messages) }
        while let operation = try await db.nextOperation(account: "a") { try await db.finish(operation, applied: operation.targets) }
        #expect(try await state() == before)
    }

    @Test func onlyMessagesThatNeedItAreChanged() async throws {
        try await service.perform(.read(true), on: try await all())
        #expect(try await db.nextOperation(account: "a")?.targets == ["new"])
        #expect(try await service.perform(.read(true), on: try await all()) == nil)
    }

    /// The server takes a label off all messages of a conversation at once.
    @Test func undoOfALabelGivesItBackToTheMessageThatHadIt() async throws {
        let undo = try #require(try await service.perform(.label(id: "L", present: true), on: try await all()))
        #expect(undo.map(\.change) == [.label(id: "L", present: false), .label(id: "L", present: true)])
        #expect(undo.last?.messages.map(\.id) == ["old"])
    }

    @Test func spamFromTheTrashIsOnlySpam() async throws {
        try await service.perform(.trash, on: try await all())
        try await service.perform(.spam(true), on: try await all())
        #expect(try await state().allSatisfy { $0.spam && !$0.trash })
    }

    @Test func aTrashedReplyIsNotInSent() async throws {
        try await service.perform(.trash, on: try await all())
        #expect(try await db.pool.read { try MailDatabase.threads($0, ListQuery(parts: ["a": .mailbox(.sent)]), limit: 9) }.isEmpty)
    }
}
