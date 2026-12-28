import Foundation

// Types of the Inbox Zero mail API (protocol version 1), as sent by `/api/mail/v1`.

public let mailProtocolVersion = 1

public struct MessageKey: Codable, Hashable, Sendable {
    public var accountId: String
    public var messageId: String
}

/// Everything the server knows about a message except its body.
public struct MessageFields: Codable, Sendable, Equatable {
    public var subject = ""
    public var preview = ""
    public var from = ""
    public var to: [String] = []
    public var cc: [String] = []
    public var bcc: [String] = []
    public var receivedAtMs: Int64 = 0
    public var read = true
    public var starred = false
    public var folderId: String?
    public var inboxSection: String?
    public var labelIds: [String] = []
    public var categoryIds: [String] = []
    public var roles: Set<String> = []
    public var hasAttachments = false
    public var snoozedUntilMs: Int64?

    public init() {}

    /// A field the server left out keeps its value.
    mutating func merge(_ patch: FieldsPatch) {
        subject = patch.subject ?? subject
        preview = patch.preview ?? preview
        from = patch.from ?? from
        to = patch.to ?? to
        cc = patch.cc ?? cc
        bcc = patch.bcc ?? bcc
        receivedAtMs = patch.receivedAtMs ?? receivedAtMs
        read = patch.read ?? read
        starred = patch.starred ?? starred
        folderId = patch.folderId ?? folderId
        inboxSection = patch.inboxSection ?? inboxSection
        labelIds = patch.labelIds ?? labelIds
        categoryIds = patch.categoryIds ?? categoryIds
        roles = patch.roles.map(Set.init) ?? roles
        hasAttachments = patch.hasAttachments ?? hasAttachments
        snoozedUntilMs = patch.snoozedUntilMs ?? snoozedUntilMs
        // The server reports a snoozed message only by its return to the inbox.
        if roles.contains("inbox") { snoozedUntilMs = nil }
    }
}

struct FieldsPatch: Decodable, Sendable {
    var subject, preview, from, folderId, inboxSection: String?
    var to, cc, bcc, labelIds, categoryIds, roles: [String]?
    var receivedAtMs, snoozedUntilMs: Int64?
    var read, starred, hasAttachments: Bool?
}

enum ProviderChange: Decodable, Sendable {
    case message(id: String, threadId: String, fields: FieldsPatch)
    case deleted(id: String)
    case removedFromScope(id: String, scope: String)
    case other

    private struct Reference: Decodable { var conversationId: String }
    private enum Keys: String, CodingKey { case kind, key, reference, fields, scopeId }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "message_patch":
            self = .message(id: try c.decode(MessageKey.self, forKey: .key).messageId,
                            threadId: try c.decode(Reference.self, forKey: .reference).conversationId,
                            fields: try c.decode(FieldsPatch.self, forKey: .fields))
        case "message_deleted":
            self = .deleted(id: try c.decode(MessageKey.self, forKey: .key).messageId)
        case "removed_from_scope":
            self = .removedFromScope(id: try c.decode(MessageKey.self, forKey: .key).messageId,
                                     scope: try c.decode(String.self, forKey: .scopeId))
        default:
            self = .other // label and folder names come from /api/labels
        }
    }
}

public struct Attachment: Codable, Hashable, Sendable, Identifiable {
    public var attachmentId: String
    public var filename: String
    public var mimeType: String
    public var size: Int
    public var inline: Bool
    public var contentId: String?
    public var id: String { attachmentId }
}

struct BodyObservation: Decodable, Sendable {
    var key: MessageKey
    var html, text: String?
    var attachments: [Attachment]?
    /// What the search index gets. Worked out here, before a write to the database that would make everything else wait.
    let words: String?

    private enum CodingKeys: CodingKey { case key, html, text, attachments }

    init(key: MessageKey, html: String? = nil, text: String? = nil, attachments: [Attachment]? = nil) {
        (self.key, self.html, self.text, self.attachments) = (key, html, text, attachments)
        words = text ?? html.map(HTML.plainText)
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(key: try values.decode(MessageKey.self, forKey: .key), html: try values.decodeIfPresent(String.self, forKey: .html),
                  text: try values.decodeIfPresent(String.self, forKey: .text),
                  attachments: try values.decodeIfPresent([Attachment].self, forKey: .attachments))
    }
}

struct SyncPosition: Codable, Sendable {
    var streamId: String
    var generation: String
    var checkpoint: String?

    /// The server requires an explicit null, which synthesized encoding would leave out.
    var json: [String: Any] {
        ["streamId": streamId, "generation": generation, "checkpoint": checkpoint ?? NSNull()]
    }
}

struct Scope: Decodable, Sendable {
    var id: String
    var kind: String
    var folderId: String?
    var priority: String?
    var json: [String: Any] { ["id": id, "kind": kind, "folderId": folderId ?? NSNull()] }
}

struct ScopesResult: Decodable { var scopes: [Scope]; var nextPage: String? }
struct BootstrapResult: Decodable { var bootstrapId, enumerationToken: String; var catchUpFrom: SyncPosition? }

struct EnumerationResult: Decodable {
    var changes: [ProviderChange]
    var requiredHydration: [MessageKey]
    var bodies: [BodyObservation]?
    var nextPage: String?
    var catchUpFrom: SyncPosition?
}

struct ChangesResult: Decodable {
    struct Page: Decodable {
        var to: SyncPosition
        var changes: [ProviderChange]
        var requiredHydration: [MessageKey]
        var bodies: [BodyObservation]?
        var roundComplete: Bool
    }
    var status: String
    var page: Page?
    var reason: String?
    var retryAfterMs: Double?
}

struct HydrationResult: Decodable {
    struct Unresolved: Decodable { var key: MessageKey; var reason: String }
    var changes: [ProviderChange]
    var bodies: [BodyObservation]
    var unresolved: [Unresolved]
}

struct MembershipResult: Decodable {
    struct Page: Decodable { var changes: [ProviderChange]; var nextPage: String? }
    var status: String
    var page: Page?
}

struct SearchResult: Decodable { var matches: [MessageKey]; var nextPage: String? }

struct OperationResult: Decodable {
    struct Target: Decodable { var key: MessageKey; var outcome: String }
    var status: String
    var code: String?
    var reason: String?
    var retryAfterMs: Double?
    var observations: [ProviderChange]?
    var bodies: [BodyObservation]?
    var targets: [Target]?
}

// MARK: - Accounts, labels, splits

public struct Account: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var email: String
    public var name: String?
    public var image: String?
    public var provider: String
    public var disconnected: Bool
    public var title: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? email }
}

struct AccountsResponse: Decodable {
    struct Item: Decodable {
        struct Login: Decodable { var provider: String; var disconnectedAt: String? }
        var id, email: String
        var name, image: String?
        var account: Login
    }
    var emailAccounts: [Item]
    var accounts: [Account] {
        emailAccounts.map {
            Account(id: $0.id, email: $0.email, name: $0.name, image: $0.image,
                    provider: $0.account.provider, disconnected: $0.account.disconnectedAt != nil)
        }
    }
}

public struct MailLabel: Codable, Hashable, Sendable, Identifiable {
    public struct Color: Codable, Hashable, Sendable { public var textColor, backgroundColor: String? }
    public var id: String
    public var name: String
    public var type: String?
    public var color: Color?
    public var labelListVisibility: String?
    public var isUserLabel: Bool { type?.lowercased() == "user" }
    public var isHidden: Bool { labelListVisibility == "labelHide" }
}

struct LabelsResponse: Decodable { var labels: [MailLabel] }

/// A tab of the split inbox. No filters means the whole inbox ("All").
public struct Split: Codable, Hashable, Sendable, Identifiable {
    public struct Condition: Codable, Hashable, Sendable {
        public var kind: String
        public var value: String?
        public init(kind: String, value: String? = nil) { (self.kind, self.value) = (kind, value) }
    }
    public var id: String
    public var name: String
    public var matchAll: Bool
    public var hideFromAll: Bool?
    public var bundleInInbox: Bool?
    public var filters: [Condition]
}

struct MailSettings: Decodable {
    var splits: [Split]
    var bundleInbox, groupBySender: Bool?
}

struct SplitsResponse: Decodable { var splits: [Split] }

/// How the user wants the inbox folded, as set in Inbox Zero.
public struct InboxPreferences: Codable, Hashable, Sendable {
    public var bundleInbox = false
    public var groupBySender = false
}
