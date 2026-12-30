import Foundation
import GRDB
import Testing
@testable import NollaCore

/// What the calls around the engine do when the server cannot, or will not, answer.
@Suite struct ServiceTests {
    private let db: MailDatabase
    private let host = UUID().uuidString.lowercased()

    init() async throws {
        db = try MailDatabase()
        try await db.setAccounts([Account(id: "a", email: "a", provider: "google", disconnected: false)])
    }

    private func service(_ answer: @escaping StubServer.Answer) async throws -> MailService {
        let service = MailService(server: StubServer.server(host, answer), database: db)
        try await service.startOffline()
        await service.stop()
        return service
    }

    private static let reconnect = #"{"error":"Authorization required.","errorCode":"NO_REFRESH_TOKEN","isKnownError":true}"#

    /// On 28 December an inbox stayed without its tabs, most likely after Gmail had refused one of these.
    @Test(arguments: [(429, "{}", true), (401, "{}", true), (401, reconnect, false), (404, "<html>", false),
                      (400, #"{"error":"Not for this account.","isKnownError":true}"#, false)])
    func settingsThatFailAreReportedAfterAllWereTried(status: Int, body: String, reported: Bool) async throws {
        let service = try await service { _, path in
            path.hasSuffix("settings") ? (status, body) : path.hasSuffix("labels") ? (200, #"{"labels":[{"id":"L","name":"Bills"}]}"#)
                : path.hasSuffix("signature") ? (200, "{}") : path.hasSuffix("send-as") ? (200, #"{"addresses":[]}"#) : (404, "{}")
        }
        if reported { await #expect(throws: MailError.self) { try await service.refreshSettings() } } else { try await service.refreshSettings() }
        #expect(try await db.pool.read { try String.fetchOne($0, sql: "SELECT labels FROM account") }?.contains("Bills") == true)
        #expect(try await db.identity(account: "a") != nil)
        // The app tries the start again. Whether the session has ended is not for this call to say.
        await #expect { try await service.refreshSettings(); throw MailError.unsupported } throws: { if case MailError.signedOut = $0 { false } else { true } }
    }

    /// The calendar of the organiser knows only the address that was invited.
    @Test(arguments: [("alias", "alias"), ("other", "main")]) func anInvitationIsAnsweredFromTheInvitedAddress(invited: String, answers: String) async throws {
        let calendar = "BEGIN:VCALENDAR\nMETHOD:REQUEST\nBEGIN:VEVENT\nUID:u\nORGANIZER:mailto:\(at("o"))\nATTENDEE:mailto:\(at(invited).uppercased())\nEND:VEVENT\nEND:VCALENDAR"
        let service = try await service { _, path in (200, path.hasSuffix("send") ? "{}" : calendar) }
        try await db.setIdentity(Identity(addresses: [SendAs(email: at("alias"), isDefault: false)], signature: "", signatures: []), account: "a")
        try await db.pool.write { [db] in
            _ = try db.apply([JSONDecoder().decode(ProviderChange.self, from: Data(#"{"kind":"message_patch","key":{"accountId":"a","messageId":"m"},"reference":{"conversationId":"t"},"fields":{}}"#.utf8))],
                             bodies: [], account: "a", in: $0)
        }
        let message = try #require(try await db.messages(in: ThreadID(accountId: "a", threadId: "t")).first)
        let invitation = try JSONDecoder().decode(Invitation.self, from: Data(#"{"title":"T","organizer":"\#(at("o"))","recurring":false,"allDay":false}"#.utf8))
        let file = Attachment(attachmentId: "1", filename: "i.ics", mimeType: "text/calendar", size: 1, inline: false)
        try await service.answer(.accepted, to: invitation, file: file, in: message, as: at("main"))
        let sent = try #require(StubServer.sent(host, to: "POST send").first)
        #expect(sent["from"].string?.lowercased() == (invited == answers ? at(answers) : nil))
        #expect(sent["messageHtml"].string?.lowercased().contains(at(answers)) == true)
    }

    @Test(arguments: ["not_found", "throttled"]) func aMessageTheServerDoesNotGiveIsAnError(reason: String) async throws {
        let service = try await service { _, _ in (200, #"{"changes":[],"bodies":[],"unresolved":[{"key":{"accountId":"a","messageId":"m"},"reason":"\#(reason)"}]}"#) }
        try await db.pool.write { [db] in
            _ = try db.apply([JSONDecoder().decode(ProviderChange.self, from: Data(#"{"kind":"message_patch","key":{"accountId":"a","messageId":"m"},"reference":{"conversationId":"t"},"fields":{}}"#.utf8))],
                             bodies: [], account: "a", in: $0)
        }
        let message = try #require(try await db.messages(in: ThreadID(accountId: "a", threadId: "t")).first)
        await #expect { try await service.loadBody(message) } throws: { $0.localizedDescription.contains("no longer in the mailbox") == (reason == "not_found") }
    }

    @Test(arguments: [2, 14]) func aSearchSaysWhetherThereCanBeMore(found: Int) async throws {
        let threads = (0..<found).map { #"{"messages":[{"id":"\#($0)"}]}"# }.joined(separator: ",")
        let service = try await service { _, path in path.hasSuffix("hydration") ? (200, #"{"changes":[],"bodies":[],"unresolved":[]}"#) : (200, #"{"threads":[\#(threads)]}"#) }
        let result = await service.search(["a": SearchQuery("x")], accounts: [Account(id: "a", email: "a", provider: "google", disconnected: false)])
        #expect(result.complete && result.full == (found == 14))
    }

    @Test(arguments: [200, 404, 503]) func snippetsStayWhenTheServerDoesNotGiveThem(status: Int) async throws {
        try await db.setIdentity(Identity(addresses: [], signature: "", signatures: [], snippets: [Snippet(id: "1", shortcut: "old", content: "x")]), account: "a")
        let service = try await service { _, path in
            path.hasSuffix("snippets") ? (status, #"{"snippets":[{"id":"2","shortcut":"new","content":"y","updatedAt":"2026-12-30T00:00:00.000Z"}]}"#) : (200, #"{"addresses":[],"signatures":[]}"#)
        }
        _ = try await service.refreshIdentity(account: "a")
        #expect(try await db.identity(account: "a")?.snippets?.map(\.shortcut) == [status == 200 ? "new" : "old"])
    }

    /// The list says above that this mailbox is away. That is no reason to call every search incomplete.
    @Test func aDisconnectedMailboxDoesNotMakeASearchFallShort() async throws {
        let accounts = ["a", "b"].map { Account(id: $0, email: $0, provider: "google", disconnected: $0 == "b") }
        try await db.setAccounts(accounts)
        let service = try await service { _, _ in StubServer.account == "b" ? (401, Self.reconnect) : (200, #"{"threads":[]}"#) }
        #expect(await service.search(["a": SearchQuery("x"), "b": SearchQuery("x")], accounts: accounts).complete)
    }

    /// Outlook's search on the server knows no people. Mail on this device is then all there is.
    @Test func aSearchThatOutlookCannotRunIsNotCalledComplete() async throws {
        let accounts = [Account(id: "a", email: "a", provider: "microsoft", disconnected: false)]
        #expect(await !(try service { _, _ in (200, "{}") }).search(["a": SearchQuery("to:me")], accounts: accounts).complete)
    }

    @Test(arguments: [200, 429]) func aSearchSaysWhetherTheServerTookPart(status: Int) async throws {
        let accounts = [Account(id: "a", email: "a", provider: "google", disconnected: false)]
        let result = try await service { _, _ in (status, status == 200 ? #"{"threads":[]}"# : "{}") }.search(["a": SearchQuery("x")], accounts: accounts)
        #expect(result.complete == (status == 200))
    }
}
