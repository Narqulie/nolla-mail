import Foundation
import GRDB
import Testing
@testable import Nolla
@testable import NollaCore

/// Runs against Inbox Zero's own development stack with its made-up mailbox (see docs/development.md):
///
///     NOLLA_TEST_SERVER=http://localhost:3017 swift test --filter LocalStack
///
/// It sends, archives and deletes mail, so it refuses any server that is not on this Mac.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["NOLLA_TEST_SERVER"] != nil))
struct LocalStackTests {
    let base: URL

    init() throws {
        base = URL(string: ProcessInfo.processInfo.environment["NOLLA_TEST_SERVER"]!)!
        try #require(base.host == "localhost")
    }

    @Test(.timeLimit(.minutes(10))) func signInSyncChangeAndSend() async throws {
        let cookie = try await signIn()
        if let file = ProcessInfo.processInfo.environment["NOLLA_TEST_COOKIE_FILE"] {
            try cookie.write(toFile: file, atomically: true, encoding: .utf8)
        }
        let service = MailService(server: Server(baseURL: base, cookie: cookie), database: try MailDatabase())
        let failures = Task {
            var found: [String] = []
            for await event in service.events { if case .operationFailed(_, let message) = event { found.append(message) } }
            return found
        }
        try await service.start()
        let db = service.database
        let account = try #require(try await db.pool.read { try String.fetchOne($0, sql: "SELECT id FROM account") })

        // At 20 messages a minute, and every run leaves some more in the mailbox.
        try await eventually("the first listing ends", seconds: 400) {
            try await db.pool.read { try Bool.fetchOne($0, sql: "SELECT scanned FROM stream") } == true
        }
        let inbox = try await threads(db, account, .mailbox(.inbox))
        #expect(!inbox.isEmpty)
        #expect(try await db.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM body") }! > 0)
        #expect(try await db.pool.read { try String.fetchOne($0, sql: "SELECT splits FROM account") } != "[]")

        // Changes reach the server: a second, empty copy sees them.
        let target = try #require(inbox.first)
        try await service.perform(.starred(true), on: target.messages)
        try await service.perform(.archive, on: target.messages)
        try await eventually("the changes are sent") { try await db.nextOperation(account: account) == nil }
        let check = Engine(account: account, server: Server(baseURL: base, cookie: cookie), database: db) { _ in }
        try await check.completeThread(target.id.threadId)
        let fresh: MembershipResult = try await Server(baseURL: base, cookie: cookie).mail("conversation-membership", account: account, [
            "session": ["accountId": account, "generation": "x"], "resolutionId": "r", "page": NSNull(), "pageSize": 50,
            "conversation": ["accountId": account, "conversationId": target.id.threadId],
        ])
        for change in fresh.page?.changes ?? [] {
            guard case .message(_, _, let fields) = change else { continue }
            #expect(fields.starred == true)
            #expect(fields.roles?.contains("inbox") == false)
        }
        try await service.perform(.unarchive, on: target.messages)
        try await service.perform(.starred(false), on: target.messages)

        // A draft with an attachment goes out from the mailbox draft.
        let subject = "Nolla test \(UUID().uuidString.prefix(8))"
        var mail = OutgoingMail(from: nil, to: ["developer@example.com"], cc: [], bcc: [], subject: subject, html: "<p>Hei</p>",
                                quotedHtml: "", replyToMessageId: nil, replyToThreadId: nil, providerDraftId: nil,
                                sessionId: UUID().uuidString, draftMessageIds: [])
        let draft = try await service.saveDraft(mail, id: nil, account: account)
        try await service.attach(Data("tiedosto".utf8), filename: "muistio + liite.txt", mimeType: "text/plain", draft: draft.draftId, account: account)
        // One attached by mistake is taken out again.
        let wrong = try await service.attach(Data("x".utf8), filename: "väärä.txt", mimeType: "text/plain", draft: draft.draftId, account: account)
        #expect(try await service.draftFiles(draft.draftId, account: account).attachments.last.map { $0.id == wrong.attachmentId && $0.size == 1 } == true)
        let after = try await service.removeFile(#require(wrong.attachmentId), draft: draft.draftId, account: account), left = try await service.draftFiles(draft.draftId, account: account)
        #expect(left.attachments.map(\.size) == [8])
        // Nolla knows an open draft by its messages.
        #expect(wrong.messageId != nil && after.messageId != nil && after.messageId == left.messageId)
        mail.providerDraftId = draft.draftId
        mail.draftMessageIds = [draft.messageId].compactMap { $0 }
        _ = try await service.send(mail, account: account)
        try await eventually("the message is in Sent", seconds: 60) {
            try await threads(db, account, .all([.mailbox(.sent), .subject(subject)])).count == 1
        }
        let sent = try #require(try await threads(db, account, .subject(subject)).first?.messages.first { $0.sent })
        try await service.loadBody(sent)
        let files = try #require(try await db.pool.read { try MailDatabase.body($0, pk: sent.pk) }?.attachments), file = try #require(files.first)
        #expect(files.count == 1)
        #expect(file.filename == "muistio + liite.txt")
        #expect(try await service.attachment(file, of: sent) == Data("tiedosto".utf8))

        // Snoozing, labelling and reading reach the server without a refusal.
        let label = try #require(try await db.pool.read { db -> String? in
            let json = try String.fetchOne(db, sql: "SELECT labels FROM account") ?? "[]"
            return try MailDatabase.decode(json, as: [MailLabel].self).first(where: \.isUserLabel)?.id
        })
        let other = try #require(inbox.dropFirst().first)
        try await service.perform(.read(true), on: other.messages)
        try await service.perform(.label(id: label, present: true), on: other.messages)
        try await service.perform(.snooze(untilMs: MailDatabase.nowMs + 3_600_000), on: other.messages.filter(\.inbox))
        try await eventually("the changes are sent") { try await db.nextOperation(account: account) == nil }
        #expect(try await threads(db, account, .mailbox(.snoozed)).map(\.id) == [other.id])
        #expect(try await threads(db, account, .label(label)).contains { $0.id == other.id })
        try await service.perform(.unarchive, on: other.messages.filter(\.inbox))

        try await checkFiles(service, account: account)

        // A large file goes up in chunks and keeps the small one that was there. Discarding removes the draft.
        mail.subject = "Large \(UUID().uuidString.prefix(8))"
        mail.sessionId = UUID().uuidString
        let large = try await service.saveDraft(mail, id: nil, account: account)
        try await service.attach(Data("pieni".utf8), filename: "pieni.txt", mimeType: "text/plain", draft: large.draftId, account: account)
        let added = try await service.attach(Data(repeating: 7, count: 5_000_000), filename: "iso.bin", mimeType: "application/octet-stream",
                                             draft: large.draftId, account: account)
        let now = try await service.draftFiles(large.draftId, account: account)
        #expect(added.messageId != nil && added.messageId == now.messageId)
        await service.checkForMail()
        try await eventually("the draft is in Drafts") { try await threads(db, account, .all([.mailbox(.drafts), .subject(mail.subject)])).count == 1 }
        let saved = try #require(try await threads(db, account, .subject(mail.subject)).first?.messages.first)
        #expect(try await service.draft(for: saved).attachments.map(\.filename).sorted() == ["iso.bin", "pieni.txt"])
        try await service.perform(.discardDraft, on: [saved])
        try await eventually("the draft is gone") {
            let left = try await threads(db, account, .subject(mail.subject)).isEmpty
            return try await db.nextOperation(account: account) == nil && left
        }

        // Undo puts each message of a conversation back, on the server too: only what was in the inbox is there again.
        if let answered = try await threads(db, account, .mailbox(.inbox)).first(where: { $0.messages.contains(where: \.sent) && !$0.hasDraft }) {
            func inInbox() async throws -> Set<String> {
                let now: MembershipResult = try await Server(baseURL: base, cookie: cookie).mail("conversation-membership", account: account, [
                    "session": ["accountId": account, "generation": "x"], "resolutionId": UUID().uuidString, "page": NSNull(), "pageSize": 50,
                    "conversation": ["accountId": account, "conversationId": answered.id.threadId],
                ])
                return Set((now.page?.changes ?? []).compactMap { if case .message(let id, _, let fields) = $0, fields.roles?.contains("inbox") == true { id } else { nil } })
            }
            let before = try await inInbox(), local = Set(answered.messages.filter(\.inbox).map(\.id))
            #expect(before == local)
            for change in [Change.trash, .spam(true)] {
                let undo = try #require(try await service.perform(change, on: answered.messages))
                try await eventually("\(change) is sent") { try await db.nextOperation(account: account) == nil }
                #expect(try await inInbox().isEmpty)
                for step in undo { try await service.perform(step.change, on: step.messages) }
                try await eventually("the undo is sent") { try await db.nextOperation(account: account) == nil }
                #expect(try await inInbox() == before, "\(change)")
                #expect(try await Set(db.messages(in: answered.id).filter(\.inbox).map(\.id)) == local, "\(change)")
            }
        } else { Issue.record("No answered conversation in the inbox") }

        // Mail in the trash from before the listing: what the server has stays, as it is there, and the rest goes.
        let present = try #require(try await threads(db, account, .mailbox(.inbox)).first?.messages.first)
        try await db.pool.write { [id = present.id] in
            try $0.execute(sql: """
                UPDATE message SET trash = 1, syncedAt = 0 WHERE accountId = :a AND id = :id;
                INSERT INTO message SELECT NULL, accountId, '0123456789abcdef', '0123456789abcdef', receivedAt, subject, preview, sender, recipients, cc, bcc, read, starred,
                    inbox, sent, draft, trash, spam, hasAttachments, snoozedUntil, inboxSection, folderId, hidden, confirmed, syncedAt FROM message WHERE accountId = :a AND id = :id;
                """, arguments: ["a": account, "id": id])
        }
        await service.checkForMail()
        try await eventually("the trash is checked") {
            try await db.pool.read { try !Bool.fetchOne($0, sql: "SELECT EXISTS (SELECT 1 FROM message WHERE id = '0123456789abcdef' OR (trash = 1 AND syncedAt = 0))")! }
        }
        #expect(try await db.messages(in: ThreadID(accountId: account, threadId: present.threadId)).contains { $0.id == present.id && !$0.trash })

        // An undone send never leaves.
        let undone = "Undone \(UUID().uuidString.prefix(8))"
        mail.subject = undone
        mail.providerDraftId = nil
        mail.draftMessageIds = []
        mail.sessionId = UUID().uuidString
        let id = try await service.send(mail, account: account)
        try await Task.sleep(for: .seconds(1))
        #expect(try await service.cancelSend(id, account: account) == .cancelled)
        try await Task.sleep(for: .seconds(Double(MailDatabase.undoSendSeconds) + 4))
        await service.checkForMail()
        try await Task.sleep(for: .seconds(3))
        #expect(try await threads(db, account, .subject(undone)).isEmpty)

        try await checkExtras(service, account: account)
        if let model = ProcessInfo.processInfo.environment["NOLLA_TEST_AI"].flatMap(URL.init(string:)) { try await checkAssistant(service, account: account, model: model) }
        await service.stop()
        #expect(await failures.value == [])

        // A session that was signed out of is of no use to anybody.
        let second = MailService(server: Server(baseURL: base, cookie: try await signIn()), database: try MailDatabase())
        try await second.refreshAccounts()
        try await second.endSession()
        await #expect { try await second.refreshAccounts() } throws: { if case MailError.signedOut = $0 { true } else { false } }
    }

    /// Files of a message, as the editor handles them: one taken out at once, one from an opened draft, where only the name is known.
    @MainActor private func checkFiles(_ service: MailService, account: String) async throws {
        let app = AppModel(service: service), subject = "Files \(UUID().uuidString.prefix(8))", db = service.database
        let first = ComposeModel(app: app)
        await first.open(ComposeRequest(accountId: account, to: "friend" + "@" + "example.com"))
        first.subject = subject
        first.text = NSAttributedString(string: "Three files", attributes: RichText.base)
        for (name, size) in [("ä.txt", 1), ("ä.txt", 2), ("wrong.txt", 3), ("keep.txt", 4)] { first.attach(Data(repeating: 65, count: size), name: name, type: "text/plain") }
        first.remove(first.attached[2])
        first.close(saving: true)
        @Sendable func inDrafts() async throws -> Message? { try await threads(db, account, .all([.mailbox(.drafts), .subject(subject)])).first?.messages.first }
        try await eventually("the draft has its files") { @Sendable in
            await service.checkForMail()
            guard let message = try await inDrafts() else { return false }
            return try await service.draft(for: message).attachments.count == 3
        }
        #expect(first.files.map(\.size) == [1, 2, 4] && first.files.allSatisfy { $0.state == .stored })

        let again = ComposeModel(app: app)
        await again.open(ComposeRequest(kind: .draft, message: try #require(try await inDrafts())))
        #expect(again.attached.map(\.size).sorted() == [1, 2, 4])
        again.remove(try #require(again.attached.first { $0.size == 1 }))
        again.attach(Data(repeating: 65, count: 5), name: "late.txt", type: "text/plain")
        #expect(await again.send())
        try await eventually("the message is in Sent") { @Sendable in try await threads(db, account, .all([.mailbox(.sent), .subject(subject)])).count == 1 }
        let sent = try #require(try await threads(db, account, .subject(subject)).first?.messages.first { $0.sent })
        try await service.loadBody(sent)
        #expect(try await db.pool.read { try MailDatabase.body($0, pk: sent.pk) }?.attachments.map(\.size).sorted() == [2, 4, 5])
    }

    /// Scheduled mail, images in the text, search on the server, tabs, labels and senders.
    private func checkExtras(_ service: MailService, account: String) async throws {
        let db = service.database, tag = String(UUID().uuidString.prefix(8))
        let account_ = Account(id: account, email: "", provider: "google", disconnected: false)
        let identity = try await service.refreshIdentity(account: account)
        #expect(identity.addresses.contains { $0.isDefault })
        #expect(try await db.identity(account: account) == identity)

        // An image in the text survives a save, a second save and the send.
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        let cid = "\(UUID().uuidString.lowercased())@nolla"
        var mail = OutgoingMail(from: nil, to: ["developer@example.com"], cc: [], bcc: [], subject: "Later \(tag)", html: "<p>Kuva <img src=\"cid:\(cid)\"></p>",
                                quotedHtml: "", replyToMessageId: nil, replyToThreadId: nil, providerDraftId: nil, sessionId: UUID().uuidString, draftMessageIds: [])
        var draft = try await service.saveDraft(mail, id: nil, account: account)
        try await service.attach(png, filename: "kuva.png", mimeType: "image/png", contentId: cid, draft: draft.draftId, account: account)
        draft = try await service.saveDraft(mail, id: draft.draftId, account: account)
        mail.providerDraftId = draft.draftId
        mail.draftMessageIds = [draft.messageId].compactMap { $0 }

        // Scheduled, listed, cancelled; then sent at once with a reminder.
        let id = try await service.schedule(mail, request: UUID().uuidString.lowercased(), sendAt: .now + 3600, remindAt: nil, account: account)
        #expect(try await service.scheduledMail(account: account).contains { $0.id == id && $0.subject == mail.subject && $0.date != nil })
        try await service.cancelScheduled(id, account: account)
        #expect(try await !service.scheduledMail(account: account).contains { $0.id == id })
        _ = try await service.schedule(mail, request: UUID().uuidString.lowercased(), sendAt: nil, remindAt: .now + 86_400, account: account)
        await service.checkForMail()
        try await eventually("the timed message is in Sent") { try await threads(db, account, .all([.mailbox(.sent), .subject(mail.subject)])).count == 1 }
        let sent = try #require(try await threads(db, account, .subject(mail.subject)).first?.messages.first { $0.sent })
        try await service.loadBody(sent)
        let body = try #require(try await service.database.storedBody(sent))
        #expect(body.html?.contains("cid:\(cid)") == true)
        let image = try #require(body.attachments.first { $0.contentId == cid })
        #expect(try await service.attachment(image, of: sent) == png)

        // The whole mailbox answers a search by person.
        let found = await service.search([account: SearchQuery("from:developer@example.com")], accounts: [account_])
        #expect(found.complete && found.found[account]?.isEmpty == false)

        // A tab comes and goes. Nothing takes a label away again, so every run uses the same one.
        try await service.createLabel("Nolla test", account: account)
        let label = try #require(try await service.labelId("nolla test", account: account))
        func splits() async throws -> [Split] { try await db.pool.read { try MailDatabase.decode(String.fetchOne($0, sql: "SELECT splits FROM account")!) } }
        try await service.saveSplit(id: nil, name: "T \(tag)", matchAll: false, filters: [.init(kind: "LABEL", value: label), .init(kind: "UNREAD", value: nil)], account: account)
        let made = try #require(try await splits().first { $0.name == "T \(tag)" })
        try await service.saveSplit(id: made.id, name: "U \(tag)", matchAll: true, filters: made.filters, account: account)
        try await service.reorderSplits(try await splits().map(\.id).reversed(), account: account)
        #expect(try await splits().first?.name == "U \(tag)")
        try await service.reorderSplits(try await splits().map(\.id).reversed(), account: account)
        try await service.deleteSplit(made.id, account: account)
        #expect(try await !splits().contains { $0.id == made.id })
        #expect(try await !service.splitPresets(account: account).isEmpty)

        // A sender's new mail can skip the inbox, and stop doing so.
        let sender = "news@example.org"
        try await service.setAutoArchive(true, for: sender, account: account)
        #expect(try await service.autoArchive(of: sender, account: account) == .on)
        try await service.setAutoArchive(false, for: sender, account: account)
        #expect(try await service.autoArchive(of: sender, account: account) == .off)
        #expect(try await service.unsubscribeOptions(for: sent).links.isEmpty)
    }

    /// Chat, confirmations and the text calls, against scripted answers of the stack's AI emulator.
    private func checkAssistant(_ service: MailService, account: String, model: URL) async throws {
        func script(_ reply: [String: Any]) async throws {
            var request = URLRequest(url: model.appending(path: "__emulator/replies"))
            request.httpMethod = "POST"
            request.httpBody = Server.json(reply)
            _ = try await URLSession.shared.data(for: request)
        }
        func ask(_ text: String, chat: String) async throws -> ChatMessage {
            var last: ChatMessage?
            for try await message in try await service.ask([text], chat: chat, view: nil, handled: [:], account: account) { last = message }
            return try #require(last)
        }
        let chat = UUID().uuidString.lowercased(), tag = String(UUID().uuidString.prefix(6))
        let target = try #require(try await threads(service.database, account, .mailbox(.inbox)).first { !$0.messages.contains { $0.draft } })

        // The newest script that matches wins, so each answer waits for words that only the tool's result has.
        // A search, then an answer that points at mail.
        try await script(["match": "find \(tag)", "toolCall": ["name": "searchInbox", "arguments": ["query": "in:inbox", "limit": 5]]])
        try await script(["match": "queryUsed", "text": "Here **it** is.\n<email threadid=\"\(target.id.threadId)\"></email>"])
        let found = try await ask("find \(tag)", chat: chat)
        #expect(found.tools.map(\.name) == ["searchInbox"] && found.tools[0].running == false)
        #expect(!ChatText.mentioned(in: [found]).isEmpty)

        // Nothing goes to the trash before the user agrees. The server only takes ids that the chat has already seen.
        try await script(["match": "bin \(tag)", "toolCall": ["name": "manageInbox", "arguments": ["action": "trash_threads", "threadIds": [target.id.threadId]]]])
        try await script(["match": "confirmationState", "text": "Waiting for you."])
        let second = UUID().uuidString.lowercased()
        let asked = try await ask("bin \(tag), conversation \(target.id.threadId)", chat: second)
        let call = try #require(asked.tools.first)
        #expect(call.pendingAction == "trash_threads" && !call.isConfirmed)
        #expect(try await service.database.messages(in: target.id).allSatisfy { !$0.trash })
        let result = try await service.confirm(call, action: "trash_threads", text: nil, message: asked.id, chat: second, account: account)
        #expect(result["confirmationState"].string == "confirmed")
        try await eventually("the conversation is in the trash") { try await service.database.messages(in: target.id).allSatisfy(\.trash) }
        try await service.perform(.restore, on: target.messages)

        let stored = try await service.chat(second, account: account)
        #expect(stored.messages.count == 2 && !stored.busy && stored.messages.last?.tools.first?.isConfirmed == true)
        try await service.renameChat(chat, "Test \(tag)", account: account)
        #expect(try await service.chats(account: account).contains { $0.id == chat && $0.name == "Test \(tag)" })
        try await service.deleteChat(chat, account: account)
        #expect(try await !service.chats(account: account).contains { $0.id == chat })

        try await script(["match": "Terve \(tag)", "object": ["translations": [["text": "Hello", "sourceLanguage": "fi"], ["text": "", "sourceLanguage": "und"]]]])
        #expect(try await service.translate(["Terve \(tag)", ""], to: "en", account: account) == ["Hello", ""])
        try await script(["match": "Dear \(tag)", "text": " thank you."])
        #expect(try await service.continueWriting("Dear \(tag),", account: account) == "thank you.")
        _ = try await service.ruleRuns(for: target.messages)
        #expect(try await service.profile(of: target.messages[0]).status == "unavailable")
    }

    private func threads(_ db: MailDatabase, _ account: String, _ filter: Filter) async throws -> [ThreadSummary] {
        try await db.pool.read { try MailDatabase.threads($0, ListQuery(parts: [account: filter]), limit: 200) }
    }

    private func eventually(_ what: String, seconds: Double = 90, _ condition: () async throws -> Bool) async throws {
        let end = Date.now + seconds
        while Date.now < end {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        Issue.record("Timed out waiting until \(what)")
        throw CancellationError()
    }

    /// Clicks through the emulated Google page the way a browser would.
    private func signIn() async throws -> String {
        let flow = SignIn(baseURL: base, provider: "google")
        let config = URLSessionConfiguration.ephemeral
        let browser = URLSession(configuration: config, delegate: StopAtApp(), delegateQueue: nil)
        let (page, _) = try await browser.data(from: flow.url)
        let html = String(decoding: page, as: UTF8.self)
        let form = try #require(html.components(separatedBy: "<form").first { $0.contains("developer@example.com") })
        var items: [URLQueryItem] = []
        for match in form.matches(of: /name="([^"]*)" value="([^"]*)"/) {
            items.append(URLQueryItem(name: String(match.1), value: match.2.replacingOccurrences(of: "&amp;", with: "&")))
        }
        let action = try #require(form.firstMatch(of: /action="([^"]*)"/)?.1)
        let provider = try #require(StopAtApp.lastHost)
        var request = URLRequest(url: URL(string: String(action), relativeTo: provider)!)
        request.httpMethod = "POST"
        var body = URLComponents()
        body.queryItems = items
        request.httpBody = Data((body.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        _ = try? await browser.data(for: request)
        return try await flow.finish(callback: try #require(StopAtApp.callback))
    }
}

private final class StopAtApp: NSObject, URLSessionTaskDelegate {
    nonisolated(unsafe) static var callback: URL?
    nonisolated(unsafe) static var lastHost: URL?
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        if request.url?.scheme == SignIn.callbackScheme {
            Self.callback = request.url
            return nil
        }
        Self.lastHost = request.url
        return request
    }
}
