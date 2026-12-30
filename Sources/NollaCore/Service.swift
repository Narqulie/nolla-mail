import Foundation
import GRDB

/// A signed-in connection to one server: the local mail, one engine per account, and the calls the composer makes.
public final class MailService: Sendable {
    public let database: MailDatabase
    public let events: AsyncStream<EngineEvent>
    let server: Server
    private let emit: AsyncStream<EngineEvent>.Continuation
    private let engines = Engines()

    /// Engines by account. An actor, since accounts can change while others work.
    private actor Engines {
        var all: [String: Engine] = [:]
        func set(_ engines: [String: Engine]) { all = engines }
    }

    public init(server: Server, database: MailDatabase) {
        self.server = server
        self.database = database
        (events, emit) = AsyncStream.makeStream()
    }

    /// Loads the accounts and starts syncing. Call again to pick up accounts added in the web app.
    public func start() async throws {
        try await refreshAccounts()
        for engine in await engines.all.values { await engine.start() }
        try await refreshSettings()
    }

    /// Starts with the accounts known from last time, so the app works without a connection.
    public func startOffline() async throws {
        let known = try await database.pool.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM account")
        }
        await adopt(known)
        for engine in await engines.all.values { await engine.start() }
    }

    func refreshAccounts() async throws {
        let response: AccountsResponse = try await server.get("/api/user/email-accounts")
        // An empty list would erase the mail and the changes still waiting here. Signing out does that when it is meant.
        guard !response.accounts.isEmpty else { return }
        try await database.setAccounts(response.accounts)
        await adopt(response.accounts.map(\.id))
    }

    private func adopt(_ ids: [String]) async {
        var all = await engines.all
        for (id, engine) in all where !ids.contains(id) {
            await engine.stop()
            all[id] = nil
        }
        for id in ids where all[id] == nil {
            all[id] = Engine(account: id, server: server, database: database) { [emit] in emit.yield($0) }
        }
        await engines.set(all)
    }

    /// Labels, tabs, addresses and signatures. What fails keeps its last state, and is reported once all have been tried.
    public func refreshSettings() async throws {
        var failure: (any Error)?
        for id in await engines.all.keys {
            for part in [refreshTabs, refreshLabels, { _ = try await self.refreshIdentity(account: $0) }] {
                do { try await part(id) } catch MailError.missing, MailError.server {
                    // This server or kind of account has no such thing.
                } catch MailError.reconnectAccount {
                    // The list says so already.
                } catch { failure = error }
            }
        }
        // Whether the session has ended is for the engines to say.
        if let failure { throw MailError.noVerdict(failure.localizedDescription) }
    }

    private func refreshTabs(_ account: String) async throws {
        let settings: MailSettings = try await server.get("/api/mail/settings", account: account)
        try await database.setSplits(settings.splits, account: account)
        try await database.setPreferences(.init(bundleInbox: settings.bundleInbox ?? false, groupBySender: settings.groupBySender ?? false), account: account)
    }

    func refreshLabels(_ account: String) async throws {
        let labels: LabelsResponse = try await server.get("/api/labels", account: account)
        try await database.setLabels(labels.labels, account: account)
    }

    public func stop() async {
        for engine in await engines.all.values { await engine.stop() }
        emit.finish()
    }

    /// Ends the session on the server, so that nobody can go on with it.
    public func endSession() async throws {
        // Without an origin the server takes this for a request from another site.
        _ = try await server.data("POST", "/api/auth/sign-out", body: Data("{}".utf8), headers: ["Origin": server.baseURL.absoluteString])
    }

    public func checkForMail() async {
        for engine in await engines.all.values { await engine.wake(check: true) }
    }

    /// Sends what is waiting and asks for new mail, and returns when that is done or the time is up.
    /// An iPhone gives an app only seconds in the background.
    public func catchUp(within seconds: Double) async {
        await checkForMail()
        let end = Date.now + seconds
        while Date.now < end {
            try? await Task.sleep(for: .milliseconds(300))
            var busy = false
            for engine in await engines.all.values where await !engine.isCaughtUp { busy = true }
            if !busy { return }
        }
    }

    // MARK: Devices

    /// Asks the server to wake this iPhone when a mailbox changes. The token names the app on one device.
    public func registerDevice(_ token: String) async throws {
        _ = try await server.data("POST", "/api/mail/v1/devices", body: Server.json(["token": token, "platform": "ios", "appVersion": Server.version]))
    }

    public func unregisterDevice(_ token: String) async throws {
        _ = try await server.data("DELETE", "/api/mail/v1/devices", body: Server.json(["token": token]))
    }

    // MARK: Changes

    /// Applies a change to the messages that need it, and returns what takes it back. Nil when none needed it.
    @discardableResult
    public func perform(_ change: Change, on messages: [Message]) async throws -> [Step]? {
        var undo: [Step]?
        for (account, given) in Dictionary(grouping: messages, by: \.accountId) {
            let (now, labelled) = try await database.state(of: given, label: change)
            let group = now.filter { change.isNeeded(by: $0, labelled: labelled.contains($0.pk)) }
            guard !group.isEmpty else { continue }
            undo = (undo ?? []) + change.undo(for: now, labelled: labelled)
            // The server takes one conversation per snooze.
            let batches = if case .snooze = change { Array(Dictionary(grouping: group, by: \.threadId).values) } else { [group] }
            for batch in batches { try await database.enqueue(change, messages: batch.map(\.id), account: account) }
            await engines.all[account]?.wake()
        }
        return undo
    }

    public func send(_ mail: OutgoingMail, account: String) async throws -> String {
        let id = try await database.enqueue(mail, account: account)
        await engines.all[account]?.wake()
        return id
    }

    public func cancelSend(_ id: String, account: String) async throws -> Cancellation {
        try await engines.all[account]?.cancelSend(id) ?? .tooLate
    }

    // MARK: Reading

    public func loadBody(_ message: Message) async throws {
        guard let engine = await engines.all[message.accountId] else { throw MailError.server("This mailbox is not connected.") }
        guard let missing = try await engine.loadBodies([message.id]).first else { return }
        throw missing.isGone ? MailError.server("This message is no longer in the mailbox.") : .noVerdict("The server could not load this message. Try again later.")
    }

    public func completeThread(_ id: ThreadID, unasked: Bool = false) async throws {
        try await engines.all[id.accountId]?.completeThread(id.threadId, unasked: unasked)
    }

    /// Ids the server found, per account, whether every account that is connected could be asked, and whether one of them can have more.
    public func search(_ queries: [String: SearchQuery], accounts: [Account]) async -> (found: [String: [String]], complete: Bool, full: Bool) {
        let all = await engines.all
        return await withTaskGroup(of: (String, ids: [String], full: Bool)?.self) { group in
            for account in accounts {
                guard let engine = all[account.id], let query = queries[account.id] else { continue }
                group.addTask { (try? await engine.search(query, gmail: account.provider == "google")).map { (account.id, $0.ids, $0.full) } }
            }
            var found: [String: [String]] = [:], full = false
            for await case let (id, ids, more)? in group { (found[id], full) = (ids, full || more) }
            return (found, accounts.allSatisfy { $0.disconnected || found[$0.id] != nil }, full)
        }
    }

    public func attachment(_ attachment: Attachment, of message: Message) async throws -> Data {
        try await server.data("GET", "/api/mail/v1/accounts/\(message.accountId)/attachment-content", account: message.accountId,
                              query: ["messageId": message.id, "attachmentId": attachment.attachmentId,
                                      "requestId": UUID().uuidString, "protocolVersion": "\(mailProtocolVersion)"])
    }

    /// Who a reply goes to: the people an own message went to, or else the sender or the address they ask replies to go to.
    public func replyRecipient(of message: Message) async throws -> String {
        if message.sent { return message.recipients.joined(separator: ", ") }
        return try await header("reply-to", of: message).flatMap { $0.isEmpty ? nil : $0 } ?? message.sender
    }

    // MARK: Drafts

    public struct SavedDraft: Decodable, Sendable {
        public var draftId: String
        public var messageId: String?
        /// The message this draft belonged to has gone out, and the server removed the draft again.
        public var sessionSent: Bool?
    }

    public struct Draft: Decodable, Sendable {
        public var draftId: String
        public var from, to, cc, bcc, subject: String
        public var html, text: String?
        public var attachments: [Attachment]
    }

    public func saveDraft(_ mail: OutgoingMail, id: String?, account: String) async throws -> SavedDraft {
        var content: [String: Any] = [
            "to": mail.to.joined(separator: ", "), "cc": mail.cc.joined(separator: ", "),
            "bcc": mail.bcc.joined(separator: ", "), "subject": mail.subject, "messageHtml": mail.html + mail.quotedHtml,
        ]
        content["from"] = mail.from
        if let thread = mail.replyToThreadId {
            var reply: [String: Any] = ["threadId": thread]
            reply["messageId"] = mail.replyToMessageId
            content["replyToEmail"] = reply
        }
        let body = Server.json(["content": content, "composeSessionId": mail.sessionId])
        if let id {
            let path = "/api/user/drafts/\(id.urlPath)"
            do { return try await server.send("PUT", path, account: account, body: body) } catch MailError.server(let message) {
                // The refusal does not say when the draft is missing, but asking for the draft does.
                _ = try await server.data("GET", path, account: account)
                throw MailError.server(message)
            }
        }
        return try await server.send("POST", "/api/user/drafts", account: account, body: body)
    }

    public func draft(for message: Message) async throws -> Draft {
        try await server.get("/api/user/drafts", account: message.accountId, query: ["messageId": message.id])
    }

    public func discardDraft(_ id: String, account: String) async throws {
        _ = try await server.data("DELETE", "/api/user/drafts/\(id.urlPath)", account: account)
        await engines.all[account]?.wake(check: true)
    }

    /// Asks for new mail soon, for changes the server made itself.
    func wake(_ account: String) async { await engines.all[account]?.wake(check: true) }

    /// A file as the draft in the mailbox has it.
    public struct DraftFile: Decodable, Sendable {
        public var id, filename, mimeType: String
        public var size: Int
        public var disposition: String
        public var contentId: String?
    }

    /// Gmail makes a new message of the draft with every change, so each answer about its files says which one it is now.
    public struct DraftFiles: Decodable, Sendable {
        public var messageId: String?
        public var attachments: [DraftFile]
    }
    public struct DraftChange: Decodable, Sendable {
        public var messageId: String?
        /// The file that was added. Gmail keeps the id it is given. Outlook has its own.
        public var attachmentId: String?
        /// The change is made, also when the answer cannot be read.
        init(_ answer: Data) { self = (try? JSONDecoder().decode(DraftChange.self, from: answer)) ?? DraftChange() }
        private init() {}
    }

    public func draftFiles(_ draft: String, account: String) async throws -> DraftFiles {
        try await server.get("/api/user/drafts/\(draft.urlPath)/attachments", account: account)
    }

    @discardableResult
    public func removeFile(_ id: String, draft: String, account: String) async throws -> DraftChange {
        DraftChange(try await server.data("DELETE", "/api/user/drafts/\(draft.urlPath)/attachments/\(id.urlPath)", account: account))
    }

    static let directUploadLimit = 3 * 1024 * 1024
    /// The server's limits: how many files, and the size of all together, of one, and of a picture in the text.
    public static let fileCount = 10, attachmentLimit = 15 * 1024 * 1024, fileLimit = 10 * 1024 * 1024, pictureLimit = 3 * 1024 * 1024

    /// Adds a file to a mailbox draft. The draft, not this app, keeps it. With a content id it is an image in the text.
    @discardableResult
    public func attach(_ data: Data, id: String = UUID().uuidString.lowercased(), filename: String, mimeType: String, contentId: String? = nil, draft: String, account: String) async throws -> DraftChange {
        var file = ["id": id, "filename": filename, "mimeType": mimeType,
                    "disposition": contentId == nil ? "attachment" : "inline"]
        file["contentId"] = contentId
        let path = "/api/user/drafts/\(draft.urlPath)/attachments"
        if data.count < Self.directUploadLimit {
            return DraftChange(try await server.data("POST", path, account: account, query: file.merging(["size": "\(data.count)"]) { $1 }, body: data, headers: ["Content-Type": mimeType]))
        }
        struct Upload: Decodable {
            struct Part: Decodable {
                struct Source: Decodable { var messageId, providerAttachmentId: String }
                var type: String
                var text, attachmentId: String?
                var source: Source?
            }
            var type: String
            var uploadId: String?
            var parts: [Part]?
            var chunkBytes: Int
        }
        let upload: Upload = try await server.send("POST", path + "/uploads", account: account, body: Server.json((file as [String: Any]).merging(["size": data.count]) { $1 }))
        // shortcut: Gmail only. Outlook wants files over 3 MB sent straight to Microsoft; add it when someone needs it.
        guard let parts = upload.parts, let uploadId = upload.uploadId else {
            throw MailError.server("Files over 3 MB cannot be attached to Outlook mail yet.")
        }
        // Gmail replaces the whole draft, so the message is put together here, files it already has included.
        var message = Data()
        for part in parts {
            if let text = part.text { message.append(Data(text.utf8)) } else if let source = part.source {
                let old = try await server.data("GET", "/api/mail/v1/accounts/\(account)/attachment-content", account: account, query: [
                    "messageId": source.messageId, "attachmentId": source.providerAttachmentId,
                    "requestId": UUID().uuidString, "protocolVersion": "\(mailProtocolVersion)",
                ])
                message.append(old.mimeBase64)
            } else { message.append(data.mimeBase64) }
        }
        var answer = Data()
        for start in stride(from: 0, to: message.count, by: upload.chunkBytes) {
            let end = min(start + upload.chunkBytes, message.count)
            answer = try await server.data("PUT", path + "/uploads/\(uploadId)", account: account, body: message[start..<end], headers: [
                "Content-Type": "application/octet-stream", "Content-Range": "bytes \(start)-\(end - 1)/\(message.count)",
            ])
        }
        return DraftChange(answer)
    }
}

/// A header value of any type; only strings matter.
struct Lenient: Decodable {
    var string: String?
    init(from decoder: any Decoder) throws { string = try? decoder.singleValueContainer().decode(String.self) }
}

extension String {
    var urlPath: String { addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(["-", "_", ".", "~"])) ?? self }
}

extension Data {
    var mimeBase64: Data { base64EncodedData(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed]) }
}
