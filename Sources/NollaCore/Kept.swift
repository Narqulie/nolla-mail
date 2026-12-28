import Foundation
import GRDB

/// A message being written, as this Mac keeps it until the server has it.
public struct KeptMessage: Codable, FetchableRecord, Identifiable, Hashable, Sendable {
    /// The compose session.
    public var id: String
    public var accountId: String
    public var subject: String
    /// What the composer needs to open it again. The images in its text are kept apart, since they do not change.
    public var content: Data
    /// It was on its way, and nobody could say whether it arrived.
    public var maybeSent = false

    public init(id: String, accountId: String, subject: String, content: Data) {
        (self.id, self.accountId, self.subject, self.content) = (id, accountId, subject, content)
    }
}

extension MailDatabase {
    /// Returns only when it is on disk, so it can run while a window closes or the app quits.
    public func keep(_ message: KeptMessage, images: [String: Data] = [:]) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO keptMessage (id, accountId, subject, content) VALUES (?, ?, ?, ?)
                ON CONFLICT (id) DO UPDATE SET accountId = excluded.accountId, subject = excluded.subject, content = excluded.content,
                    operationId = NULL
                """, arguments: [message.id, message.accountId, message.subject, message.content])
            for (id, data) in images {
                try db.execute(sql: "INSERT OR IGNORE INTO keptImage VALUES (?, ?, ?)", arguments: [message.id, id, data])
            }
        }
    }

    public func forget(_ id: String) throws {
        try pool.write { try $0.execute(sql: "DELETE FROM keptMessage WHERE id = ?", arguments: [id]) }
    }

    public func images(ofKept id: String) async throws -> [String: Data] {
        try await pool.read { db in
            try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT contentId, data FROM keptImage WHERE messageId = ?", arguments: [id])
                .map { ($0["contentId"], $0["data"]) })
        }
    }

    /// Kept messages that are not on their way out.
    public func unsent() -> ValueObservation<ValueReducers.RemoveDuplicates<ValueReducers.Fetch<[KeptMessage]>>> {
        ValueObservation.tracking { try Self.unsent($0) }.removeDuplicates()
    }

    static func unsent(_ db: Database) throws -> [KeptMessage] {
        try KeptMessage.fetchAll(db, sql: """
            SELECT id, accountId, subject, content, maybeSent FROM keptMessage WHERE accountId IN (SELECT id FROM account)
            AND (operationId IS NULL OR operationId NOT IN (SELECT id FROM operation WHERE cancelled = 0)) ORDER BY rowid
            """)
    }
}
