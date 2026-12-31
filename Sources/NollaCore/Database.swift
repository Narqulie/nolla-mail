import Foundation
import GRDB

/// A message as the lists and the reader see it: what the server confirmed plus the user's own pending changes.
public struct Message: Codable, FetchableRecord, Identifiable, Hashable, Sendable {
    public var pk: Int64
    public var accountId: String
    public var id: String
    public var threadId: String
    public var receivedAt: Int64
    public var subject: String
    public var preview: String
    public var sender: String
    public var recipients: [String]
    public var cc: [String]
    public var bcc: [String]
    public var read: Bool
    public var starred: Bool
    public var inbox: Bool
    public var sent: Bool
    public var draft: Bool
    public var trash: Bool
    public var spam: Bool
    public var hasAttachments: Bool
    public var snoozedUntil: Int64?
    public var date: Date { Date(timeIntervalSince1970: Double(receivedAt) / 1000) }
}

public struct ThreadID: Codable, Hashable, Sendable {
    public var accountId: String
    public var threadId: String
    public init(accountId: String, threadId: String) { (self.accountId, self.threadId) = (accountId, threadId) }
}

/// One row of a message list.
public struct ThreadSummary: Identifiable, Hashable, Sendable {
    public var id: ThreadID
    public var latest: Int64
    public var messages: [Message]
    public var labelIds: [String]
    /// The bundle this conversation folds into, by tab name.
    public var bundle: String?
    /// Stays a row of its own whatever else is bundled.
    public var standsAlone = false
    public var date: Date { Date(timeIntervalSince1970: Double(latest) / 1000) }
    public var newest: Message { messages.last { $0.receivedAt <= latest } ?? messages[messages.count - 1] }
    public var subject: String { messages.first?.subject ?? "" }
    /// While some of it is in the inbox, only that part counts, as in the number beside Inbox.
    public var unread: Bool {
        let here = messages.filter(\.inbox)
        return (here.isEmpty ? messages : here).contains { !$0.read && !$0.trash }
    }
    public var starred: Bool { messages.contains { $0.starred } }
    public var hasAttachments: Bool { messages.contains { $0.hasAttachments } }
    public var hasDraft: Bool { messages.contains { $0.draft } }
}

/// A file and the message it came with.
public struct MailFile: Identifiable, Hashable, Sendable {
    public var file: Attachment, message: Message
    public var id: String { "\(message.accountId)/\(message.id)/\(file.id)" }

    public enum Kind: String, CaseIterable, Sendable { case pdf, image, document, other }
    public var kind: Kind {
        let type = file.mimeType.lowercased(), ending = (file.filename as NSString).pathExtension.lowercased()
        if type == "application/pdf" || ending == "pdf" { return .pdf }
        // The name decides over "application/octet-stream", which some programs say of everything.
        if type.hasPrefix("image/") || ["jpg", "jpeg", "png", "heic", "gif", "webp", "tif", "tiff"].contains(ending) { return .image }
        if ["doc", "docx", "odt", "rtf", "txt", "md", "pages", "xls", "xlsx", "ods", "csv", "numbers", "ppt", "pptx", "odp", "key"].contains(ending) { return .document }
        return .other
    }

    public func matches(_ text: String) -> Bool {
        text.isEmpty || [file.filename, message.sender, message.subject].contains { $0.localizedStandardContains(text) }
    }
}

public struct Body: Sendable, Equatable {
    public var html: String?
    public var text: String?
    public var attachments: [Attachment]
}

/// The accounts a list covers, each with its own filter, since labels and tabs differ per account.
public struct ListQuery: Hashable, Sendable {
    public var parts: [String: Filter]
    /// Stays in the list although it no longer matches, such as an open conversation in the Unread tab.
    public var keep: ThreadID?
    public var bundles: [Bundle] = []

    /// A tab that folds its mail into one row, or with no name, a tab whose mail must stay visible.
    public struct Bundle: Hashable, Sendable {
        var accountId: String
        var name: String?
        var filter: Filter
    }

    public init(parts: [String: Filter], keep: ThreadID? = nil) { (self.parts, self.keep) = (parts, keep) }

    /// Folds the tabs marked for it. `viewed` is the open tab, which neither folds nor protects its own mail.
    public mutating func addBundles(_ splits: [Split], account: String, viewed: String?, nowMs: Int64) {
        for split in splits where split.name != viewed && split.hasContentFilter {
            let folds = split.bundleInInbox == true
            guard !folds || split.canBundle else { continue }
            bundles.append(Bundle(accountId: account, name: folds ? split.name : nil, filter: split.condition(nowMs: nowMs)))
        }
    }

    func condition(nowMs: Int64) -> SQL {
        guard !parts.isEmpty else { return "0" }
        var parts = self.parts.sorted { $0.key < $1.key }
            .map { SQL("(m.accountId = \($0.key) AND \($0.value.sql("m", nowMs: nowMs)))") }
        if let keep { parts.append("(m.accountId = \(keep.accountId) AND m.threadId = \(keep.threadId))") }
        return "m.hidden = 0 AND (\(parts.joined(separator: " OR ")))"
    }
}

struct Stream: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "stream"
    var accountId: String
    var streamId: String
    var generation: String
    var kind: String
    var folderId: String?
    var low: Bool
    var checkpoint: String?
    /// The first full listing: its id, and the page to read next. Nil when done.
    var scanId: String?
    var scanPage: String?
    var scanStarted: Int64 = 0
    var scanned = false
    var position: SyncPosition { SyncPosition(streamId: streamId, generation: generation, checkpoint: checkpoint) }
}

/// The local copy of the mailboxes. Every write goes through here, so lists that observe it stay current.
public final class MailDatabase: Sendable {
    public let pool: any DatabaseWriter

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        pool = try DatabasePool(path: url.path)
        try Self.migrator.migrate(pool)
    }

    /// In memory, for tests.
    public init() throws {
        pool = try DatabaseQueue()
        try Self.migrator.migrate(pool)
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE account (id TEXT PRIMARY KEY, position INTEGER NOT NULL, json TEXT NOT NULL,
                    labels TEXT NOT NULL DEFAULT '[]', splits TEXT NOT NULL DEFAULT '[]');
                CREATE TABLE stream (accountId TEXT NOT NULL, streamId TEXT NOT NULL, generation TEXT NOT NULL,
                    kind TEXT NOT NULL, folderId TEXT, low INTEGER NOT NULL, checkpoint TEXT, scanId TEXT, scanPage TEXT,
                    scanStarted INTEGER NOT NULL, scanned INTEGER NOT NULL, PRIMARY KEY (accountId, streamId));
                CREATE TABLE message (pk INTEGER PRIMARY KEY, accountId TEXT NOT NULL, id TEXT NOT NULL,
                    threadId TEXT NOT NULL, receivedAt INTEGER NOT NULL, subject TEXT NOT NULL, preview TEXT NOT NULL,
                    sender TEXT NOT NULL, recipients TEXT NOT NULL, cc TEXT NOT NULL, bcc TEXT NOT NULL,
                    read INTEGER NOT NULL, starred INTEGER NOT NULL, inbox INTEGER NOT NULL, sent INTEGER NOT NULL,
                    draft INTEGER NOT NULL, trash INTEGER NOT NULL, spam INTEGER NOT NULL,
                    hasAttachments INTEGER NOT NULL, snoozedUntil INTEGER, inboxSection TEXT, folderId TEXT,
                    hidden INTEGER NOT NULL, confirmed TEXT NOT NULL, syncedAt INTEGER NOT NULL,
                    UNIQUE (accountId, id));
                CREATE INDEX message_thread ON message (accountId, threadId);
                CREATE INDEX message_received ON message (accountId, receivedAt);
                CREATE INDEX message_inbox ON message (accountId, receivedAt) WHERE inbox = 1;
                CREATE TABLE messageLabel (messagePk INTEGER NOT NULL REFERENCES message ON DELETE CASCADE,
                    labelId TEXT NOT NULL, PRIMARY KEY (labelId, messagePk)) WITHOUT ROWID;
                CREATE INDEX messageLabel_message ON messageLabel (messagePk);
                CREATE TABLE body (messagePk INTEGER PRIMARY KEY REFERENCES message ON DELETE CASCADE,
                    html BLOB, text BLOB, attachments TEXT NOT NULL);
                CREATE TABLE missingBody (messagePk INTEGER PRIMARY KEY REFERENCES message ON DELETE CASCADE);
                CREATE TABLE operation (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
                    accountId TEXT NOT NULL, change TEXT NOT NULL, targets TEXT NOT NULL, payload BLOB NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0, nextAttemptAt INTEGER NOT NULL DEFAULT 0,
                    accepted INTEGER NOT NULL DEFAULT 0);
                CREATE VIRTUAL TABLE messageText USING fts5(subject, people, body, content='', contentless_delete=1,
                    tokenize='unicode61 remove_diacritics 2');
                CREATE TRIGGER message_text_delete AFTER DELETE ON message
                    BEGIN DELETE FROM messageText WHERE rowid = old.pk; END;
                """)
        }
        migrator.registerMigration("v2") { db in
            try db.execute(sql: "ALTER TABLE account ADD COLUMN preferences TEXT")
        }
        migrator.registerMigration("v3") { db in
            try db.execute(sql: """
                ALTER TABLE operation ADD COLUMN cancelled INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE keptMessage (id TEXT PRIMARY KEY, accountId TEXT NOT NULL, subject TEXT NOT NULL,
                    content BLOB NOT NULL, operationId TEXT, maybeSent INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE keptImage (messageId TEXT NOT NULL REFERENCES keptMessage ON DELETE CASCADE,
                    contentId TEXT NOT NULL, data BLOB NOT NULL, PRIMARY KEY (messageId, contentId));
                """)
        }
        migrator.registerMigration("v4") { db in
            try db.execute(sql: "ALTER TABLE account ADD COLUMN identity TEXT")
        }
        migrator.registerMigration("v5") { db in
            // Letters written as codes were not read before, so mail with an HTML body only is indexed again. That takes too
            // long for the start of the app, and `indexAgain` does it later.
            try db.execute(sql: """
                CREATE TABLE toIndex (messagePk INTEGER PRIMARY KEY REFERENCES message ON DELETE CASCADE);
                INSERT INTO toIndex SELECT messagePk FROM body WHERE html IS NOT NULL AND text IS NULL;
                """)
        }
        migrator.registerMigration("v6") { db in
            try db.execute(sql: "ALTER TABLE account ADD COLUMN signatureChoice TEXT")
        }
        migrator.registerMigration("v7") { db in
            // Mail that the system's search does not have as it is now, or should no longer have. A message can be in it more than
            // once, so that a change during the work is not lost.
            try db.execute(sql: """
                CREATE TABLE spotlight (seq INTEGER PRIMARY KEY AUTOINCREMENT, accountId TEXT NOT NULL, id TEXT NOT NULL);
                CREATE TRIGGER message_spotlight_update AFTER UPDATE ON message
                    WHEN old.subject != new.subject OR old.preview != new.preview OR old.sender != new.sender OR old.recipients != new.recipients OR old.receivedAt != new.receivedAt
                        OR old.trash != new.trash OR old.spam != new.spam OR old.draft != new.draft OR old.hidden != new.hidden
                    BEGIN INSERT INTO spotlight (accountId, id) VALUES (new.accountId, new.id); END;
                CREATE TRIGGER message_spotlight_delete AFTER DELETE ON message
                    BEGIN INSERT INTO spotlight (accountId, id) VALUES (old.accountId, old.id); END;
                INSERT INTO spotlight (accountId, id) SELECT accountId, id FROM message ORDER BY receivedAt DESC;
                """)
        }
        migrator.registerMigration("v8") { db in
            // New mail in conversations that look muted, until the server has said whether they are.
            try db.execute(sql: "CREATE TABLE heldMail (messagePk INTEGER PRIMARY KEY REFERENCES message ON DELETE CASCADE)")
        }
        return migrator
    }

    static var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    // MARK: Lists

    public func threads(_ query: ListQuery, limit: Int) -> ValueObservation<ValueReducers.RemoveDuplicates<ValueReducers.Fetch<[ThreadSummary]>>> {
        ValueObservation.tracking { try Self.threads($0, query, limit: limit) }.removeDuplicates()
    }

    static func threads(_ db: Database, _ query: ListQuery, limit: Int) throws -> [ThreadSummary] {
        let heads = try SQLRequest<Row>("""
            SELECT m.accountId, m.threadId, MAX(m.receivedAt) AS latest FROM message m
            WHERE \(query.condition(nowMs: nowMs)) GROUP BY m.accountId, m.threadId ORDER BY latest DESC LIMIT \(limit)
            """).fetchAll(db)
        let bundles = try query.bundles.map { bundle in
            (bundle, try SQLRequest<String>("""
                SELECT DISTINCT m.threadId FROM message m WHERE m.accountId = \(bundle.accountId) AND m.inbox = 1 AND m.hidden = 0
                AND \(bundle.filter.sql("m", nowMs: nowMs))
                """).fetchSet(db))
        }
        return try heads.compactMap { row -> ThreadSummary? in
            let id = ThreadID(accountId: row["accountId"], threadId: row["threadId"])
            let messages = try Self.messages(db, in: id)
            guard !messages.isEmpty else { return nil }
            let labels = try String.fetchAll(db, sql: """
                SELECT DISTINCT l.labelId FROM messageLabel l JOIN message m ON m.pk = l.messagePk
                WHERE m.accountId = ? AND m.threadId = ? AND m.hidden = 0 ORDER BY l.labelId
                """, arguments: [id.accountId, id.threadId])
            var thread = ThreadSummary(id: id, latest: row["latest"], messages: messages, labelIds: labels)
            let matching = bundles.filter { $0.0.accountId == id.accountId && $0.1.contains(id.threadId) }.map(\.0)
            // A login code is wanted now, and a star or a tab such as To Reply means the mail needs attention.
            thread.standsAlone = thread.starred || messages.contains { LoginCode.isAnnounced(in: $0.subject) }
                || matching.contains { $0.name == nil }
            if !thread.standsAlone { thread.bundle = matching.first?.name }
            return thread
        }
    }

    static func messages(_ db: Database, in id: ThreadID) throws -> [Message] {
        // Left to itself, SQLite walks the whole account by date for every conversation.
        try Message.fetchAll(db, sql: """
            SELECT * FROM message INDEXED BY message_thread WHERE accountId = ? AND threadId = ? AND hidden = 0 ORDER BY receivedAt, pk
            """, arguments: [id.accountId, id.threadId])
    }

    /// Unread conversations per list.
    public func unreadCounts<Key: Hashable & Sendable>(_ queries: [Key: ListQuery])
        -> ValueObservation<ValueReducers.RemoveDuplicates<ValueReducers.Fetch<[Key: Int]>>> {
        ValueObservation.tracking { db in
            try queries.mapValues { query in
                try SQLRequest<Int>("""
                    SELECT COUNT(*) FROM (SELECT DISTINCT m.accountId, m.threadId FROM message m
                    WHERE m.read = 0 AND \(query.condition(nowMs: Self.nowMs)))
                    """).fetchOne(db) ?? 0
            }
        }.removeDuplicates()
    }

    /// Changes whenever a message becomes unread in the inbox or stops being that.
    public func unreadMark() -> ValueObservation<ValueReducers.RemoveDuplicates<ValueReducers.Fetch<String?>>> {
        ValueObservation.tracking { try String.fetchOne($0, sql: "SELECT COUNT(*) || ' ' || TOTAL(pk) FROM message WHERE inbox = 1 AND read = 0 AND hidden = 0") }.removeDuplicates()
    }

    // MARK: Reading

    public func body(_ message: Message) -> ValueObservation<ValueReducers.RemoveDuplicates<ValueReducers.Fetch<Body?>>> {
        ValueObservation.tracking { try Self.body($0, pk: message.pk) }.removeDuplicates()
    }

    public func storedBody(_ message: Message) async throws -> Body? {
        try await pool.read { try Self.body($0, pk: message.pk) }
    }

    static func body(_ db: Database, pk: Int64) throws -> Body? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM body WHERE messagePk = ?", arguments: [pk]) else { return nil }
        let attachments: String = row["attachments"]
        return Body(html: unpack(row["html"]), text: unpack(row["text"]),
                    attachments: try JSONDecoder().decode([Attachment].self, from: Data(attachments.utf8)))
    }

    /// The files of all mail on this device, newest first. Pictures inside the text of a message are not among them.
    public func files(accounts: [String]) -> ValueObservation<ValueReducers.RemoveDuplicates<ValueReducers.Fetch<[MailFile]>>> {
        ValueObservation.tracking { db in
            // shortcut: the newest 2,000 messages with files, and older ones are found by a search. Load in pages when that is too few.
            let rows = try SQLRequest<Row>("""
                SELECT m.*, b.attachments FROM message m JOIN body b ON b.messagePk = m.pk WHERE m.pk IN (
                    SELECT pk FROM message WHERE accountId IN \(accounts) AND hasAttachments = 1 AND trash = 0 AND spam = 0 AND draft = 0 AND hidden = 0
                    ORDER BY receivedAt DESC, pk LIMIT 2000)
                ORDER BY m.receivedAt DESC, m.pk
                """).fetchAll(db)
            return try rows.flatMap { row in
                let message = try Message(row: row), files = try JSONDecoder().decode([Attachment].self, from: Data((row["attachments"] as String).utf8))
                return files.filter { !$0.inline || $0.contentId == nil || !$0.mimeType.lowercased().hasPrefix("image/") }.map { MailFile(file: $0, message: message) }
            }
        }.removeDuplicates()
    }

    /// People from past mail, most frequent first.
    public func contacts(matching text: String, limit: Int = 6) async throws -> [String] {
        guard text.count > 1 else { return [] }
        return try await pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT person FROM (
                    SELECT sender AS person, 1 AS weight FROM message WHERE sent = 0 AND spam = 0 AND trash = 0
                    UNION ALL SELECT j.value, 5 FROM message m, json_each(m.recipients) j WHERE m.sent = 1
                ) WHERE instr(swiftLowercaseString(person), ?) > 0 GROUP BY person ORDER BY SUM(weight) DESC LIMIT ?
                """, arguments: [text.lowercased(), limit])
        }
    }

    // MARK: Accounts

    public struct AccountState: Sendable, Equatable, Identifiable {
        public var account: Account
        public var labels: [MailLabel]
        public var splits: [Split]
        public var preferences: InboxPreferences
        public var id: String { account.id }
    }

    public func accounts() -> ValueObservation<ValueReducers.RemoveDuplicates<ValueReducers.Fetch<[AccountState]>>> {
        ValueObservation.tracking { db in
            try Row.fetchAll(db, sql: "SELECT * FROM account ORDER BY position").map { row in
                AccountState(account: try Self.decode(row["json"]), labels: try Self.decode(row["labels"]),
                             splits: try Self.decode(row["splits"]),
                             preferences: try (row["preferences"] as String?).map { try Self.decode($0) } ?? InboxPreferences())
            }
        }.removeDuplicates()
    }

    /// Saves the account list and forgets the mail of accounts that are gone.
    func setAccounts(_ accounts: [Account]) async throws {
        try await pool.write { db in
            for (index, account) in accounts.enumerated() {
                try db.execute(sql: """
                    INSERT INTO account (id, position, json) VALUES (?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET position = excluded.position, json = excluded.json
                    """, arguments: [account.id, index, try Self.encode(account)])
            }
            let ids = accounts.map(\.id)
            // Unsent text stays: nobody else has it, and it shows again when the account comes back.
            for table in ["message", "stream", "operation"] {
                try db.execute(literal: "DELETE FROM \(sql: table) WHERE accountId NOT IN \(ids)")
            }
            try db.execute(literal: "DELETE FROM account WHERE id NOT IN \(ids)")
        }
    }

    func setLabels(_ labels: [MailLabel], account: String) async throws {
        try await set("labels", try Self.encode(labels), account: account)
    }

    func setSplits(_ splits: [Split], account: String) async throws {
        try await set("splits", try Self.encode(splits), account: account)
    }

    func setPreferences(_ preferences: InboxPreferences, account: String) async throws {
        try await set("preferences", try Self.encode(preferences), account: account)
    }

    public func setIdentity(_ identity: Identity, account: String) async throws {
        try await set("identity", try Self.encode(identity), account: account)
    }

    /// Who the user can write as, as the server last said.
    public func identity(account: String) async throws -> Identity? {
        try await pool.read { try String.fetchOne($0, sql: "SELECT identity FROM account WHERE id = ?", arguments: [account]) }.map { try Self.decode($0) }
    }

    public func setSignatureChoice(_ choice: SignatureChoice, account: String) async throws {
        try await set("signatureChoice", try Self.encode(choice), account: account)
    }

    public func signatureChoice(account: String) async throws -> SignatureChoice {
        try await pool.read { try String.fetchOne($0, sql: "SELECT signatureChoice FROM account WHERE id = ?", arguments: [account]) }
            .map { try Self.decode($0) } ?? SignatureChoice()
    }

    /// How many mailboxes have a signature that only this device has.
    public func writtenSignatures() async throws -> Int {
        try await pool.read { try String.fetchAll($0, sql: "SELECT signatureChoice FROM account WHERE signatureChoice IS NOT NULL") }
            .filter { try !Self.decode($0, as: SignatureChoice.self).own.isEmpty }.count
    }

    /// Mail from one sender that is still in the inbox.
    public func inboxMessages(from email: String, account: String) async throws -> [Message] {
        try await pool.read { db in
            try SQLRequest<Message>("""
                SELECT m.* FROM message m WHERE m.accountId = \(account) AND m.hidden = 0 AND m.inbox = 1
                AND (lower(m.sender) = \(email.lowercased()) OR instr(lower(m.sender), \("<\(email.lowercased())>")) > 0)
                """).fetchAll(db)
        }
    }

    public func messages(in thread: ThreadID) async throws -> [Message] {
        try await pool.read { db in
            try SQLRequest<Message>("SELECT * FROM message WHERE accountId = \(thread.accountId) AND threadId = \(thread.threadId) AND hidden = 0 ORDER BY receivedAt").fetchAll(db)
        }
    }

    /// The latest conversations with mail from an address, and how many there are.
    public func history(with email: String, account: String) async throws -> (count: Int, latest: [Message]) {
        try await pool.read { db in
            let from: SQL = """
                m.accountId = \(account) AND m.hidden = 0 AND m.trash = 0 AND m.spam = 0
                AND (lower(m.sender) = \(email.lowercased()) OR instr(lower(m.sender), \("<\(email.lowercased())>")) > 0)
                """
            let count = try SQLRequest<Int>("SELECT COUNT(DISTINCT m.threadId) FROM message m WHERE \(from)").fetchOne(db) ?? 0
            let latest = try SQLRequest<Message>("""
                SELECT m.*, MAX(m.receivedAt) FROM message m WHERE \(from) GROUP BY m.threadId ORDER BY MAX(m.receivedAt) DESC LIMIT 5
                """).fetchAll(db)
            return (count, latest)
        }
    }

    /// Messages as they are now, and which of them carry the label a change is about.
    func state(of messages: [Message], label change: Change) async throws -> ([Message], Set<Int64>) {
        let pks = messages.map(\.pk)
        return try await pool.read { db in
            let now = try SQLRequest<Message>("SELECT * FROM message WHERE pk IN \(pks) ORDER BY receivedAt").fetchAll(db)
            guard case .label(let id, _) = change else { return (now, []) }
            return (now, try SQLRequest<Int64>("SELECT messagePk FROM messageLabel WHERE labelId = \(id) AND messagePk IN \(pks)").fetchSet(db))
        }
    }

    /// Changes, and messages among them, that the server has yet to take.
    public func waiting() async throws -> (changes: Int, messages: Int) {
        try await pool.read { db in
            let waiting = try Operation.fetchAll(db, sql: "SELECT * FROM operation WHERE accepted = 0 AND cancelled = 0")
            return (waiting.count, waiting.count { $0.change == .send })
        }
    }

    /// The newest of these messages that is on this Mac.
    public func message(anyOf ids: [String], account: String) async throws -> Message? {
        try await pool.read { db in
            try SQLRequest<Message>("SELECT * FROM message WHERE accountId = \(account) AND id IN \(ids) ORDER BY receivedAt DESC LIMIT 1").fetchOne(db)
        }
    }

    /// Those of these messages that are still unread in the inbox, newest first.
    public func unread(among ids: [String], account: String) async throws -> [Message] {
        try await pool.read { db in
            try SQLRequest<Message>("""
                SELECT * FROM message WHERE accountId = \(account) AND id IN \(ids) AND inbox = 1 AND read = 0 AND hidden = 0 ORDER BY receivedAt DESC
                """).fetchAll(db)
        }
    }

    private func set(_ column: String, _ json: String, account: String) async throws {
        try await pool.write { db in
            try db.execute(sql: "UPDATE account SET \(column) = ? WHERE id = ?", arguments: [json, account])
        }
    }

    public func eraseAll() async throws {
        try await pool.write { db in
            for table in ["message", "stream", "operation", "keptMessage", "account", "spotlight"] { try db.execute(sql: "DELETE FROM \(table)") }
        }
        try await pool.vacuum()
    }

    // MARK: The system's search

    public struct SpotlightBatch: Sendable { public var mail: [Message], gone: [String]; var last: Int64 }

    public static func spotlightId(_ message: String, account: String) -> String { "\(account)/\(message)" }

    /// Changes whenever there is more for the system's search to learn.
    public func spotlightMark() -> ValueObservation<ValueReducers.RemoveDuplicates<ValueReducers.Fetch<Int64?>>> {
        ValueObservation.tracking { try Int64.fetchOne($0, sql: "SELECT MAX(seq) FROM spotlight") }.removeDuplicates()
    }

    /// The next messages to add and the ids to take away. Nil when nothing is left.
    public func spotlightBatch(limit: Int = 100) async throws -> SpotlightBatch? {
        try await pool.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM spotlight ORDER BY seq LIMIT ?", arguments: [limit])
            guard let last = rows.last?["seq"] as Int64? else { return nil }
            let mail = try Message.fetchAll(db, sql: """
                SELECT * FROM message WHERE trash = 0 AND spam = 0 AND draft = 0 AND hidden = 0
                AND (accountId, id) IN (SELECT accountId, id FROM spotlight ORDER BY seq LIMIT ?)
                """, arguments: [limit])
            let shown = Set(mail.map { Self.spotlightId($0.id, account: $0.accountId) })
            return SpotlightBatch(mail: mail, gone: Array(Set(rows.map { Self.spotlightId($0["id"], account: $0["accountId"]) }).subtracting(shown)), last: last)
        }
    }

    public func spotlightDone(_ batch: SpotlightBatch) async throws {
        try await pool.write { try $0.execute(sql: "DELETE FROM spotlight WHERE seq <= ?", arguments: [batch.last]) }
    }

    /// These, or everything, go to the system's search again.
    public func spotlightAgain(_ ids: [String]? = nil) async throws {
        try await pool.write { db in
            guard let ids else { return try db.execute(sql: "INSERT INTO spotlight (accountId, id) SELECT accountId, id FROM message ORDER BY receivedAt DESC") }
            for parts in ids.map({ $0.split(separator: "/", maxSplits: 1).map(String.init) }) where parts.count == 2 {
                try db.execute(sql: "INSERT INTO spotlight (accountId, id) VALUES (?, ?)", arguments: [parts[0], parts[1]])
            }
        }
    }

    // MARK: Applying what the server sent

    /// Returns inbox messages this Mac had not seen before, without those that are held because they look muted.
    @discardableResult
    func apply(_ changes: [ProviderChange], bodies: [BodyObservation], missing: [MessageKey] = [], account: String,
               in db: Database) throws -> [Message] {
        var touched: [String] = [], new: Set<String> = []
        for change in changes {
            switch change {
            case .message(let id, let threadId, let patch):
                let old = try String.fetchOne(db, sql: "SELECT confirmed FROM message WHERE accountId = ? AND id = ?",
                                              arguments: [account, id])
                var fields: MessageFields = try old.map { try Self.decode($0) } ?? MessageFields()
                fields.merge(patch)
                if old == nil { new.insert(id) }
                try write(fields, id: id, threadId: threadId, account: account, in: db)
                touched.append(id)
            case .deleted(let id):
                try db.execute(sql: "DELETE FROM message WHERE accountId = ? AND id = ?", arguments: [account, id])
            case .removedFromScope(let id, let scope):
                try db.execute(sql: "DELETE FROM message WHERE accountId = ? AND id = ? AND folderId = ?",
                               arguments: [account, id, scope])
            case .other: break
            }
        }
        for body in bodies { try write(body, account: account, in: db) }
        for key in missing {
            try db.execute(sql: """
                INSERT OR IGNORE INTO missingBody SELECT pk FROM message WHERE accountId = ? AND id = ?
                AND pk NOT IN (SELECT messagePk FROM body)
                """, arguments: [account, key.messageId])
        }
        try refresh(touched, account: account, in: db)
        let held = Set(try muted(among: new, account: account, in: db).values.joined())
        try db.execute(literal: "INSERT OR IGNORE INTO heldMail SELECT pk FROM message WHERE accountId = \(account) AND id IN \(Array(held))")
        return try unread(among: new.subtracting(held), account: account, in: db)
    }

    /// Unread inbox mail among these, as it is shown.
    func unread(among ids: Set<String>, account: String, in db: Database) throws -> [Message] {
        try SQLRequest<Message>("""
            SELECT * FROM message WHERE accountId = \(account) AND id IN \(Array(ids)) AND inbox = 1 AND read = 0 AND hidden = 0
            ORDER BY receivedAt
            """).fetchAll(db)
    }

    private func write(_ fields: MessageFields, id: String, threadId: String, account: String, in db: Database) throws {
        // The visible columns are filled by `refresh`, which adds pending changes on top.
        try db.execute(sql: """
            INSERT INTO message (accountId, id, threadId, receivedAt, subject, preview, sender, recipients, cc, bcc,
                read, starred, inbox, sent, draft, trash, spam, hasAttachments, hidden, confirmed, syncedAt)
            VALUES (?, ?, ?, ?, '', '', '', '[]', '[]', '[]', 1, 0, 0, 0, 0, 0, 0, 0, 0, ?, ?)
            ON CONFLICT (accountId, id) DO UPDATE SET threadId = excluded.threadId, confirmed = excluded.confirmed,
                syncedAt = excluded.syncedAt
            """, arguments: [account, id, threadId, fields.receivedAtMs, try Self.encode(fields), Self.nowMs])
    }

    private func write(_ body: BodyObservation, account: String, in db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT pk, confirmed FROM message WHERE accountId = ? AND id = ?",
                                         arguments: [account, body.key.messageId]) else { return }
        let pk: Int64 = row["pk"]
        let fields: MessageFields = try Self.decode(row["confirmed"])
        try db.execute(sql: "INSERT OR REPLACE INTO body VALUES (?, ?, ?, ?)",
                       arguments: [pk, Self.pack(body.html), Self.pack(body.text), try Self.encode(body.attachments ?? [])])
        try db.execute(sql: "DELETE FROM missingBody WHERE messagePk = ?", arguments: [pk])
        try Self.index(body.words ?? fields.preview, of: fields, pk: pk, in: db)
    }

    /// Works off the messages an update left to be indexed again, a few at a time. What is done stays done when the app quits.
    public func indexAgain() async throws {
        while try await pool.write({ db in
            let rows = try Row.fetchAll(db, sql: "SELECT pk, confirmed, html FROM toIndex JOIN message ON pk = messagePk LEFT JOIN body USING (messagePk) ORDER BY receivedAt DESC LIMIT 20")
            for row in rows {
                // One that cannot be read is left out, or it would stop the rest at every start.
                if let fields: MessageFields = try? Self.decode(row["confirmed"]) {
                    try Self.index(HTML.plainText(Self.unpack(row["html"]) ?? ""), of: fields, pk: row["pk"], in: db)
                }
                try db.execute(sql: "DELETE FROM toIndex WHERE messagePk = ?", arguments: [row["pk"]])
            }
            return !rows.isEmpty
        }) {
            // Leaves room for the sync, and for the person reading.
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func index(_ text: String, of fields: MessageFields, pk: Int64, in db: Database) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO messageText (rowid, subject, people, body) VALUES (?, ?, ?, ?)",
                       arguments: [pk, fields.subject, ([fields.from] + fields.to + fields.cc).joined(separator: " "), text])
    }

    /// Recomputes the visible state of messages: the confirmed state with pending operations applied in order.
    func refresh(_ ids: [String], account: String, in db: Database) throws {
        guard !ids.isEmpty else { return }
        let pending = try Operation.fetchAll(db, sql: "SELECT * FROM operation WHERE accountId = ? ORDER BY seq",
                                             arguments: [account])
        for id in Set(ids) {
            guard let row = try Row.fetchOne(db, sql: "SELECT pk, confirmed FROM message WHERE accountId = ? AND id = ?",
                                             arguments: [account, id]) else { continue }
            let pk: Int64 = row["pk"]
            var fields: MessageFields = try Self.decode(row["confirmed"])
            var hidden = false
            for operation in pending where operation.targets.contains(id) && !operation.cancelled {
                operation.change.apply(to: &fields)
                if operation.change.hidesDraft, fields.roles.contains("draft") { hidden = true }
            }
            func has(_ role: String) -> Bool { fields.roles.contains(role) }
            try db.execute(sql: """
                UPDATE message SET receivedAt = ?, subject = ?, preview = ?, sender = ?, recipients = ?, cc = ?, bcc = ?,
                    read = ?, starred = ?, inbox = ?, sent = ?, draft = ?, trash = ?, spam = ?, hasAttachments = ?,
                    snoozedUntil = ?, inboxSection = ?, folderId = ?, hidden = ? WHERE pk = ?
                """, arguments: [
                    fields.receivedAtMs, fields.subject, fields.preview, fields.from, try Self.encode(fields.to),
                    try Self.encode(fields.cc), try Self.encode(fields.bcc), fields.read, fields.starred, has("inbox"),
                    has("sent"), has("draft"), has("trash"), has("spam"), fields.hasAttachments, fields.snoozedUntilMs,
                    fields.inboxSection, fields.folderId, hidden, pk,
                ])
            try db.execute(sql: "DELETE FROM messageLabel WHERE messagePk = ?", arguments: [pk])
            for label in Set(fields.labelIds + fields.categoryIds) {
                try db.execute(sql: "INSERT INTO messageLabel VALUES (?, ?)", arguments: [pk, label])
            }
        }
    }

    // MARK: Encoding

    static func encode(_ value: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    static func decode<T: Decodable>(_ json: String, as type: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    static func pack(_ text: String?) -> Data? {
        guard let text else { return nil }
        // An empty body cannot be compressed; it is stored as empty data.
        return (try? (Data(text.utf8) as NSData).compressed(using: .zlib)) as Data? ?? Data()
    }

    static func unpack(_ data: Data?) -> String? {
        guard let data else { return nil }
        return ((try? (data as NSData).decompressed(using: .zlib)) as Data?).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
