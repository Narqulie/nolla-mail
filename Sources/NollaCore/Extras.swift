import Foundation

// The calls behind sender actions, scheduled mail, tabs, labels and invitations.

public struct Signature: Codable, Hashable, Sendable, Identifiable {
    public var id, name, signatureHtml: String
}

/// An address the account may send from.
public struct SendAs: Codable, Hashable, Sendable {
    public var email: String
    public var name: String?
    public var isDefault: Bool
    public var signature: String?
    public var header: String {
        guard let name, !name.isEmpty, name != email else { return email }
        let safe = name.filter { !"\"\\\r\n".contains($0) }
        return "\"\(safe)\" <\(email)>"
    }
}

/// What one mailbox signs with. The server cannot save it, so it stays on this device.
public struct SignatureChoice: Codable, Sendable, Equatable {
    public enum Source: String, Codable, Sendable { case server, own, none }
    public var source = Source.server
    /// The signature written here, as HTML.
    public var own = ""
    public var onReplies = true
    public init() {}
}

/// A text the user has saved in Inbox Zero, to put into messages.
public struct Snippet: Codable, Hashable, Sendable, Identifiable {
    public var id, shortcut, content: String

    /// The text for a message to these people. What is not known about the first of them stays as a blank.
    public func text(for recipients: String) -> String {
        guard let first = Address.list(recipients).first.map(Address.init), !first.email.isEmpty else { return content }
        let known = ["email": first.email, "name": first.name, "first_name": first.name.split(separator: " ").first.map(String.init) ?? ""]
        return content.replacing(/(?i)\{(email|name|first_name)\}/) { match in
            let value = known[match.1.lowercased()] ?? ""
            return value.isEmpty ? String(match.0) : value
        }
    }
}

/// Who the user can write as: addresses and signatures. The last ones are kept, so a message can be started without the server.
public struct Identity: Codable, Sendable, Equatable {
    public var addresses: [SendAs]
    /// The default signature, empty when there is none.
    public var signature: String
    public var signatures: [Signature]
    /// Nil when the server did not give them.
    public var snippets: [Snippet]?
}

public struct ScheduledMail: Decodable, Hashable, Sendable, Identifiable {
    public var id, status: String
    public var sendAt: String
    public var to, subject, error: String?
    public var draftMessageIds: [String]?
    public var date: Date? { try? Date(sendAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
    public var failed: Bool { ["FAILED", "BLOCKED_AUTH", "UNCERTAIN"].contains(status) }
    public var canRetry: Bool { ["FAILED", "BLOCKED_AUTH"].contains(status) }
    public var canCancel: Bool { ["PENDING", "FAILED", "BLOCKED_AUTH"].contains(status) }
}

public struct SplitPreset: Decodable, Hashable, Sendable, Identifiable {
    public var presetId, name: String
    public var description: String?
    public var added: Bool
    /// Set when adding the tab would also turn on one of the server's AI rules.
    public var createsSystemType: String?
    public var id: String { presetId }
}

public struct Folder: Decodable, Hashable, Sendable, Identifiable {
    public var id, displayName: String
    public var childFolders: [Folder]?
}

public struct Unsubscribe: Sendable {
    /// Pages and addresses from the List-Unsubscribe header, web pages first.
    public let links: [URL]
    let header: String?

    init(header: String?) {
        self.header = header
        let all = (header ?? "").matches(of: /<\s*([^<>\s]+)\s*>/).compactMap { URL(string: String($0.1)) }
        links = all.filter { ["http", "https"].contains($0.scheme?.lowercased()) } + all.filter { $0.scheme?.lowercased() == "mailto" }
    }
}

/// Whether new mail from a sender skips the inbox.
public enum AutoArchive: Sendable {
    /// `filter` is one in the mailbox that the user made. The server would delete it, and it can be about less than all of the sender's mail.
    case off, on, filter
}

extension MailService {
    // MARK: Senders

    /// How the sender of a message can be unsubscribed from. No links means they can only be blocked.
    public func unsubscribeOptions(for message: Message) async throws -> Unsubscribe {
        Unsubscribe(header: try await header("list-unsubscribe", of: message))
    }

    /// The server asks the sender to stop. False means it could not, and the user has to finish on the sender's page.
    public func unsubscribe(from email: String, _ options: Unsubscribe, account: String) async throws -> Bool {
        struct Answer: Decodable { struct Result: Decodable { var success: Bool }; var unsubscribe: Result }
        let answer: Answer = try await server.send("POST", "/api/user/senders/unsubscribe", account: account,
                                                   body: Server.json(["senderEmail": email, "listUnsubscribeHeader": options.header ?? NSNull()]))
        return answer.unsubscribe.success
    }

    private struct SenderStats: Decodable {
        struct Sender: Decodable {
            struct Filter: Decodable {}
            var name: String
            var autoArchived: Filter?
            var status: String?
            var state: AutoArchive { status == "AUTO_ARCHIVED" ? .on : autoArchived != nil ? .filter : .off }
        }
        var newsletters: [Sender]?
        var searchedSenderStatus: String?
    }

    /// What becomes of new mail from the sender.
    public func autoArchive(of email: String, account: String) async throws -> AutoArchive {
        let stats: SenderStats = try await server.get("/api/user/stats/newsletters", account: account, query: [
            "search": email, "orderBy": "emails", "orderDirection": "desc", "includeMissingUnsubscribe": "true", "types": "", "limit": "10",
        ])
        return stats.searchedSenderStatus == "AUTO_ARCHIVED" ? .on : stats.newsletters?.first { $0.name.lowercased() == email.lowercased() }?.state ?? .off
    }

    /// The auto-archived senders the server has mail from in its statistics, which can lack some.
    public func autoArchivedSenders(account: String) async throws -> [(email: String, state: AutoArchive)] {
        let stats: SenderStats = try await server.get("/api/user/stats/newsletters", account: account, query: ["filters": "autoArchived", "includeMissingUnsubscribe": "true", "types": ""])
        return (stats.newsletters ?? []).map { ($0.name, $0.state) }
    }

    public func setAutoArchive(_ on: Bool, for email: String, account: String) async throws {
        _ = try await server.data("POST", "/api/user/senders/status", account: account,
                                  body: Server.json(["senderEmail": email, "status": on ? "AUTO_ARCHIVED" : NSNull()]))
    }

    // MARK: Scheduled mail

    /// Hands a saved draft to the server, to send at a time or to bring back when nobody answers. Returns its id.
    /// The server takes a repeated `request` for the same job.
    public func schedule(_ mail: OutgoingMail, request: String, sendAt: Date?, remindAt: Date?, account: String) async throws -> String {
        guard let draft = mail.providerDraftId else { throw MailError.server("Save the draft before you schedule it.") }
        struct Answer: Decodable { var id: String }
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        var email: [String: Any] = [
            "providerDraftId": draft, "to": mail.to.joined(separator: ", "), "cc": mail.cc.joined(separator: ", "),
            "bcc": mail.bcc.joined(separator: ", "), "subject": mail.subject, "messageHtml": mail.html + mail.quotedHtml,
        ]
        email["from"] = mail.from
        let answer: Answer = try await server.send("POST", "/api/user/scheduled-emails", account: account, body: Server.json([
            "clientMutationId": request, "threadId": mail.replyToThreadId ?? NSNull(), "messageIds": [String](),
            // The server takes no more than 50.
            "email": email, "draftMessageIds": Array(mail.draftMessageIds.suffix(50)),
            "sendAt": sendAt?.formatted(format) ?? NSNull(), "remindAt": remindAt?.formatted(format) ?? NSNull(),
        ]))
        await wake(account)
        return answer.id
    }

    public func scheduledMail(account: String) async throws -> [ScheduledMail] {
        struct Answer: Decodable { var scheduledEmails: [ScheduledMail] }
        let answer: Answer = try await server.get("/api/user/scheduled-emails", account: account)
        return answer.scheduledEmails
    }

    public func cancelScheduled(_ id: String, account: String) async throws {
        _ = try await server.data("DELETE", "/api/user/scheduled-emails/\(id.urlPath)", account: account)
    }

    public func retryScheduled(_ id: String, account: String) async throws {
        _ = try await server.data("POST", "/api/user/scheduled-emails/\(id.urlPath)/retry", account: account, body: Data("{}".utf8))
    }

    // MARK: Writing

    /// Asks the server who the user can write as, and keeps the answer.
    @discardableResult
    public func refreshIdentity(account: String) async throws -> Identity {
        var (identity, problem) = await askIdentity(account: account)
        if let problem { throw problem }
        if identity.snippets == nil { identity.snippets = try await database.identity(account: account)?.snippets }
        try await database.setIdentity(identity, account: account)
        return identity
    }

    /// The addresses and the signatures come apart. Without one of them the other is still of use, but is not kept.
    public func askIdentity(account: String) async -> (known: Identity, problem: (any Error)?) {
        struct Signed: Decodable { var signatureHtml: String?; var signatures: [Signature]? }
        struct Addresses: Decodable { var addresses: [SendAs] }
        async let signed: Signed = server.get("/api/user/signature", account: account)
        struct Saved: Decodable { var snippets: [Snippet] }
        async let addressed: Addresses = server.get("/api/user/send-as", account: account)
        async let saved: Saved = server.get("/api/user/snippets", account: account)
        var known = Identity(addresses: [], signature: "", signatures: []), problem: (any Error)?
        do { let answer = try await signed; (known.signature, known.signatures) = (answer.signatureHtml ?? "", answer.signatures ?? []) } catch { problem = error }
        do { known.addresses = try await addressed.addresses } catch { problem = error }
        // An older server has none, which is no reason to do without the rest.
        known.snippets = try? await saved.snippets
        return (known, problem)
    }

    // MARK: Tabs, labels, folders

    public func splitPresets(account: String) async throws -> [SplitPreset] {
        struct Answer: Decodable { var presets: [SplitPreset] }
        let answer: Answer = try await server.get(splitsPath(account) + "/presets", account: account, query: ["protocolVersion": "\(mailProtocolVersion)"])
        return answer.presets
    }

    public func addSplit(preset: String, account: String) async throws {
        try await save(try await server.mail("splits", account: account, ["presetId": preset]), account: account)
        try? await refreshSettings()
    }

    /// Creates the tab when it has no id yet.
    public func saveSplit(id: String?, name: String, matchAll: Bool, filters: [Split.Condition], account: String) async throws {
        let body: [String: Any] = ["name": name, "matchAll": matchAll, "filters": filters.map { ["kind": $0.kind, "value": $0.value ?? NSNull()] as [String: Any] }]
        let path = id.map { "splits/\($0.urlPath)" } ?? "splits"
        try await save(try await server.mail(path, method: id == nil ? "POST" : "PATCH", account: account, body), account: account)
    }

    public func deleteSplit(_ id: String, account: String) async throws {
        let data = try await server.data("DELETE", splitsPath(account) + "/\(id.urlPath)", account: account, query: ["protocolVersion": "\(mailProtocolVersion)"])
        try await save(try JSONDecoder().decode(SplitsResponse.self, from: data), account: account)
    }

    public func reorderSplits(_ ids: [String], account: String) async throws {
        try await save(try await server.mail("splits/reorder", account: account, ["ids": ids]), account: account)
    }

    private func splitsPath(_ account: String) -> String { "/api/mail/v1/accounts/\(account)/splits" }

    private func save(_ answer: SplitsResponse, account: String) async throws {
        try await database.setSplits(answer.splits, account: account)
    }

    public func createLabel(_ name: String, account: String) async throws {
        _ = try await server.data("POST", "/api/labels/create", account: account, body: Server.json(["name": name]))
        try await refreshLabels(account)
    }

    public func labelId(_ name: String, account: String) async throws -> String? {
        let labels: LabelsResponse = try await server.get("/api/labels", account: account)
        return labels.labels.first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }?.id
    }

    /// Outlook's folders, with subfolders after their parent.
    public func folders(account: String) async throws -> [Folder] {
        let all: [Folder] = try await server.get("/api/user/folders", account: account)
        func flat(_ folders: [Folder], _ prefix: String) -> [Folder] {
            folders.flatMap { folder in
                let name = prefix + folder.displayName
                return [Folder(id: folder.id, displayName: name)] + flat(folder.childFolders ?? [], name + " / ")
            }
        }
        return flat(all, "")
    }

    // MARK: Invitations

    public func invitation(in message: Message) async throws -> Invitation? {
        struct Answer: Decodable { var invitation: Invitation? }
        let answer: Answer = try await server.get("/api/messages/calendar-invitation", account: message.accountId, query: ["messageId": message.id])
        return answer.invitation
    }

    /// Mails the answer to the organiser, as Inbox Zero does for accounts without a connected calendar.
    public func answer(_ response: Invitation.Response, to invitation: Invitation, file: Attachment, in message: Message, as main: String) async throws {
        let calendar = String(decoding: try await attachment(file, of: message), as: UTF8.self)
        // The invitation can have gone to another address of the user, and the organiser's calendar knows only that one.
        let own = (try? await database.identity(account: message.accountId))??.addresses.map(\.email) ?? []
        let email = CalendarReply.invited(in: calendar).first { invited in ([main] + own).contains { $0.lowercased() == invited.lowercased() } } ?? main
        guard let reply = CalendarReply.make(for: calendar, attendee: email, response: response) else {
            throw MailError.server("This invitation cannot be answered from here. Open it in your calendar.")
        }
        var mail: [String: Any] = [
            "to": invitation.organizer, "subject": "\(response.title): \(invitation.title)",
            "messageHtml": "<p>\(HTML.escape(email)): \(response.title.lowercased()).</p>",
            "attachments": [["filename": "reply.ics", "content": Data(reply.utf8).base64EncodedString(),
                             "contentType": "text/calendar; method=REPLY; charset=UTF-8"]],
        ]
        if email != main { mail["from"] = email }
        _ = try await server.data("POST", "/api/messages/send", account: message.accountId, body: Server.json(mail))
    }

    /// A header the sync API leaves out, from the full conversation.
    public func header(_ name: String, of message: Message) async throws -> String? {
        struct Response: Decodable {
            struct Thread: Decodable { var messages: [Item] }
            struct Item: Decodable { var id: String; var headers: [String: Lenient] }
            var thread: Thread
        }
        let response: Response = try await server.get("/api/threads/\(message.threadId.urlPath)", account: message.accountId)
        return response.thread.messages.first { $0.id == message.id }?.headers[name]?.string
    }
}

public struct Invitation: Decodable, Hashable, Sendable {
    public enum Response: String, CaseIterable, Sendable {
        case accepted, tentative, declined
        public var title: String { switch self { case .accepted: "Accepted"; case .tentative: "Maybe"; case .declined: "Declined" } }
    }
    public var title, organizer: String
    public var recurring, allDay: Bool
    public var start, end: String?
    public var location, conferenceUrl, response: String?

    /// An instant, a time without a zone, or only a day.
    public static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        for fraction in [true, false] {
            if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: fraction)) { return date }
        }
        if text.count > 10, let local = try? Date(text, strategy: Date.ISO8601FormatStyle(timeZone: .current).year().month().day().time(includingFractionalSeconds: false)) { return local }
        return SearchQuery.date(String(text.prefix(10)))
    }
}

/// The iCalendar answer to an invitation (RFC 5546 REPLY).
enum CalendarReply {
    static func make(for calendar: String, attendee: String, response: Invitation.Response, now: Date = .now) -> String? {
        let lines = lines(of: calendar)
        guard let start = lines.firstIndex(of: "BEGIN:VEVENT"), let end = lines.firstIndex(of: "END:VEVENT"), start < end,
              lines.filter({ $0 == "BEGIN:VEVENT" }).count == 1, lines.contains("METHOD:REQUEST"),
              attendee.wholeMatch(of: /[^\s:;,"<>]+@[^\s:;,"<>]+/) != nil else { return nil }
        // Alarms inside the event have properties of the same names.
        var depth = 0
        let event = lines[(start + 1)..<end].filter { line in
            if line.hasPrefix("BEGIN:") { depth += 1 }
            defer { if line.hasPrefix("END:") { depth -= 1 } }
            return depth == 0
        }
        let kept: Set = ["UID", "ORGANIZER", "SEQUENCE", "DTSTART", "DTEND", "DURATION", "RECURRENCE-ID", "SUMMARY"]
        let copied = event.filter { kept.contains(String($0.prefix { $0 != ":" && $0 != ";" }).uppercased()) }
        guard copied.contains(where: { $0.hasPrefix("UID") }), copied.contains(where: { $0.hasPrefix("ORGANIZER") }) else { return nil }
        var zones: [String] = []
        if let first = lines.firstIndex(of: "BEGIN:VTIMEZONE"), let last = lines.lastIndex(of: "END:VTIMEZONE"), first < last { zones = Array(lines[first...last]) }
        let stamp = now.formatted(Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted))
        let status = response == .tentative ? "TENTATIVE" : response.rawValue.uppercased()
        let result = ["BEGIN:VCALENDAR", "PRODID:-//Nolla//EN", "VERSION:2.0", "METHOD:REPLY"] + zones + ["BEGIN:VEVENT"] + copied
            + ["DTSTAMP:\(stamp)", "ATTENDEE;PARTSTAT=\(status):mailto:\(attendee)", "END:VEVENT", "END:VCALENDAR"]
        return result.map(fold).joined(separator: "\r\n") + "\r\n"
    }

    private static func lines(of calendar: String) -> [String] {
        // Long lines continue on the next one after a space or tab.
        // CRLF is one character to Swift, so it is made plain first.
        calendar.replacingOccurrences(of: "\r\n", with: "\n").replacing(/\n[ \t]/, with: "").split(whereSeparator: \.isNewline).map(String.init)
    }

    /// The addresses that were invited.
    static func invited(in calendar: String) -> [String] {
        lines(of: calendar).compactMap { line in
            guard line.uppercased().hasPrefix("ATTENDEE"), let start = line.range(of: "mailto:", options: [.caseInsensitive, .backwards]) else { return nil }
            return String(line[start.upperBound...])
        }
    }

    /// Lines may hold 75 bytes.
    private static func fold(_ line: String) -> String {
        var result = "", width = 0
        for char in line {
            if width + char.utf8.count > 74 { result += "\r\n "; width = 1 }
            result.append(char)
            width += char.utf8.count
        }
        return result
    }
}

/// Finds the code in a sign-in message, so it can be copied from a notification.
public enum LoginCode {
    private static let purposes: Set = ["verification", "verify", "security", "login", "signin", "authentication", "confirmation", "confirm", "access", "temporary", "onetime", "twofactor", "2fa", "logging", "signing"]
    private static let finnish = ["vahvistus", "kertakäyttö", "kirjautumis", "turva", "todennus", "tunnistautumis"]

    /// Whether a subject says that the mail brings a code: a word for one, close to a word for what it opens.
    public static func isAnnounced(in subject: String) -> Bool {
        var text = subject.lowercased()
        for (parts, whole) in [("one[- ]time", "onetime"), ("two[- ]factor", "twofactor"), ("sign[- ]in", "signin"), ("log[- ]in", "login")] {
            text = text.replacingOccurrences(of: parts, with: whole, options: .regularExpression)
        }
        let words = text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        for (index, word) in words.enumerated() {
            switch word {
            case "otp": return true
            // A password is news of another kind, unless it works once.
            case "password": if index > 0, ["onetime", "temporary"].contains(words[index - 1]) { return true }
            case "code", "pin", "passcode":
                if !purposes.isDisjoint(with: words[max(0, index - 2)..<index]) { return true }
                // "Your code for signing in", "PIN to confirm your login"
                if words.dropFirst(index + 1).first.map({ ["for", "to"].contains($0) }) == true, !purposes.isDisjoint(with: words.dropFirst(index + 2).prefix(3)) { return true }
            default: if word.contains("koodi"), finnish.contains(where: word.hasPrefix) { return true }
            }
        }
        return false
    }

    public static func find(subject: String, preview: String) -> String? {
        guard isAnnounced(in: subject) else { return nil }
        return code(in: subject) ?? code(in: preview)
    }

    /// The first word that can be a code. Prices, times, dates and phone numbers have signs in them, or number neighbours.
    private static func code(in text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).map { word -> String in
            // "Code:123456" is one word. A time such as 12:30 is not taken apart.
            let end = word.lastIndex(of: ":").flatMap { colon in word[..<colon].last?.isLetter == true ? word[word.index(after: colon)...] : nil } ?? word
            return end.trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?()[]<>*\"'“”’"))
        }
        func isDigits(_ word: String, _ lengths: ClosedRange<Int>) -> Bool { lengths.contains(word.count) && word.allSatisfy { ("0"..."9").contains($0) } }
        func hasNumber(_ index: Int) -> Bool { words.indices.contains(index) && words[index].contains(where: \.isNumber) && words[index].allSatisfy { !$0.isLetter } }
        for (index, word) in words.enumerated() {
            // "482 913"
            if isDigits(word, 3...4), words.indices.contains(index + 1), isDigits(words[index + 1], 3...4), word.count == words[index + 1].count, !hasNumber(index - 1), !hasNumber(index + 2) {
                return word + words[index + 1]
            }
            if hasNumber(index), hasNumber(index - 1) || hasNumber(index + 1) { continue }
            // "482-913", and "G-482913" with the sender's letter
            let parts = word.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2 {
                if isDigits(parts[0], 3...4), isDigits(parts[1], 3...4) { return parts.joined() }
                if (1...3).contains(parts[0].count), parts[0].allSatisfy(\.isUppercase), isDigits(parts[1], 4...8) { return parts[1] }
            }
            if isDigits(word, 4...8) {
                if word.count == 4, let year = Int(word), (1900..<2100).contains(year) { continue }
                return word
            }
            let isMixed = word.contains(where: \.isNumber) && word.contains(where: \.isLetter)
            if (6...8).contains(word.count), isMixed, word.allSatisfy({ $0.isASCII && ($0.isNumber || $0.isUppercase) }) { return word }
        }
        return nil
    }
}

/// What to ask about before a message goes out.
public enum SendWarning {
    /// Finnish, English, Swedish and German words that promise a file.
    private static let words: Set = ["liite", "liitän", "liitin", "liitimme", "enclosed", "bilaga", "bilagan", "bilagor", "anbei", "anhang"]
    private static let beginnings = ["liitteen", "liitteek", "liitteet", "oheis", "ohessa", "attach", "bifoga"]

    public static func find(in text: String, hasFiles: Bool) -> String? {
        if !hasFiles, text.lowercased().split(whereSeparator: { !$0.isLetter }).contains(where: { word in words.contains(String(word)) || beginnings.contains(where: word.hasPrefix) }) {
            return "The message speaks of a file, but there is none."
        }
        // "[name]" from a template. A number in brackets is a footnote.
        if let blank = text.firstMatch(of: /\[(\p{L}[^\[\]\v]{0,39})\]/) {
            return "There is a blank to fill in: [\(blank.1)]"
        }
        // From a snippet, when nothing is known about the recipient.
        if let blank = text.firstMatch(of: /(?i)\{(email|name|first_name)\}/) { return "There is a blank to fill in: \(blank.0)" }
        return nil
    }
}

// MARK: - Bundles

/// A row of the inbox: one conversation, or a bundle that opens to show its own.
public enum ListRow: Identifiable, Hashable, Sendable {
    case thread(ThreadSummary, inBundle: Bool)
    case bundle(Group, open: Bool)

    public struct Group: Hashable, Sendable {
        public var id, name: String
        public var threads: [ThreadSummary]
        public var unread: Int { threads.count { $0.unread } }
    }

    /// A bundle can be selected like a conversation, so its id has the same form. No account has an empty id.
    public var id: ThreadID {
        switch self {
        case .thread(let thread, _): thread.id
        case .bundle(let group, _): ThreadID(accountId: "", threadId: group.id)
        }
    }

    /// The conversations behind the row.
    public var threads: [ThreadSummary] {
        switch self {
        case .thread(let thread, _): [thread]
        case .bundle(let group, _): group.threads
        }
    }

    /// Folds bundled tabs, then other senders with several conversations. A bundle sits where its newest mail would.
    public static func fold(_ threads: [ThreadSummary], tabs: Bool, senders: Bool, open: Set<String>, own: Set<String>) -> [ListRow] {
        func target(_ thread: ThreadSummary) -> (id: String, name: String)? {
            if thread.standsAlone { return nil }
            if tabs, let name = thread.bundle { return ("tab:\(name)", name) }
            // Mail the user has answered is a conversation, not a feed.
            guard senders, !thread.messages.contains(where: { $0.sent || $0.draft || own.contains(Address($0.sender).email.lowercased()) }) else { return nil }
            let sender = Address(thread.newest.sender)
            return sender.email.isEmpty ? nil : ("sender:\(thread.id.accountId):\(sender.email.lowercased())", sender.display)
        }
        let targets = threads.map(target)
        var groups: [String: Group] = [:]
        for (thread, target) in zip(threads, targets) {
            guard let target else { continue }
            groups[target.id, default: Group(id: target.id, name: target.name, threads: [])].threads.append(thread)
        }
        var rows: [ListRow] = [], placed: Set<String> = []
        for (thread, target) in zip(threads, targets) {
            guard let target, let group = groups[target.id], group.threads.count > 1 else {
                rows.append(.thread(thread, inBundle: false))
                continue
            }
            guard placed.insert(target.id).inserted else { continue }
            let isOpen = open.contains(target.id)
            rows.append(.bundle(group, open: isOpen))
            if isOpen { rows += group.threads.map { .thread($0, inBundle: true) } }
        }
        return rows
    }
}
