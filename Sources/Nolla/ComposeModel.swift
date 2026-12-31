import NollaCore
import SwiftUI
import UniformTypeIdentifiers

/// What a compose window opens with.
struct ComposeRequest: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case new, reply, replyAll, forward, draft, undone }
    var id = UUID()
    var kind = Kind.new
    var accountId: String?
    var message: Message?
    var to = ""
    var subject = ""
    var cc = ""
    var bcc = ""
    var text = ""
    var sendAt: Date?
    /// Copies of files from another app, and the folder they came in, which goes once they are read.
    var files: [URL]?, folder: URL?
    /// A message this Mac kept because the server does not have it.
    var kept: KeptMessage?

    init(kept: KeptMessage) { (self.kept, accountId) = (kept, kept.accountId) }
    init(accountId: String?, to: String = "") { (self.accountId, self.to) = (accountId, to) }
    init(accountId: String, shared mail: SharedMail, in folder: URL) {
        self.accountId = accountId
        (subject, text, files, self.folder) = (mail.subject, mail.text, mail.urls(in: folder), mail.place(in: folder))
    }
    /// Everything a mailto link asks for. The user sees all of it before anything is sent.
    init(accountId: String?, mailto url: URL) {
        self.accountId = accountId
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        func value(_ name: String) -> String { parts?.queryItems?.first { $0.name.lowercased() == name }?.value ?? "" }
        to = [parts?.path ?? "", value("to")].filter { !$0.isEmpty }.joined(separator: ", ")
        (cc, bcc, subject, text) = (value("cc"), value("bcc"), value("subject"), value("body").replacingOccurrences(of: "\r\n", with: "\n"))
    }
    init(kind: Kind, message: Message) { (self.kind, self.message, accountId) = (kind, message, message.accountId) }
}

@Observable
final class ComposeModel {
    /// A file of the message. The draft on the server holds the files, and only its own list says for certain which ones.
    struct File: Identifiable, Codable {
        enum State: String, Codable {
            /// Nothing of it was sent.
            case waiting
            /// An upload or a removal was sent and has no answer yet.
            case unsure
            /// The draft has it.
            case stored
            /// The user has taken it out. The draft may still have it.
            case unwanted
        }
        var id = UUID()
        var name, type: String
        var size: Int
        var contentId: String?
        /// Its id in the draft, once the server has said it.
        var serverId: String?
        var state: State
        /// Why the last try failed.
        var trouble: String?
    }

    /// What it takes to open a message again.
    private struct Kept: Codable {
        var request: ComposeRequest
        var to, cc, bcc, subject, html, signature, quote: String
        var alias: SendAs?
        var sendAt, remindAt: Date?
        var draftId: String?
        var draftMessageIds: [String]
        var files: [File]
        /// Not there in messages kept by 0.2.0.
        var pictures, dropped: Set<String>?
    }

    /// An address to send from: an account, or one of its aliases.
    struct Sender: Hashable { var accountId, email: String }

    private(set) var accountId = ""
    private(set) var aliases: [SendAs] = []
    private(set) var signatures: [Signature] = []
    private(set) var signatureChoice = SignatureChoice()
    private(set) var snippets: [Snippet] = []
    private(set) var alias: SendAs?
    var sendAt: Date?
    var remindAt: Date?
    /// What to ask about before sending.
    var warning: String?
    var to = "" { didSet { edited(to != oldValue) } }
    var cc = "" { didSet { edited(cc != oldValue) } }
    var bcc = "" { didSet { edited(bcc != oldValue) } }
    var subject = "" { didSet { edited(subject != oldValue) } }
    var text = NSAttributedString() { didSet { edited(!text.isEqual(to: oldValue)) } }
    var showCopies = false
    var signature = "" { didSet { edited(signature != oldValue) } }
    private(set) var quote = ""
    /// Every file with its state. Only `settle` talks to the server about them.
    private var entries: [File] = []
    /// What the window lists: the files that go out, or else Send does not send.
    var files: [File] { entries.filter { $0.state != .unwanted } }
    private(set) var ready = false
    /// Why the message could not be opened.
    private(set) var problem: String?
    private(set) var note = ""
    private(set) var sending = false
    /// Names of files that were meant to go along and cannot. The next Send stops and names them, and the one after goes without them.
    @ObservationIgnored private var lost: [String] = []
    /// The notice about them, which no smaller news may replace.
    @ObservationIgnored private var lossNotice: UUID?

    @ObservationIgnored private var request = ComposeRequest(accountId: nil)
    @ObservationIgnored private let app: AppModel
    /// Outlives the session with the server, so text can still be kept after it ends.
    @ObservationIgnored private var database: MailDatabase?
    @ObservationIgnored private var closed = false
    /// Set by the window that shows this message.
    @ObservationIgnored var bringForward: () -> Void = {}
    private(set) var sessionId = UUID().uuidString.lowercased()
    /// One job for the server until it has answered, however often the user presses Send.
    @ObservationIgnored private var laterRequest = UUID().uuidString.lowercased()
    /// A try whose outcome nobody knows.
    @ObservationIgnored private var laterUnclear = false
    /// The files of images in the text, by content id.
    @ObservationIgnored private var images: [String: Data] = [:]
    @ObservationIgnored private var keptImages: Set<String> = []
    /// Pictures that have stood in the text of this message. Others in the draft are not for Nolla to judge.
    @ObservationIgnored private var pictures: Set<String> = []
    /// Where the bytes of a file come from until the draft has it, by its id here.
    @ObservationIgnored private var sources: [UUID: () async throws -> Data] = [:]
    /// Files that the draft has and this message knows nothing of, from another app or an upload that was given up. Send names
    /// them, and only the next Send takes them out.
    @ObservationIgnored private var strangers: [File] = []
    /// Our ids of files that left the message. Gmail keeps them, so an old file cannot pass for a new one of the same name.
    @ObservationIgnored private var dropped: Set<String> = []
    /// A run of `settle` waits for its turn.
    @ObservationIgnored private var settling = false
    @ObservationIgnored private var draftId: String?
    /// Every message this draft has been, the newest last.
    @ObservationIgnored private var draftMessageIds: [String] = []
    @ObservationIgnored private var dirty = false
    /// The queue has the message, and the copy on this device belongs to it. Until the message comes back, `write`, `forget`
    /// and `store` do nothing.
    @ObservationIgnored private var isOut = false
    /// Looks up where a reply goes.
    @ObservationIgnored private var replyAddress: Task<Void, Never>?
    /// How long Send waits for it.
    @ObservationIgnored var patience = Duration.seconds(10)
    /// The mail came to an address that may be the user's, and nobody could say.
    @ObservationIgnored private var mayBeWrongSender = false
    @ObservationIgnored private var standardSignature = ""
    @ObservationIgnored private var saveTimer: Task<Void, Never>?
    /// Saves run one after another, so an older text never lands on top of a newer one.
    @ObservationIgnored private var lastSave: Task<Void, any Error>?
    @ObservationIgnored private var saves = 0

    /// Messages already open, such as an undone send, waiting for their window. By request.
    static var undone: [UUID: ComposeModel] = [:]

    init(app: AppModel = .shared) { self.app = app }

    /// Pictures show in the text. One of the quote is listed when it did not arrive, since the quote cannot be edited.
    var attached: [File] { files.filter { file in file.contentId.map { file.trouble != nil && quote.contains("cid:\($0)") } ?? true } }
    /// The files of a message are in its draft, which cannot take them to another account.
    private var accountLocked: Bool { request.message != nil || !entries.isEmpty }

    /// A reply or an opened draft stays in its account, but can still go out from an alias.
    var senders: [Sender] {
        app.accounts.filter { !accountLocked || $0.id == accountId }.flatMap { state in
            guard state.id == accountId, aliases.count > 1 else { return [Sender(accountId: state.id, email: state.account.email)] }
            return aliases.map { Sender(accountId: state.id, email: $0.email) }
        }
    }

    var sender: Sender {
        get { Sender(accountId: accountId, email: alias?.email ?? app.accounts.first { $0.id == accountId }?.account.email ?? "") }
        set {
            guard newValue != sender else { return }
            if newValue.accountId != accountId {
                leaveDraft()
                accountId = newValue.accountId
                (aliases, alias, signature, signatureChoice) = ([], nil, "", SignatureChoice())
                Task { await loadIdentity(preferring: []) }
            } else {
                alias = aliases.first { $0.email == newValue.email }
                // In a draft without a known one, the text can hold a signature from another device.
                if request.kind != .draft || !signature.isEmpty { useSignature() }
            }
            edited(true)
            // A message that has left one account is nowhere else yet.
            keep()
            settle()
        }
    }
    var hasContent: Bool { text.length > 0 || !files.isEmpty || !subject.isEmpty || !to.isEmpty }
    var title: String { subject.isEmpty ? "New Message" : subject }

    func isEditing(_ request: ComposeRequest) -> Bool {
        guard !closed, request.kind == .draft, let message = request.message else { return false }
        // While it loads, only the request tells which draft it is.
        return message.accountId == accountId && (draftMessageIds.contains(message.id) || (!ready && self.request.message?.id == message.id))
    }

    // MARK: Opening

    func open(_ request: ComposeRequest) async {
        closed = false
        guard !ready, let service = app.service else { return }
        (self.request, database, problem) = (request, service.database, nil)
        accountId = request.accountId ?? app.accounts.first?.id ?? ""
        (to, subject, cc, bcc) = (request.to, request.subject, request.cc, request.bcc)
        if !request.text.isEmpty { text = NSAttributedString(string: request.text, attributes: RichText.base) }
        showCopies = !cc.isEmpty || !bcc.isEmpty
        sendAt = request.sendAt.flatMap { $0 > .now ? $0 : nil }
        do {
            if let kept = request.kept {
                try await open(kept)
            } else if request.kind == .draft, let message = request.message {
                try await open(draft: message, service)
            } else {
                await loadIdentity(preferring: addressed)
                if let message = request.message { try await quote(message, service) }
            }
        } catch {
            // An editor without the text would save that emptiness over the real draft.
            problem = error.localizedDescription
            return
        }
        pictures.formUnion(RichText.contentIds(in: text))
        // Text that came along is not saved anywhere yet.
        dirty = !request.text.isEmpty
        ready = true
        edited(request.kept != nil)
        settle()
        if request.kept == nil, let folder = request.folder {
            attach(copies: request.files ?? [])
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func open(_ message: KeptMessage) async throws {
        let kept = try JSONDecoder().decode(Kept.self, from: message.content)
        images = try await database?.images(ofKept: message.id) ?? [:]
        (request, sessionId, accountId) = (kept.request, message.id, message.accountId)
        (draftId, draftMessageIds) = (kept.draftId, kept.draftMessageIds)
        (to, cc, bcc, subject, quote) = (kept.to, kept.cc, kept.bcc, kept.subject, kept.quote)
        showCopies = !cc.isEmpty || !bcc.isEmpty
        text = RichText.read(kept.html, images: images)
        (entries, pictures, dropped) = (kept.files, kept.pictures ?? [], kept.dropped ?? [])
        lose(entries.filter { $0.state == .waiting && source(of: $0) == nil })
        (sendAt, remindAt) = (kept.sendAt, kept.remindAt)
        await loadIdentity(preferring: addressed)
        // When it was written nobody knew the addresses, or there are none.
        guard let known = kept.alias else {
            if alias == nil || !kept.signature.isEmpty { signature = kept.signature }
            return
        }
        (alias, signature, mayBeWrongSender) = (known, kept.signature, false)
    }

    /// Mail to an alias is answered from that alias.
    private var addressed: [String] {
        guard request.kind != .draft, let message = request.message else { return [] }
        return message.sent ? [message.sender] : message.recipients + message.cc
    }

    private func loadIdentity(preferring recipients: [String]) async {
        guard let service = app.service else { return }
        let account = accountId
        var identity = (try? await service.database.identity(account: account)) ?? nil
        if identity == nil {
            let asked = await service.askIdentity(account: account)
            identity = asked.known
            if asked.problem == nil { try? await service.database.setIdentity(asked.known, account: account) }
        }
        let choice = (try? await service.database.signatureChoice(account: account)) ?? SignatureChoice()
        guard account == accountId else { return }
        signatureChoice = choice
        aliases = identity?.addresses ?? []
        (standardSignature, signatures, snippets) = (identity?.signature ?? "", identity?.signatures ?? [], identity?.snippets ?? [])
        let addressed = Set(recipients.map { Address($0).email.lowercased() }).subtracting([""])
        alias = aliases.first { addressed.contains($0.email.lowercased()) } ?? aliases.first(where: \.isDefault)
        mayBeWrongSender = aliases.isEmpty && !addressed.isEmpty && !addressed.contains(sender.email.lowercased())
        if request.kind != .draft { useSignature() }
    }

    /// What the user chose for the mailbox. With the server's, an alias can have a signature of its own in Gmail.
    private func useSignature() {
        // A draft that was opened tells that it answers only by its quote.
        let answers = [.reply, .replyAll, .forward].contains(request.kind) || !quote.isEmpty
        guard signatureChoice.onReplies || !answers else { return signature = "" }
        signature = switch signatureChoice.source {
        case .server: alias.flatMap { $0.isDefault ? nil : $0.signature } ?? standardSignature
        case .own: signatureChoice.own
        case .none: ""
        }
    }

    private func open(draft message: Message, _ service: MailService) async throws {
        let draft = try await service.draft(for: message)
        let parts = HTML.splitQuote(draft.html ?? HTML.escape(draft.text ?? "").replacingOccurrences(of: "\n", with: "<br>"))
        var images: [String: Data] = [:]
        for file in draft.attachments {
            guard let id = file.contentId, parts.written.contains("cid:\(id)") else { continue }
            images[id] = try await service.attachment(file, of: message)
        }
        // The answer above names files that the draft cannot remove, and not all that it can.
        let listed = try await service.draftFiles(draft.draftId, account: accountId)
        await loadIdentity(preferring: [draft.from])
        // A signature stands apart from the text, since the editor keeps only simple styles. A line break follows it before a quote.
        let known = ([standardSignature, signatureChoice.own] + signatures.map(\.signatureHtml) + aliases.compactMap(\.signature)).filter { !$0.isEmpty }
        var written = parts.written
        if let found = known.first(where: { written.hasSuffix("<br>\($0)") || written.hasSuffix("<br>\($0)<br>") }), let start = written.range(of: "<br>\(found)", options: .backwards) {
            signature = found
            written.removeSubrange(start.lowerBound...)
        }
        // Everything has arrived. A draft that is half open would be saved that way.
        draftId = draft.draftId
        draftMessageIds = [message.id]
        know(listed.messageId)
        self.images = images
        (to, cc, bcc, subject) = (draft.to, draft.cc, draft.bcc, draft.subject)
        showCopies = !cc.isEmpty || !bcc.isEmpty
        text = RichText.read(written, images: images)
        quote = parts.quote
        entries = listed.attachments.map(Self.file)
    }

    /// A picture marked as an attachment loses its content id when the server saves the draft, so it does not count as one of the text.
    private static func file(_ file: MailService.DraftFile) -> File {
        File(name: file.filename, type: file.mimeType, size: file.size, contentId: file.disposition == "inline" ? file.contentId : nil, serverId: file.id, state: .stored)
    }

    /// What stands before the subject of an answer or a forward.
    private static let answerMark = /^(?i)\s*(re|fwd?|vs|vl)\s*:\s*/

    private func quote(_ message: Message, _ service: MailService) async throws {
        var body = try await service.database.storedBody(message), problem: (any Error)?
        if body == nil {
            do { try await service.loadBody(message) } catch { problem = error }
            body = try await service.database.storedBody(message)
        }
        // A reply stands without its quote. A forward without the message is only a header.
        if request.kind == .forward, body == nil { throw problem ?? MailError.server("The message to forward could not be loaded.") }
        let plain = message.subject.replacing(Self.answerMark, with: "")
        guard request.kind != .forward else {
            subject = "Fwd: \(plain)"
            quote = HTML.forwardQuote(of: message, html: body?.html, text: body?.text)
            var tooLarge: [String] = []
            // shortcut: files of a forwarded message are fetched and attached again, up to the size limit.
            for var file in body?.attachments ?? [] {
                // The server refuses a file without a name.
                if file.filename.isEmpty { file.filename = "attachment" }
                let inText = file.contentId.map { quote.contains("cid:\($0)") } ?? false
                if !attach(name: file.filename, type: file.mimeType, size: file.size, contentId: inText ? file.contentId : nil, { try await service.attachment(file, of: message) }) { tooLarge.append(file.filename) }
            }
            lost += tooLarge
            return
        }
        subject = "Re: \(plain)"
        quote = HTML.replyQuote(from: message.sender, date: message.date, html: body?.html, text: body?.text)
        // An address the user has approved stands. An own message is answered to the people it went to.
        to = request.to.isEmpty ? message.sent ? message.recipients.joined(separator: ", ") : message.sender : request.to
        cc = copies(of: message, besides: to)
        showCopies = !cc.isEmpty
        if request.to.isEmpty, !message.sent { findReplyAddress(of: message, service) }
    }

    /// Who else gets a reply to all.
    private func copies(of message: Message, besides target: String) -> String {
        guard request.kind == .replyAll else { return "" }
        guard !message.sent else { return message.cc.joined(separator: ", ") }
        let own = (app.accounts.map(\.account.email) + aliases.map(\.email)).map { $0.lowercased() }
        let left = Set(own + Address.list(target).map { Address($0).email.lowercased() })
        return (message.recipients + message.cc).filter { !left.contains(Address($0).email.lowercased()) }.joined(separator: ", ")
    }

    /// Mail can ask for replies to an address that is not its sender's. Only the server knows it, and the editor does not
    /// wait for that. It stays with the sender when the server cannot be asked.
    private func findReplyAddress(of message: Message, _ service: MailService) {
        let sender = to, others = cc
        func emails(_ list: String) -> Set<String> { Set(Address.list(list).map { Address($0).email.lowercased() }) }
        replyAddress = Task {
            guard let target = try? await service.replyRecipient(of: message), emails(target) != emails(sender), to.contains(sender) else { return }
            // A save or a file has made a draft, and that has the old address.
            let untouched = !dirty && lastSave == nil
            to = to.replacingOccurrences(of: sender, with: target)
            if cc == others { cc = copies(of: message, besides: target) }
            guard untouched else { return }
            // The user has written nothing, so there is nothing to save.
            saveTimer?.cancel()
            dirty = false
        }
    }

    // MARK: Saving

    private func edited(_ changed: Bool) {
        guard ready, changed else { return }
        dirty = true
        note = ""
        saveSoon()
    }

    private func saveSoon() {
        saveTimer?.cancel()
        saveTimer = Task {
            try? await Task.sleep(for: .milliseconds(500))
            // Send saves by itself, and starts this again when the message stays.
            guard !Task.isCancelled, !sending else { return }
            keep()
            try? await Task.sleep(for: .milliseconds(1500))
            if !Task.isCancelled { try? await save() }
        }
    }

    /// Writes the message to this Mac when the server may not have all of it. It is on disk when this returns.
    func keep() {
        // Before it is ready, the copy on this device knows more than the window.
        guard ready, dirty || !isSettled else { return }
        write()
    }

    private func write() {
        guard !isOut, let database = app.service?.database ?? database else { return }
        guard hasContent || !isSettled else { return forget() }
        do {
            let kept = Kept(request: request, to: to, cc: cc, bcc: bcc, subject: subject, html: RichText.html(text), signature: signature, quote: quote,
                            alias: alias, sendAt: sendAt, remindAt: remindAt, draftId: draftId, draftMessageIds: draftMessageIds,
                            files: entries, pictures: pictures, dropped: dropped)
            let new = Set(RichText.contentIds(in: text)).subtracting(keptImages)
            try database.keep(KeptMessage(id: sessionId, accountId: accountId, subject: subject, content: JSONEncoder().encode(kept)),
                              images: images.filter { new.contains($0.key) })
            keptImages.formUnion(new)
        } catch { app.show(error) }
    }

    /// The user signs out and erases this device. The text stays in the window until it closes, and nowhere else.
    func stopKeeping() { database = nil }

    private func forget() {
        guard !isOut else { return }
        keptImages = []
        do { try (app.service?.database ?? database)?.forget(sessionId) } catch { app.show(error) }
    }

    private var mail: OutgoingMail {
        let written = RichText.html(text)
        let reply = request.kind == .reply || request.kind == .replyAll
        // Without a draft the server knows the main address by itself. A draft keeps the sender it has until it is told another.
        return OutgoingMail(from: alias.flatMap { $0.isDefault && draftId == nil ? nil : $0.header }, to: Address.list(to), cc: Address.list(cc), bcc: Address.list(bcc), subject: subject,
                            html: signature.isEmpty ? written : "\(written)<br>\(signature)", quotedHtml: quote.isEmpty ? "" : "<br>\(quote)",
                            replyToMessageId: reply ? request.message?.id : nil,
                            replyToThreadId: reply || request.kind == .draft ? request.message?.threadId : nil,
                            // An opened draft is sent as it is, since only the draft knows which message it answers.
                            providerDraftId: files.isEmpty && request.kind != .draft ? nil : draftId, sessionId: sessionId, draftMessageIds: draftMessageIds)
    }

    func save() async throws {
        guard let service = app.service, dirty, hasContent else { return }
        saveTimer?.cancel()
        keep()
        dirty = false
        note = ""
        saves += 1
        let previous = lastSave, number = saves
        let task = Task {
            _ = try? await previous?.value
            note = "Saving draft"
            do {
                try await store(service)
                note = "Draft saved"
                // The copy on this Mac may already hold newer text, which a later save is waiting to send.
                if !dirty, number == saves, isSettled { forget() }
            } catch {
                if number == saves { dirty = true }
                note = "Draft not saved: \(error.localizedDescription)"
                throw error
            }
        }
        lastSave = task
        try await task.value
    }

    /// Starts over in another account: the draft in this one goes.
    private func leaveDraft() {
        forget()
        if let draftId, let service = app.service {
            let account = accountId
            Task { do { try await service.discardDraft(draftId, account: account) } catch { app.show(error) } }
        }
        startOver()
    }

    /// A new message from here on. The files that were in the draft stay behind with it.
    private func startOver() {
        (sessionId, draftId, draftMessageIds, strangers) = (UUID().uuidString.lowercased(), nil, [], [])
        let listed = files
        entries = entries.compactMap { file in
            guard [.waiting, .unsure].contains(file.state), source(of: file) != nil else { return nil }
            var file = file
            (file.state, file.serverId) = (.waiting, nil)
            return file
        }
        lose(listed.filter { file in !entries.contains { $0.id == file.id } }, because: "The earlier draft is gone, and this is a new message now.")
    }

    /// Writes the draft to the mailbox, as a new one when the old one is gone or its message went out after all.
    private func store(_ service: MailService) async throws {
        guard !isOut else { return }
        var saved: MailService.SavedDraft?
        let session = sessionId, account = accountId, known = draftId
        do { saved = try await service.saveDraft(mail, id: known, account: account) } catch MailError.draftGone {}
        guard session == sessionId else {
            // The message has moved to another account meanwhile. What it knew of is gone already.
            if known == nil, let saved { try await service.discardDraft(saved.draftId, account: account) }
            return
        }
        if saved == nil || saved?.sessionSent == true {
            // It can have gone out during the request.
            guard !isOut else { return }
            let old = sessionId
            startOver()
            keptImages = []
            write()
            try? (app.service?.database ?? database)?.forget(old)
            let session = sessionId
            saved = try await service.saveDraft(mail, id: nil, account: account)
            guard session == sessionId else {
                if let saved { try await service.discardDraft(saved.draftId, account: account) }
                return
            }
        }
        draftId = saved?.draftId
        know(saved?.messageId)
    }

    /// Its window is gone.
    func close(saving: Bool) {
        closed = true
        // Before it is ready there is nothing to save, and the copy on this device knows more.
        guard saving, ready else { return app.composing.removeAll { $0 === self } }
        // While the window was open, Undo could have brought pictures back.
        matchPictures()
        settle()
        keep()
        Task {
            try? await save()
            _ = try? await lastSave?.value
            app.composing.removeAll { $0 === self }
            await app.service?.checkForMail()
        }
    }

    func discard() async {
        saveTimer?.cancel()
        (entries, sources) = ([], [:])
        forget()
        _ = try? await lastSave?.value
        // A save that failed meanwhile asks for another one.
        dirty = false
        forget()
        guard let draftId, let service = app.service else { return }
        do { try await service.discardDraft(draftId, account: accountId) } catch { app.show(error) }
    }

    // MARK: Writing help

    private(set) var suggesting = false

    /// Asks for a continuation of the text before the cursor.
    func continuation(of text: String) async -> String? {
        guard let service = app.service, !suggesting else { return nil }
        let start = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !start.isEmpty || !subject.isEmpty else {
            app.show(Toast(text: "Write a few words or a subject first.", isError: true))
            return nil
        }
        suggesting = true
        defer { suggesting = false }
        do {
            let found = try await service.continueWriting(start.isEmpty ? "Subject: \(subject)\n\n" : text, account: accountId)
            if found.isEmpty { app.show(Toast(text: "No suggestion came back. Try again.", isError: true)) }
            return found.isEmpty ? nil : found
        } catch {
            app.show(error)
            return nil
        }
    }

    // MARK: Files

    func attach(_ urls: [URL]) {
        guard ready else { return }
        for url in urls {
            // A file picked on an iPhone may only be read between these two calls.
            let scoped = url.startAccessingSecurityScopedResource()
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                app.show(Toast(text: "\(url.lastPathComponent) could not be read.", isError: true))
                if scoped { url.stopAccessingSecurityScopedResource() }
                continue
            }
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            let reading = Task.detached {
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return try Data(contentsOf: url)
            }
            attach(name: url.lastPathComponent, type: type, size: size) { try await reading.value }
        }
    }

    /// Reads the files before it returns, so that the copies can go.
    private func attach(copies: [URL]) {
        for url in copies {
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  // One that is too large is only named to the user.
                  var data = size > MailService.fileLimit ? Data() : try? Data(contentsOf: url) else {
                app.show(Toast(text: "\(url.lastPathComponent) could not be read.", isError: true))
                continue
            }
            var name = url.lastPathComponent, type = UTType(filenameExtension: url.pathExtension)
            guard !data.isEmpty, type?.conforms(to: .image) == true else {
                attach(name: name, type: type?.preferredMIMEType ?? "application/octet-stream", size: size) { [data] in data }
                continue
            }
            // Not every mail app shows a photo as the iPhone keeps it.
            if type?.conforms(to: .heic) == true || type?.conforms(to: .heif) == true, let jpeg = Photo.jpeg(data) {
                (data, type, name) = (jpeg, .jpeg, url.deletingPathExtension().lastPathComponent + ".jpg")
            }
            attachPhoto(data, name: name, type: type?.preferredMIMEType ?? "application/octet-stream")
        }
    }

    func attach(_ data: Data, name: String, type: String) { attach(name: name, type: type, size: data.count) { data } }

    /// A photo tells where it was taken, which the recipient has no need to know.
    private func withoutPlace(_ data: Data, name: String) -> Data? {
        if let clean = Photo.withoutPlace(data) { return clean }
        app.show(Toast(text: "\(name) was not added: the place where it was taken could not be removed from it.", isError: true))
        return nil
    }

    func attachPhoto(_ data: Data, name: String, type: String) {
        if let data = withoutPlace(data, name: name) { attach(data, name: name, type: type) }
    }

    /// Puts an image into the draft for use in the text, and returns the id the text refers to it by.
    func attachImage(_ data: Data, name: String, type: String) -> String? {
        guard let data = withoutPlace(data, name: name) else { return nil }
        let id = "\(UUID().uuidString.lowercased())@nolla"
        guard attach(name: name, type: type, size: data.count, contentId: id, { data }) else { return nil }
        images[id] = data
        pictures.insert(id)
        return id
    }

    @discardableResult
    private func attach(name: String, type: String, size: Int, contentId: String? = nil, _ read: @escaping () async throws -> Data) -> Bool {
        let isQuoted = contentId.map { quote.contains("cid:\($0)") } ?? false
        let limit = contentId != nil && size > MailService.pictureLimit ? "A picture in the text can be 3 MB\(isQuoted ? ", so the quote goes without it." : ". Attach it as a file instead.")"
            : size > MailService.fileLimit ? "A file can be 10 MB."
            : files.reduce(size, { $0 + $1.size }) > MailService.attachmentLimit ? "Attachments can be 15 MB in total."
            : files.count >= MailService.fileCount ? "A message can have 10 files." : nil
        if let limit {
            app.show(Toast(text: "\(name) does not fit. \(limit)", isError: true))
            return false
        }
        let file = File(name: name, type: type, size: size, contentId: contentId, state: .waiting)
        entries.append(file)
        sources[file.id] = read
        if let found = lost.firstIndex(of: name) { lost.remove(at: found) }
        settle()
        return true
    }

    /// Takes a file out of the message, also while it is on its way to the draft.
    func remove(_ file: File) {
        takeOut(file)
        edited(true)
        settle()
    }

    private func takeOut(_ file: File) {
        guard let index = entries.firstIndex(where: { $0.id == file.id }) else { return }
        if entries[index].state == .waiting { drop(file) } else { (entries[index].state, entries[index].trouble) = (.unwanted, nil) }
    }

    private func drop(_ file: File) {
        dropped.insert(file.id.uuidString.lowercased())
        // A file of an opened draft has another id there.
        if let id = entries.first(where: { $0.id == file.id })?.serverId { dropped.insert(id) }
        entries.removeAll { $0.id == file.id }
        sources[file.id] = nil
    }

    /// Neither the draft nor this window has their bytes.
    private func lose(_ files: [File], because reason: String = "") {
        guard !files.isEmpty else { return }
        files.forEach(drop)
        lost += files.map(\.name)
        let notice = Toast(text: [reason, lossText].filter { !$0.isEmpty }.joined(separator: " "), isError: true)
        lossNotice = notice.id
        app.show(notice)
    }

    private var lossText: String {
        let one = lost.count == 1
        return "\(Self.list(lost)) \(one ? "is" : "are") not in this message. Attach \(one ? "it" : "them") again, or press Send to go without \(one ? "it" : "them")."
    }

    private var strangersText: String {
        let one = strangers.count == 1, them = one ? "it" : "them"
        return "\(Self.list(strangers.map(\.name))) \(one ? "is" : "are") in the draft and not in this message. Press Send to take \(them) out and send. To keep \(them), close this message and open the draft again."
    }

    private static func list(_ names: [String]) -> String { names.formatted(.list(type: .and).locale(Locale(identifier: "en"))) }

    private func source(of file: File) -> (() async throws -> Data)? {
        sources[file.id] ?? file.contentId.flatMap { images[$0] }.map { data in { data } }
    }

    /// Pictures leave with the text they stood in, and Undo can bring both back. Others in the draft are not for Nolla to judge.
    private func matchPictures() {
        let shown = Set(RichText.contentIds(in: text)), below = quote + signature
        for (index, file) in entries.enumerated().reversed() {
            guard let id = file.contentId else { continue }
            if shown.contains(id) {
                if file.state == .unwanted { entries[index].state = .unsure }
            } else if pictures.contains(id), !below.contains("cid:\(id)") { takeOut(file) }
        }
    }

    // MARK: Files and the draft

    /// Nothing is left to do or to ask about any file.
    private var isSettled: Bool { entries.allSatisfy { $0.state == .stored } }

    /// Which draft a run works on.
    private struct Place: Equatable { var session, account: String; var draft: String? }
    private var place: Place { Place(session: sessionId, account: accountId, draft: draftId) }

    /// Where a file is after a wait. Nil when it was taken out meanwhile, or when the message has another draft now, about
    /// which the answer says nothing.
    private func index(of file: File, in place: Place) -> Int? {
        place == self.place ? entries.firstIndex { $0.id == file.id } : nil
    }

    /// Makes the draft hold the files the window lists, one after another, and ends at the first error.
    /// It must not start itself again: a retry here would use up Gmail's quota. The user's next step with a file, Send and
    /// closing the window do.
    private func settle() {
        guard !settling, !isSettled else { return }
        settling = true
        for index in entries.indices { entries[index].trouble = nil }
        let previous = lastSave, number = saves
        // It changes the draft too, so it waits its turn with the saves.
        lastSave = Task {
            _ = try? await previous?.value
            settling = false
            guard let service = app.service else { return report(MailError.signedOut, about: entries.first { $0.state != .stored }) }
            do {
                if draftId == nil, !isSettled { try await store(service) }
            } catch {
                return report(error, about: entries.first { $0.state != .stored })
            }
            let place = self.place
            guard let draft = place.draft else { return }
            // What has to go makes room for the rest: the server has a limit.
            while place == self.place, let file = entries.first(where: { $0.state == .unwanted }) ?? entries.first(where: { $0.state != .stored }) {
                do {
                    if file.state == .waiting { try await upload(file, to: draft, in: place, service) } else { try await ask(about: file, in: draft, place, service) }
                } catch MailError.draftGone where place == self.place {
                    _ = try? await store(service)
                    return report(MailError.draftGone, about: entries.first { $0.state != .stored })
                } catch {
                    return report(error, about: file)
                }
            }
            if !dirty || !hasContent, number == saves, isSettled { forget() }
        }
    }

    private func report(_ error: any Error, about file: File?) {
        // A run that is waiting tries again, in another account perhaps, and has the last word.
        guard !settling, let index = entries.firstIndex(where: { $0.id == file?.id }) else { return }
        // The run ends here, so the files after this one wait as well.
        for index in entries.indices where entries[index].state != .stored { entries[index].trouble = error.localizedDescription }
        // What the window does not list is mentioned when it matters, by Send.
        if entries[index].state != .unwanted, lossNotice == nil || app.toast?.id != lossNotice { app.show(Toast(text: "\(entries[index].name) is not attached yet: \(error.localizedDescription)", isError: true)) }
        // Signing out can have erased what was on this device.
        if app.service != nil { keep() }
    }

    private func upload(_ file: File, to draft: String, in place: Place, _ service: MailService) async throws {
        guard let source = source(of: file) else { return lose([file]) }
        let data: Data
        do { data = try await source() } catch is CocoaError {
            // The disk will not say anything else next time.
            return index(of: file, in: place) == nil ? () : lose([file], because: "\(file.name) could not be read.")
        }
        guard let index = index(of: file, in: place) else { return }
        entries[index].state = .unsure
        // Nolla can quit before the answer.
        write()
        let change = try await service.attach(data, id: file.id.uuidString.lowercased(), filename: file.name, mimeType: file.type, contentId: file.contentId, draft: draft, account: place.account)
        know(change.messageId, in: place)
        guard let index = self.index(of: file, in: place) else { return }
        entries[index].serverId = change.attachmentId ?? file.id.uuidString.lowercased()
        if entries[index].state == .unsure { hasStored(index) }
    }

    /// Remembers which message the draft is now, so that it opens in one window only.
    private func know(_ message: String?) {
        guard let message else { return }
        draftMessageIds.removeAll { $0 == message }
        draftMessageIds.append(message)
    }

    private func know(_ message: String?, in place: Place) { if place == self.place { know(message) } }

    /// What the draft holds now.
    private func look(at draft: String, _ place: Place, _ service: MailService) async throws -> [MailService.DraftFile] {
        let answer = try await service.draftFiles(draft, account: place.account)
        know(answer.messageId, in: place)
        return answer.attachments
    }

    private func hasStored(_ index: Int) {
        (entries[index].state, entries[index].trouble) = (.stored, nil)
        sources[entries[index].id] = nil
    }

    /// Finds out from the draft itself what became of a file, and takes it out when the user does not want it.
    private func ask(about file: File, in draft: String, _ place: Place, _ service: MailService) async throws {
        let listed = try await look(at: draft, place, service)
        guard index(of: file, in: place) != nil else { return }
        let doubtful = claim(listed)
        guard let index = index(of: file, in: place) else { return }
        guard !doubtful.contains(file.id) else { throw MailError.server("The draft has more than one file of this name.") }
        let id = entries[index].serverId, isThere = listed.contains { $0.id == id }
        switch (entries[index].state, isThere) {
        case (.unwanted, false): drop(file)
        case (.unwanted, true):
            // Nolla can quit before the answer, and a second try has to mean the same file.
            write()
            do { know(try await service.removeFile(id!, draft: draft, account: place.account).messageId, in: place) } catch {
                // Only the answer may be lost, and the list knows.
                guard try await !look(at: draft, place, service).contains(where: { $0.id == id }) else { throw error }
            }
            guard let index = self.index(of: file, in: place) else { return }
            // Undo can have brought a picture back into the text meanwhile.
            if entries[index].state == .unwanted, !RichText.contentIds(in: text).contains(file.contentId ?? "") { drop(file) } else { isMissing(index) }
        case (_, true): hasStored(index)
        case (_, false): isMissing(index)
        }
    }

    /// Finds out where the draft differs from the message. The draft goes out with everything that is in it, and an
    /// upload or a save that was given up can still have changed it, as another mail app can.
    private func compare(with draft: String, _ service: MailService) async throws {
        let place = self.place, listed = try await look(at: draft, place, service)
        guard place == self.place else { return }
        // Messages kept by 0.2.0 have no ids yet.
        let doubtful = claim(listed), names = Set(entries.filter { doubtful.contains($0.id) }.map(\.name))
        var ids: [UUID: String] = [:]
        for index in entries.indices where entries[index].state == .stored && !listed.contains(where: { $0.id == entries[index].serverId }) {
            ids[entries[index].id] = entries[index].serverId
            (entries[index].state, entries[index].serverId, entries[index].trouble) = (.unsure, nil, "It is no longer in the draft.")
        }
        // The server could give a file another id. Only the same name and size count as the same file here.
        claimExactly(listed)
        for index in entries.indices where entries[index].state == .unsure {
            // Without a match the old id still says best which file it was.
            if entries[index].serverId != nil { hasStored(index) } else { entries[index].serverId = ids[entries[index].id] }
        }
        let held = Set(entries.compactMap(\.serverId))
        strangers = listed.filter { !held.contains($0.id) && !names.contains($0.filename) }.map(Self.file)
        if !isSettled { write() }
    }

    /// The draft does not have a file that is wanted.
    private func isMissing(_ index: Int) {
        guard source(of: entries[index]) != nil else { return lose([entries[index]]) }
        (entries[index].state, entries[index].serverId) = (.waiting, nil)
    }

    /// Gives files their ids from the draft's list, and returns those that could be any of several.
    private func claim(_ listed: [MailService.DraftFile]) -> Set<UUID> {
        claimExactly(listed)
        var doubtful: Set<UUID> = []
        match(listed) { file, free in
            let named = free.filter { $0.filename == file.name }
            if named.count > 1 { doubtful.insert(file.id) }
            return named.count == 1 ? named[0] : nil
        }
        return doubtful
    }

    private func claimExactly(_ listed: [MailService.DraftFile]) {
        match(listed) { file, free in
            free.first { $0.id == file.id.uuidString.lowercased() } ?? free.first { file.contentId != nil && $0.contentId == file.contentId }
                ?? free.first { $0.filename == file.name && $0.size == file.size }
        }
    }

    /// Looks for each file without an id among those that no other file has. One to be removed has to be the very file, since
    /// another app can have added one of the same name. So has one that can be sent again, on Gmail, which keeps Nolla's id.
    private func match(_ listed: [MailService.DraftFile], _ find: (File, [MailService.DraftFile]) -> MailService.DraftFile?) {
        for (index, file) in entries.enumerated() where file.serverId == nil && file.state != .waiting {
            let taken = Set(entries.compactMap(\.serverId)), free = listed.filter { !taken.contains($0.id) && !dropped.contains($0.id) }
            let isKnown = file.state == .unwanted || (isGmail && sources[file.id] != nil)
            entries[index].serverId = (isKnown ? free.first { $0.id == file.id.uuidString.lowercased() } : find(file, free))?.id
        }
    }

    private var isGmail: Bool { app.accounts.first { $0.id == accountId }?.account.provider == "google" }

    // MARK: Sending

    /// Returns true when the message is on its way and the window can close. Nobody sees the message when it is
    /// `unattended`, so it then has to be whole.
    func send(despiteWarning: Bool = false, unattended: Bool = false) async -> Bool {
        guard ready, !sending, !(unattended && !lost.isEmpty) else { return false }
        sending = true
        defer {
            sending = false
            // It stopped the timer, and the message is still here.
            if dirty, !closed { saveSoon() }
        }
        let known = to
        let limit = Task { [replyAddress, patience] in
            try await Task.sleep(for: patience)
            replyAddress?.cancel()
        }
        if replyAddress != nil { note = "Checking where replies go" }
        await replyAddress?.value
        replyAddress = nil
        note = ""
        limit.cancel()
        guard to == known else { return await fail("The sender wants replies at \(to). Check the address, and send again.") }
        let all = Address.list(to) + Address.list(cc) + Address.list(bcc)
        guard !all.isEmpty else { return await fail("Add a recipient first.") }
        if let wrong = all.first(where: { !Address.isValid($0) }) { return await fail("“\(wrong)” is not a complete email address.") }
        if !despiteWarning, mayBeWrongSender {
            return await question("Your other addresses could not be loaded, so this goes out from \(sender.email).")
        }
        // The subject of an answer is somebody else's text.
        let written = (subject.contains(Self.answerMark) ? "" : subject + "\n") + text.string
        if !despiteWarning, let found = SendWarning.find(in: written, hasFiles: !attached.isEmpty) {
            return await question(found)
        }
        if let sendAt, sendAt < .now { return await fail("The time to send has passed. Choose a new one.") }
        if let remindAt, remindAt <= sendAt ?? .now { return await fail("The reminder has to come after the message is sent.") }
        // The user has read about these and presses Send again.
        entries += strangers.map { file in
            var file = file
            file.state = .unwanted
            return file
        }
        strangers = []
        matchPictures()
        settle()
        saveTimer?.cancel()
        let session = sessionId, timed = sendAt != nil || remindAt != nil
        /// Why the message cannot go out as the window shows it. Strangers are named whatever else there is.
        func obstacle() -> String? {
            let reasons = [firstObstacle(), strangers.isEmpty ? nil : strangersText].compactMap(\.self)
            return reasons.isEmpty ? nil : reasons.joined(separator: " ")
        }
        func firstObstacle() -> String? {
            // A draft that is gone took its files along, and its message may be out already.
            defer { lost = [] }
            guard sessionId == session else { return "The earlier draft is gone, and may have been sent. Look in Sent before you send again. \(lost.isEmpty ? "" : lossText)" }
            guard lost.isEmpty else { return lossText }
            let late = files.filter { $0.state != .stored }
            if let file = late.first(where: { $0.trouble != nil }) ?? late.first {
                return "\(file.name) is not attached yet: \(file.trouble ?? "It is on its way.") Press Send to try again, or \(attached.contains { $0.id == file.id } ? "remove it" : "delete it from the text")."
            }
            // Without files the message carries all of itself. Otherwise the draft goes out, with everything that is in it.
            if !files.isEmpty || timed || request.kind == .draft, let file = entries.first(where: { $0.state == .unwanted }) {
                return "\(file.name), which you removed, is still in the draft: \(file.trouble ?? "It is being removed.") Press Send to try again, or copy the text to a new message."
            }
            let missing = Set(RichText.contentIds(in: text)).subtracting(files.compactMap(\.contentId))
            return missing.isEmpty ? nil : "An image in the text did not reach the server. Delete it and add it again."
        }
        do {
            // A draft from before this session has to be saved once, so the server knows which one this send replaces.
            if draftId != nil || timed { dirty = true }
            _ = try? await lastSave?.value
            guard !(unattended && !lost.isEmpty) else { return false }
            if let reason = obstacle() { return await fail(reason) }
            if draftId != nil || timed {
                do { try await save() } catch where !timed && files.isEmpty && request.kind != .draft && Self.isAway(error) {
                    // The message carries all of itself, so it can wait in the queue. The server then removes the draft.
                }
            }
            if let reason = obstacle() { return await fail(reason) }
            if mail.providerDraftId != nil || timed, let draftId, let service = app.service {
                try await compare(with: draftId, service)
                if let reason = obstacle() { return await fail(reason) }
            }
            var message = mail
            let reopen = { [self] in
                var again = request
                again.id = UUID()
                again.kind = .undone
                // Neither the queue nor, perhaps, the server has it any more.
                (isOut, dirty) = (false, true)
                Self.undone[again.id] = self
                app.openComposer(again)
            }
            if timed {
                // The server sends the draft itself when the time comes, so it has to know which one.
                message.providerDraftId = draftId
                do { try await app.schedule(message, request: laterRequest, sendAt: sendAt, remindAt: remindAt, account: accountId, reopen: reopen) } catch {
                    guard case MailError.server(let text) = error else {
                        laterUnclear = true
                        throw error
                    }
                    guard laterUnclear else { throw error }
                    (laterRequest, laterUnclear) = (UUID().uuidString.lowercased(), false)
                    throw MailError.server("The first try may have worked. Look in Send Later and in Sent before you send this again. (\(text))")
                }
                (laterRequest, laterUnclear) = (UUID().uuidString.lowercased(), false)
                // What was written during the request has made a copy again.
                forget()
            } else {
                // The engine drops this copy when the message has gone out. Another one would say that it has not.
                write()
                isOut = true
                try await app.send(message, account: accountId, reopen: reopen)
            }
            dirty = false
            return true
        } catch {
            (isOut, dirty) = (false, true)
            if closed { return await fail(error.localizedDescription) }
            app.show(error)
            return false
        }
    }

    /// Whether an error says that the server could not be reached, and nothing about the message.
    private static func isAway(_ error: any Error) -> Bool {
        if case MailError.paused = error { true } else { error is URLError }
    }

    private func fail(_ text: String) async -> Bool {
        var text = text
        if closed {
            // The user has closed the window and believes that the message went out.
            _ = try? await lastSave?.value
            text = "“\(title)” was not sent. It is \(dirty || !isSettled ? "only on this \(Platform.device), above the list of mail" : "in Drafts"). \(text)"
        }
        app.show(Toast(text: text, isError: true))
        return false
    }

    /// Asks before sending, in the window if there still is one.
    private func question(_ text: String) async -> Bool {
        guard !closed else { return await fail(text) }
        warning = text
        return false
    }
}

enum DeliveryTimes {
    static func remind(after start: Date) -> [(String, Date)] {
        [(1, "After a Day"), (3, "After 3 Days"), (7, "After a Week")].map { ($0.1, Calendar.current.date(byAdding: .day, value: $0.0, to: start)!) }
    }

    static func send(now: Date = .now, calendar: Calendar = .current) -> [(String, Date)] {
        func at(_ hour: Int, days: Int) -> Date { calendar.date(bySettingHour: hour, minute: 0, second: 0, of: calendar.date(byAdding: .day, value: days, to: now)!)! }
        let monday = (9 - calendar.component(.weekday, from: now)) % 7
        var all = [("In an Hour", now + 3600), ("In 3 Hours", now + 3 * 3600), ("Tomorrow Morning", at(8, days: 1)), ("Tomorrow Afternoon", at(13, days: 1))]
        if monday != 1 { all.append(("Monday Morning", at(8, days: monday == 0 ? 7 : monday))) }
        return all
    }
}

extension ComposeModel.File {
    /// Messages kept by 0.2.0 have only the first three, of files that were in the draft.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // The draft's list has a word for a file without a name.
        let known = try values.decode(String.self, forKey: .name)
        name = known.isEmpty ? "attachment" : known
        size = try values.decode(Int.self, forKey: .size)
        contentId = try values.decodeIfPresent(String.self, forKey: .contentId)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        type = try values.decodeIfPresent(String.self, forKey: .type) ?? "application/octet-stream"
        serverId = try values.decodeIfPresent(String.self, forKey: .serverId)
        state = try values.decodeIfPresent(State.self, forKey: .state) ?? .stored
        trouble = try values.decodeIfPresent(String.self, forKey: .trouble)
    }
}
