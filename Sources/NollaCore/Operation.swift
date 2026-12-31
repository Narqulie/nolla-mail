import Foundation
import GRDB

/// Something the user did to messages. Applied on this Mac at once and sent to the server in order.
public enum Change: Codable, Hashable, Sendable {
    case archive, unarchive, trash, restore
    case read(Bool), starred(Bool), spam(Bool)
    case label(id: String, present: Bool)
    case snooze(untilMs: Int64)
    /// Outlook only; Gmail has labels instead of folders.
    case move(folderId: String)
    case discardDraft
    /// Sends the message in the operation's payload; the targets are its saved drafts.
    case send

    var hidesDraft: Bool { self == .discardDraft || self == .send }

    func apply(to fields: inout MessageFields) {
        switch self {
        case .archive:
            fields.roles.remove("inbox")
            fields.snoozedUntilMs = nil
        case .unarchive:
            fields.roles.insert("inbox")
            fields.snoozedUntilMs = nil
        case .restore: fields.roles.remove("trash")
        case .trash:
            fields.roles.subtract(["inbox", "spam"])
            fields.roles.insert("trash")
        case .read(let value): fields.read = value
        case .starred(let value): fields.starred = value
        case .spam(let value):
            if value {
                fields.roles.subtract(["inbox", "trash"])
                fields.roles.insert("spam")
            } else {
                fields.roles.remove("spam")
                fields.roles.insert("inbox")
            }
        case .label(let id, let present):
            fields.labelIds.removeAll { $0 == id }
            if present { fields.labelIds.append(id) }
        case .snooze(let until):
            fields.roles.remove("inbox")
            fields.snoozedUntilMs = until
        case .move(let folder):
            fields.roles.remove("inbox")
            fields.folderId = folder
        case .discardDraft, .send: break
        }
    }

    var json: [String: Any] {
        switch self {
        case .archive: ["kind": "archive"]
        case .unarchive: ["kind": "unarchive"]
        case .trash: ["kind": "trash"]
        case .restore: ["kind": "restore_from_trash"]
        case .read(let value): ["kind": "set_read", "read": value]
        case .starred(let value): ["kind": "set_starred", "starred": value]
        case .spam(let value): ["kind": "set_spam", "spam": value]
        case .label(let id, let present):
            ["kind": "set_membership", "membership": "label", "id": id, "present": present]
        case .snooze(let until): ["kind": "snooze", "untilMs": until]
        case .move(let folder): ["kind": "move", "folderId": folder]
        case .discardDraft: ["kind": "discard_draft"]
        case .send: [:]
        }
    }

    /// Whether a message in this state is not yet as the change would leave it.
    func isNeeded(by message: Message, labelled: Bool) -> Bool {
        switch self {
        case .archive: message.inbox || message.snoozedUntil != nil
        case .unarchive: !message.inbox
        case .trash: !message.trash
        case .restore: message.trash
        case .read(let value): message.read != value
        case .starred(let value): message.starred != value
        case .spam(let value): message.spam != value
        case .label(_, let present): labelled != present
        case .snooze, .move, .discardDraft, .send: true
        }
    }

    /// What brings messages back to the state they had before this change, in order. Empty when nothing can.
    func undo(for before: [Message], labelled: Set<Int64>) -> [Step] {
        let changed = before.filter { isNeeded(by: $0, labelled: labelled.contains($0.pk)) }
        let steps: [Step] = switch self {
        case .archive: [Step(.unarchive, changed.filter(\.inbox))]
        case .unarchive: [Step(.archive, changed)]
        case .snooze: [Step(.unarchive, changed.filter(\.inbox)), Step(.archive, changed.filter { !$0.inbox })]
        // Out of the trash a message is only that: where it was before has to be said as well.
        case .trash: [Step(.restore, changed), Step(.unarchive, changed.filter(\.inbox)), Step(.spam(true), changed.filter(\.spam))]
        case .restore: [Step(.trash, changed)]
        case .read(let value): [Step(.read(!value), changed)]
        case .starred(let value): [Step(.starred(!value), changed)]
        case .spam(let value): [Step(.spam(!value), changed), Step(.archive, value ? changed.filter { !$0.inbox } : [])]
        // The server takes a label off the whole conversation, so messages that had it get it again.
        case .label(let id, true): [Step(.label(id: id, present: false), before), Step(.label(id: id, present: true), before.filter { labelled.contains($0.pk) })]
        case .label(let id, false): [Step(.label(id: id, present: true), changed)]
        case .discardDraft, .send, .move: []
        }
        return changed.isEmpty ? [] : steps.filter { !$0.messages.isEmpty }
    }
}

/// One change to some messages.
public struct Step: Sendable {
    public var change: Change
    public var messages: [Message]
    public init(_ change: Change, _ messages: [Message]) { (self.change, self.messages) = (change, messages) }
}

struct Operation: Codable, FetchableRecord, Sendable {
    var id: String
    var accountId: String
    var change: Change
    var targets: [String]
    /// The `operation` object of the API call.
    var payload: Data
    var attempts: Int
    var nextAttemptAt: Int64
    /// The server holds this send and will deliver it itself.
    var accepted: Bool
    /// The user took this send back, and the server has yet to hear of it.
    var cancelled: Bool
}

/// A message ready to go out.
public struct OutgoingMail: Sendable {
    public var from: String?
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    public var html: String
    public var quotedHtml: String
    public var replyToMessageId: String?
    public var replyToThreadId: String?
    /// Set when the mailbox draft holds attachments: the server then sends that draft.
    public var providerDraftId: String?
    /// The compose session whose draft the server removes after delivery.
    public var sessionId: String
    public var draftMessageIds: [String]

    public init(from: String?, to: [String], cc: [String], bcc: [String], subject: String, html: String, quotedHtml: String,
                replyToMessageId: String?, replyToThreadId: String?, providerDraftId: String?, sessionId: String,
                draftMessageIds: [String]) {
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.html = html
        self.quotedHtml = quotedHtml
        self.replyToMessageId = replyToMessageId
        self.replyToThreadId = replyToThreadId
        self.providerDraftId = providerDraftId
        self.sessionId = sessionId
        self.draftMessageIds = draftMessageIds
    }
}

extension MailDatabase {
    /// Seconds the server holds a send so it can be undone.
    public static let undoSendSeconds = 10

    /// Queues a change for messages of one account and shows it at once.
    @discardableResult
    public func enqueue(_ change: Change, messages: [String], account: String) async throws -> String {
        try await enqueue(change, targets: messages, intent: Self.intent(change, messages: messages, account: account), account: account)
    }

    @discardableResult
    public func enqueue(_ mail: OutgoingMail, account: String) async throws -> String {
        let now = Self.nowMs
        var intent: [String: Any] = [
            "kind": "send", "frozenDraftId": mail.sessionId, "frozenDraftRevision": 0,
            "to": mail.to, "cc": mail.cc, "bcc": mail.bcc, "subject": mail.subject,
            "html": mail.html, "quotedHtml": mail.quotedHtml,
            "replyToMessageId": mail.replyToMessageId ?? NSNull(),
            "replyToConversationId": mail.replyToThreadId ?? NSNull(),
            "queuedAtMs": now, "sendAtMs": now + Int64(Self.undoSendSeconds) * 1000,
        ]
        intent["from"] = mail.from
        if let draft = mail.providerDraftId { intent["providerDraftId"] = draft } else {
            intent["replacesDraftOfSession"] = mail.sessionId
        }
        return try await enqueue(.send, targets: mail.draftMessageIds, intent: intent, account: account, session: mail.sessionId)
    }

    /// The label of conversations whose new mail stays out of the inbox. Gmail keeps "Muted" for itself and has no way in to its own mute.
    public static let mutedLabel = "Muted Conversations"

    /// Which of these messages look muted: they are in the inbox without the label, and an older one of the conversation has it.
    /// What this device knows can be out of date, since the user may have unmuted elsewhere. So they are held until the server says.
    func muted(among messages: Set<String>, account: String, in db: Database) throws -> [String: [String]] {
        guard !messages.isEmpty else { return [:] }
        let labels = try String.fetchAll(db, sql: """
            SELECT json_extract(j.value, '$.id') FROM account a, json_each(a.labels) j WHERE a.id = ? AND json_extract(j.value, '$.name') = ? COLLATE NOCASE
            """, arguments: [account, Self.mutedLabel])
        var found: [String: [String]] = [:]
        for label in labels {
            // Mail with the label itself is not new, only new on this device. In the inbox it was put back there.
            found[label] = try SQLRequest<String>("""
                SELECT m.id FROM message m WHERE m.accountId = \(account) AND m.id IN \(Array(messages)) AND m.inbox = 1
                AND NOT EXISTS (SELECT 1 FROM messageLabel l WHERE l.messagePk = m.pk AND l.labelId = \(label))
                AND EXISTS (SELECT 1 FROM message o INDEXED BY message_thread JOIN messageLabel l ON l.messagePk = o.pk
                    WHERE o.accountId = m.accountId AND o.threadId = m.threadId AND l.labelId = \(label))
                """).fetchAll(db)
        }
        return found
    }

    /// Archives the held mail of a conversation if the labels that the server has on it say that it is muted. Returns what is left
    /// to tell of.
    func settle(_ threadId: String, labels: Set<String>, account: String, in db: Database) throws -> [Message] {
        let held = try SQLRequest<String>("SELECT id FROM message JOIN heldMail ON messagePk = pk WHERE accountId = \(account) AND threadId = \(threadId)").fetchSet(db)
        try db.execute(literal: "DELETE FROM heldMail WHERE messagePk IN (SELECT pk FROM message WHERE accountId = \(account) AND threadId = \(threadId))")
        // The user can have unmuted it here meanwhile, which the server does not know yet.
        for (label, messages) in try muted(among: held, account: account, in: db) where labels.contains(label) && !messages.isEmpty {
            // With the label on the newest mail too, the conversation stays muted when the older mail is gone.
            for change in [Change.archive, .label(id: label, present: true)] {
                try enqueue(change, targets: messages, intent: Self.intent(change, messages: messages, account: account), account: account, in: db)
            }
        }
        return try unread(among: held, account: account, in: db)
    }

    private static func intent(_ change: Change, messages: [String], account: String) -> [String: Any] {
        ["kind": "metadata", "change": change.json, "targets": messages.map { ["accountId": account, "messageId": $0] }]
    }

    private func enqueue(_ change: Change, targets: [String], intent: [String: Any], account: String, session: String? = nil) async throws -> String {
        nonisolated(unsafe) let intent = intent
        return try await pool.write { db in try self.enqueue(change, targets: targets, intent: intent, account: account, session: session, in: db) }
    }

    @discardableResult
    private func enqueue(_ change: Change, targets: [String], intent: [String: Any], account: String, session: String? = nil, in db: Database) throws -> String {
        let id = UUID().uuidString.lowercased()
        let payload = Server.json([
            "key": ["accountId": account, "operationId": id],
            "session": ["accountId": account, "generation": "nolla"],
            "authority": "backend", "payloadHash": id, "intent": intent,
        ])
        try db.execute(sql: "INSERT INTO operation (id, accountId, change, targets, payload) VALUES (?, ?, ?, ?, ?)",
                       arguments: [id, account, try Self.encode(change), try Self.encode(targets), payload])
        if let session { try db.execute(sql: "UPDATE keptMessage SET operationId = ? WHERE id = ?", arguments: [id, session]) }
        try refresh(targets, account: account, in: db)
        return id
    }

    func nextOperation(account: String) async throws -> Operation? {
        try await pool.read { db in
            // Changes go out in order. One that waits, for its next try or for another change, holds back only later changes to the
            // same messages, and a send the server holds blocks nothing.
            let now = Self.nowMs
            var blocked: Set<String> = [], next: Operation?
            for operation in try Operation.fetchAll(db, sql: "SELECT * FROM operation WHERE accountId = ? ORDER BY seq", arguments: [account]) {
                let isHeldBack = !blocked.isDisjoint(with: operation.targets)
                if !isHeldBack, operation.nextAttemptAt <= now { return operation }
                if !operation.accepted { blocked.formUnion(operation.targets) }
                if !isHeldBack, operation.nextAttemptAt < next?.nextAttemptAt ?? .max { next = operation }
            }
            return next
        }
    }

    /// Does nothing when the user took the send back meanwhile: the undo must not wait.
    func postpone(_ operation: Operation, seconds: Double, accepted: Bool? = nil, failed: Bool = false) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE operation SET nextAttemptAt = ?, accepted = COALESCE(?, accepted), attempts = attempts + ? WHERE id = ? AND cancelled = ?
                """, arguments: [Self.nowMs + Int64(seconds * 1000), accepted, failed ? 1 : 0, operation.id, operation.cancelled])
        }
    }

    /// Marks a send as taken back and shows its draft again. Nil when it is no longer in the queue.
    func cancel(_ id: String) async throws -> Operation? {
        try await pool.write { db in
            try db.execute(sql: "UPDATE operation SET cancelled = 1, attempts = 0, nextAttemptAt = 0 WHERE id = ?", arguments: [id])
            guard let operation = try Operation.fetchOne(db, sql: "SELECT * FROM operation WHERE id = ?", arguments: [id]) else { return nil }
            try self.refresh(operation.targets, account: operation.accountId, in: db)
            return operation
        }
    }

    /// The undo came too late: what remains is to follow the send to its end.
    func restoreSend(_ operation: Operation) async throws {
        try await pool.write { db in
            try db.execute(sql: "UPDATE operation SET cancelled = 0, accepted = 1 WHERE id = ?", arguments: [operation.id])
            try self.refresh(operation.targets, account: operation.accountId, in: db)
        }
    }

    /// Removes an operation. When it was applied, its effect becomes part of the confirmed state.
    func finish(_ operation: Operation, applied: [String], result: OperationResult? = nil, uncertain: Bool = false) async throws {
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM operation WHERE id = ?", arguments: [operation.id])
            for id in applied {
                guard let json = try String.fetchOne(db, sql: "SELECT confirmed FROM message WHERE accountId = ? AND id = ?",
                                                     arguments: [operation.accountId, id]) else { continue }
                var fields: MessageFields = try Self.decode(json)
                operation.change.apply(to: &fields)
                try db.execute(sql: "UPDATE message SET confirmed = ? WHERE accountId = ? AND id = ?",
                               arguments: [try Self.encode(fields), operation.accountId, id])
            }
            try self.apply(result?.observations ?? [], bodies: result?.bodies ?? [], account: operation.accountId, in: db)
            // The text of a message stays on this Mac until it has gone out.
            try db.execute(sql: operation.change == .send && result != nil ? "DELETE FROM keptMessage WHERE operationId = ?"
                : "UPDATE keptMessage SET operationId = NULL, maybeSent = \(uncertain ? 1 : 0) WHERE operationId = ?", arguments: [operation.id])
            // Drafts a finished send or discard replaced are gone from the mailbox.
            if operation.change.hidesDraft, !applied.isEmpty {
                try db.execute(literal: "DELETE FROM message WHERE accountId = \(operation.accountId) AND draft = 1 AND id IN \(applied)")
            }
            try self.refresh(operation.targets, account: operation.accountId, in: db)
        }
    }
}
