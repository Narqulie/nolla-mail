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
    /// A message this Mac kept because the server does not have it.
    var kept: KeptMessage?

    init(kept: KeptMessage) { (self.kept, accountId) = (kept, kept.accountId) }
    init(accountId: String?, to: String = "") { (self.accountId, self.to) = (accountId, to) }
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
    struct File: Identifiable { let id = UUID(); var name: String; var size: Int; var contentId: String?; var uploading = false }

    /// What it takes to open a message again.
    private struct Kept: Codable {
        /// `id` is the one in the draft, when it is known. `removed` means the draft may still have it, against the user's wish.
        struct File: Codable { var name: String; var size: Int; var contentId, id: String?; var removed: Bool? }
        var request: ComposeRequest
        var to, cc, bcc, subject, html, signature, quote: String
        var alias: SendAs?
        var sendAt, remindAt: Date?
        var draftId: String?
        var draftMessageIds: Set<String>
        var files: [File]
    }

    /// An address to send from: an account, or one of its aliases.
    struct Sender: Hashable { var accountId, email: String }

    private(set) var accountId = ""
    private(set) var aliases: [SendAs] = []
    private(set) var signatures: [Signature] = []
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
    private(set) var files: [File] = []
    private(set) var ready = false
    /// Why the message could not be opened.
    private(set) var problem: String?
    private(set) var note = ""
    private(set) var sending = false
    /// A file of the forwarded message did not come along.
    private(set) var incomplete = false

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
    /// The ids of files in the draft, by the ids here.
    @ObservationIgnored private var fileIds: [UUID: String] = [:]
    /// Files the user has taken out, until the server confirms that the draft does not have them any more.
    @ObservationIgnored private var removing: [File] = []
    @ObservationIgnored private var draftId: String?
    @ObservationIgnored private var draftMessageIds: Set<String> = []
    @ObservationIgnored private var dirty = false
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

    var attached: [File] { files.filter { $0.contentId == nil } }
    /// The files of a message are in its draft, which cannot take them to another account.
    private var accountLocked: Bool { request.message != nil || !files.isEmpty || !removing.isEmpty }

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
                (aliases, alias) = ([], nil)
                Task { await loadIdentity(preferring: []) }
            } else {
                alias = aliases.first { $0.email == newValue.email }
                useSignature()
            }
            edited(true)
            // A message that has left one account is nowhere else yet.
            keep()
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
                // Mail to an alias is answered from that alias.
                let message = request.message
                async let identity: Void = loadIdentity(preferring: message.map { $0.sent ? [$0.sender] : $0.recipients + $0.cc } ?? [])
                await identity
                if let message { try await quote(message, service) }
            }
        } catch {
            // An editor without the text would save that emptiness over the real draft.
            problem = error.localizedDescription
            return
        }
        // A kept message brings the ones that were in its text before, too.
        pictures = Set(RichText.contentIds(in: text)).union(request.kept == nil ? [] : files.compactMap(\.contentId).filter { $0.hasSuffix(Self.ownPicture) })
        // Text that came along is not saved anywhere yet.
        dirty = !request.text.isEmpty
        ready = true
        edited(request.kept != nil)
        removing.forEach(erase)
    }

    private func open(_ message: KeptMessage) async throws {
        let kept = try JSONDecoder().decode(Kept.self, from: message.content)
        images = try await database?.images(ofKept: message.id) ?? [:]
        (request, sessionId, accountId) = (kept.request, message.id, message.accountId)
        (draftId, draftMessageIds) = (kept.draftId, kept.draftMessageIds)
        (to, cc, bcc, subject, quote) = (kept.to, kept.cc, kept.bcc, kept.subject, kept.quote)
        showCopies = !cc.isEmpty || !bcc.isEmpty
        text = RichText.read(kept.html, images: images)
        for file in kept.files {
            let known = File(name: file.name, size: file.size, contentId: file.contentId)
            fileIds[known.id] = file.id
            if file.removed == true { removing.append(known) } else { files.append(known) }
        }
        (sendAt, remindAt) = (kept.sendAt, kept.remindAt)
        await loadIdentity(preferring: [])
        (alias, signature) = (kept.alias ?? alias, kept.signature)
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
        guard account == accountId else { return }
        aliases = identity?.addresses ?? []
        (standardSignature, signatures) = (identity?.signature ?? "", identity?.signatures ?? [])
        let addressed = Set(recipients.map { Address($0).email.lowercased() }).subtracting([""])
        alias = aliases.first { addressed.contains($0.email.lowercased()) } ?? aliases.first(where: \.isDefault)
        mayBeWrongSender = aliases.isEmpty && !addressed.isEmpty && !addressed.contains(sender.email.lowercased())
        if request.kind != .draft { useSignature() }
    }

    /// An alias can have a signature of its own in Gmail.
    private func useSignature() {
        signature = alias.flatMap { $0.isDefault ? nil : $0.signature } ?? standardSignature
    }

    private func open(draft message: Message, _ service: MailService) async throws {
        let draft = try await service.draft(for: message)
        let parts = HTML.splitQuote(draft.html ?? HTML.escape(draft.text ?? "").replacingOccurrences(of: "\n", with: "<br>"))
        var images: [String: Data] = [:]
        for file in draft.attachments {
            guard let id = file.contentId, parts.written.contains("cid:\(id)") else { continue }
            images[id] = try await service.attachment(file, of: message)
        }
        await loadIdentity(preferring: [draft.from])
        // A signature stands apart from the text, since the editor keeps only simple styles. A line break follows it before a quote.
        let known = ([standardSignature] + signatures.map(\.signatureHtml) + aliases.compactMap(\.signature)).filter { !$0.isEmpty }
        var written = parts.written
        if let found = known.first(where: { written.hasSuffix("<br>\($0)") || written.hasSuffix("<br>\($0)<br>") }), let start = written.range(of: "<br>\(found)", options: .backwards) {
            signature = found
            written.removeSubrange(start.lowerBound...)
        }
        // Everything has arrived. A draft that is half open would be saved that way.
        draftId = draft.draftId
        draftMessageIds = [message.id]
        self.images = images
        (to, cc, bcc, subject) = (draft.to, draft.cc, draft.bcc, draft.subject)
        showCopies = !cc.isEmpty || !bcc.isEmpty
        text = RichText.read(written, images: images)
        quote = parts.quote
        files = draft.attachments.map { File(name: $0.filename, size: $0.size, contentId: $0.inline ? $0.contentId ?? $0.attachmentId : nil) }
    }

    private func quote(_ message: Message, _ service: MailService) async throws {
        var body = try await service.database.storedBody(message), problem: (any Error)?
        if body == nil {
            do { try await service.loadBody(message) } catch { problem = error }
            body = try await service.database.storedBody(message)
        }
        // A reply stands without its quote. A forward without the message is only a header.
        if request.kind == .forward, body == nil { throw problem ?? MailError.server("The message to forward could not be loaded.") }
        let plain = message.subject.replacing(/^(?i)\s*(re|fwd?|vs|vl)\s*:\s*/, with: "")
        guard request.kind != .forward else {
            subject = "Fwd: \(plain)"
            quote = HTML.forwardQuote(of: message, html: body?.html, text: body?.text)
            // shortcut: files of a forwarded message are fetched and attached again, up to the size limit.
            for file in body?.attachments ?? [] {
                let inText = file.contentId.map { quote.contains("cid:\($0)") } ?? false
                if !attach(name: file.filename, type: file.mimeType, size: file.size, contentId: inText ? file.contentId : nil, { try await service.attachment(file, of: message) }) { incomplete = true }
            }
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
        saveTimer?.cancel()
        saveTimer = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            keep()
            try? await Task.sleep(for: .milliseconds(1500))
            if !Task.isCancelled { try? await save() }
        }
    }

    /// Writes the message to this Mac when the server may not have all of it. It is on disk when this returns.
    func keep() {
        guard dirty else { return }
        write()
    }

    private func write() {
        guard let database = app.service?.database ?? database else { return }
        guard hasContent else { return forget() }
        do {
            let kept = Kept(request: request, to: to, cc: cc, bcc: bcc, subject: subject, html: RichText.html(text), signature: signature, quote: quote,
                            alias: alias, sendAt: sendAt, remindAt: remindAt, draftId: draftId, draftMessageIds: draftMessageIds,
                            files: files.filter { !$0.uploading }.map { .init(name: $0.name, size: $0.size, contentId: $0.contentId, id: fileIds[$0.id]) }
                                + removing.map { .init(name: $0.name, size: $0.size, contentId: $0.contentId, id: fileIds[$0.id], removed: true) })
            let new = Set(RichText.contentIds(in: text)).subtracting(keptImages)
            try database.keep(KeptMessage(id: sessionId, accountId: accountId, subject: subject, content: JSONEncoder().encode(kept)),
                              images: images.filter { new.contains($0.key) })
            keptImages.formUnion(new)
        } catch { app.show(error) }
    }

    private func forget() {
        keptImages = []
        do { try (app.service?.database ?? database)?.forget(sessionId) } catch { app.show(error) }
    }

    private var mail: OutgoingMail {
        let written = RichText.html(text)
        let reply = request.kind == .reply || request.kind == .replyAll
        return OutgoingMail(from: alias.flatMap { $0.isDefault ? nil : $0.header }, to: Address.list(to), cc: Address.list(cc), bcc: Address.list(bcc), subject: subject,
                            html: signature.isEmpty ? written : "\(written)<br>\(signature)", quotedHtml: quote.isEmpty ? "" : "<br>\(quote)",
                            replyToMessageId: reply ? request.message?.id : nil,
                            replyToThreadId: reply || request.kind == .draft ? request.message?.threadId : nil,
                            // An opened draft is sent as it is, since only the draft knows which message it answers.
                            providerDraftId: files.isEmpty && request.kind != .draft ? nil : draftId, sessionId: sessionId, draftMessageIds: Array(draftMessageIds))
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
                if !dirty, number == saves, removing.isEmpty { forget() }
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
        (sessionId, draftId, draftMessageIds, removing) = (UUID().uuidString.lowercased(), nil, [], [])
    }

    /// Writes the draft to the mailbox, as a new one when the old one is gone or its message went out after all.
    private func store(_ service: MailService) async throws {
        var saved: MailService.SavedDraft?
        let session = sessionId, account = accountId, known = draftId
        do { saved = try await service.saveDraft(mail, id: known, account: account) } catch MailError.draftGone {}
        guard session == sessionId else {
            // The message has moved to another account meanwhile. What it knew of is gone already.
            if known == nil, let saved { try await service.discardDraft(saved.draftId, account: account) }
            return
        }
        if saved == nil || saved?.sessionSent == true {
            let old = sessionId
            (sessionId, draftId, draftMessageIds, removing) = (UUID().uuidString.lowercased(), nil, [], [])
            if files.contains(where: { !$0.uploading }) {
                files.removeAll { !$0.uploading }
                app.show(Toast(text: "This is a new message now, without the earlier files. Attach them again if you need them.", isError: true))
            }
            keptImages = []
            write()
            try? database?.forget(old)
            saved = try await service.saveDraft(mail, id: nil, account: accountId)
        }
        draftId = saved?.draftId
        if let id = saved?.messageId { draftMessageIds.insert(id) }
    }

    /// Its window is gone.
    func close(saving: Bool) {
        closed = true
        guard saving else { return app.composing.removeAll { $0 === self } }
        // While the window was open, Undo could have brought them back.
        takeOutUnwanted()
        keep()
        Task {
            try? await save()
            app.composing.removeAll { $0 === self }
            await app.service?.checkForMail()
        }
    }

    func discard() async {
        saveTimer?.cancel()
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
            func finish() { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                app.show(Toast(text: "\(url.lastPathComponent) could not be read.", isError: true))
                finish()
                continue
            }
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            let taken = attach(name: url.lastPathComponent, type: type, size: size, finish: finish) {
                try await Task.detached { try Data(contentsOf: url) }.value
            }
            if !taken { finish() }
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

    /// The end of the content ids that Nolla gives.
    private static let ownPicture = "@nolla"

    /// Puts an image into the draft for use in the text, and returns the id the text refers to it by.
    func attachImage(_ data: Data, name: String, type: String) -> String? {
        guard let data = withoutPlace(data, name: name) else { return nil }
        let id = UUID().uuidString.lowercased() + Self.ownPicture
        images[id] = data
        pictures.insert(id)
        return attach(name: name, type: type, size: data.count, contentId: id) { data } ? id : nil
    }

    @discardableResult
    private func attach(name: String, type: String, size: Int, contentId: String? = nil, finish: @escaping () -> Void = {}, _ read: @escaping () async throws -> Data) -> Bool {
        guard files.reduce(size, { $0 + $1.size }) <= MailService.attachmentLimit else {
            app.show(Toast(text: "\(name) does not fit. Attachments can be 15 MB in total.", isError: true))
            return false
        }
        let file = File(name: name, size: size, contentId: contentId, uploading: true)
        files.append(file)
        // Known before the upload, so that the file can be found also when the answer is lost.
        fileIds[file.id] = file.id.uuidString.lowercased()
        let previous = lastSave
        // Uploads change the draft too, so they wait their turn with the saves.
        let task = Task {
            defer { finish() }
            _ = try? await previous?.value
            guard let service = app.service else { throw MailError.signedOut }
            /// The user has taken it out before it was sent anywhere.
            @MainActor func isUnwanted() -> Bool {
                guard !files.contains(where: { $0.id == file.id }) else { return false }
                removing.removeAll { $0.id == file.id }
                return true
            }
            do {
                guard !isUnwanted() else { return }
                if draftId == nil { try await store(service) }
                let data = try await read()
                guard !isUnwanted() else { return }
                guard let draftId else { throw MailError.draftGone }
                fileIds[file.id] = try await service.attach(data, id: fileIds[file.id]!, filename: name, mimeType: type, contentId: contentId, draft: draftId, account: accountId)
                if let index = files.firstIndex(where: { $0.id == file.id }) { files[index].uploading = false }
            } catch {
                files.removeAll { $0.id == file.id }
                // The server may have it and only its answer was lost.
                if Self.isAway(error), draftId != nil, !removing.contains(where: { $0.id == file.id }) { removing.append(file) }
                if request.kind == .forward { incomplete = true }
                app.show(Toast(text: "\(name) was not attached: \(error.localizedDescription)", isError: true))
                throw error
            }
        }
        lastSave = task
        return true
    }

    /// Takes a file out of the message, also while it is on its way to the draft.
    func remove(_ file: File) {
        files.removeAll { $0.id == file.id }
        removing.append(file)
        edited(true)
        erase(file)
    }

    /// Asks the server to take a file out of the draft.
    private func erase(_ file: File) {
        let previous = lastSave
        lastSave = Task {
            _ = try? await previous?.value
            @MainActor func settle() { removing.removeAll { $0.id == file.id } }
            // Done meanwhile, or wanted again.
            guard removing.contains(where: { $0.id == file.id }) else { return }
            guard let draftId else { return settle() }
            guard let service = app.service else { throw MailError.signedOut }
            do {
                try await service.removeFile(id: fileIds[file.id], name: file.name, size: file.size, contentId: file.contentId, draft: draftId, account: accountId)
                settle()
                // Undo may have brought it back into the text meanwhile. Send then says that it is missing.
                files.removeAll { $0.id == file.id }
            } catch MailError.draftGone { settle() } catch {
                // It is shown again, so the user can decide. A picture has nothing to show, and a closed window nobody to look at it.
                if file.contentId == nil, !closed {
                    settle()
                    var back = file
                    back.uploading = false
                    files.append(back)
                }
                app.show(Toast(text: "\(file.name) could not be removed: \(error.localizedDescription)", isError: true))
                throw error
            }
        }
    }

    /// Takes out what must not go along: pictures deleted from the text, which are still files of the draft and would go
    /// out as attachments, and files that could not be removed before.
    private func takeOutUnwanted() {
        let shown = Set(RichText.contentIds(in: text)), wanted = removing.filter { $0.contentId.map(shown.contains) == true }
        // Undo has brought these back into the text.
        removing.removeAll { file in wanted.contains { $0.id == file.id } }
        files += wanted
        removing.forEach(erase)
        let unused = pictures.subtracting(shown).filter { !(quote + signature).contains("cid:\($0)") }
        for file in files { if let id = file.contentId, unused.contains(id) { remove(file) } }
    }

    // MARK: Sending

    /// Returns true when the message is on its way and the window can close. Nobody sees the message when it is
    /// `unattended`, so it then has to be whole.
    func send(despiteWarning: Bool = false, unattended: Bool = false) async -> Bool {
        guard ready, !sending, !(unattended && incomplete) else { return false }
        sending = true
        defer { sending = false }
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
        guard to == known else { return fail("The sender wants replies at \(to). Check the address, and send again.") }
        let all = Address.list(to) + Address.list(cc) + Address.list(bcc)
        guard !all.isEmpty else { return fail("Add a recipient first.") }
        if let wrong = all.first(where: { !Address.isValid($0) }) { return fail("“\(wrong)” is not a complete email address.") }
        if !despiteWarning, mayBeWrongSender {
            warning = "Your other addresses could not be loaded, so this goes out from \(sender.email)."
            return false
        }
        if !despiteWarning, let found = SendWarning.find(in: subject + "\n" + text.string, hasFiles: !attached.isEmpty) {
            warning = found
            return false
        }
        if let sendAt, sendAt < .now { return fail("The time to send has passed. Choose a new one.") }
        if let remindAt, remindAt <= sendAt ?? .now { return fail("The reminder has to come after the message is sent.") }
        takeOutUnwanted()
        let expected = files.count, session = sessionId
        saveTimer?.cancel()
        do {
            // A draft from before this session has to be saved once, so the server knows which one this send replaces.
            let timed = sendAt != nil || remindAt != nil
            if draftId != nil || timed { dirty = true }
            _ = try? await lastSave?.value
            guard files.count == expected, !files.contains(where: \.uploading), !(unattended && incomplete) else { return false }
            // The draft itself goes out then, with everything that is in it. Why a file is still there has been said.
            guard removing.isEmpty || (files.isEmpty && !timed && request.kind != .draft) else { return false }
            let missing = Set(RichText.contentIds(in: text)).subtracting(files.compactMap(\.contentId))
            guard missing.isEmpty else { return fail("An image in the text did not reach the server. Delete it and add it again.") }
            if draftId != nil || timed {
                do { try await save() } catch where !timed && files.isEmpty && request.kind != .draft && Self.isAway(error) {
                    // The message carries all of itself, so it can wait in the queue. The server then removes the draft.
                }
            }
            // A draft that is gone took its files along, and its message may be out already.
            guard sessionId == session else { return fail("The earlier draft is gone, and may have been sent. Look in Sent, and check the files here, before you send again.") }
            var message = mail
            let reopen = { [self] in
                var again = request
                again.id = UUID()
                again.kind = .undone
                // Neither the queue nor, perhaps, the server has it any more.
                dirty = true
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
                    throw MailError.server("The first try may have worked. Look in Scheduled and in Sent before you send this again. (\(text))")
                }
                (laterRequest, laterUnclear) = (UUID().uuidString.lowercased(), false)
            } else {
                // The engine drops this copy when the message has gone out.
                write()
                try await app.send(message, account: accountId, reopen: reopen)
            }
            dirty = false
            return true
        } catch {
            dirty = true
            app.show(error)
            return false
        }
    }

    /// Whether an error says that the server could not be reached, and nothing about the message.
    private static func isAway(_ error: any Error) -> Bool {
        if case MailError.paused = error { true } else { error is URLError }
    }

    private func fail(_ text: String) -> Bool {
        app.show(Toast(text: text, isError: true))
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
