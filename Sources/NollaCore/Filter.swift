import Foundation
import GRDB

public enum Mailbox: String, CaseIterable, Codable, Hashable, Sendable {
    case inbox, starred, snoozed, drafts, sent, archive, all, spam, trash
}

/// Which messages belong in a list, compiled to SQL for the local store.
public indirect enum Filter: Hashable, Sendable {
    case all([Filter]), any([Filter])
    /// No message of the conversation matches.
    case noneMatch(Filter)
    case mailbox(Mailbox)
    case read(Bool), starred(Bool), hasAttachment(Bool)
    case section(String), label(String), folder(String)
    case from(String), to(String), subject(String)
    case before(Int64)
    /// By the size of the attachments, which is what makes mail large.
    case largerThan(Int64)
    case not(Filter)
    case text(String)
    /// Search hits the server returned.
    case ids([String])
    case threads([String])

    func sql(_ m: String, nowMs: Int64) -> SQL {
        func join(_ parts: [Filter], _ word: String, empty: SQL) -> SQL {
            parts.isEmpty ? empty : "(\(parts.map { $0.sql(m, nowMs: nowMs) }.joined(separator: " \(word) ")))"
        }
        let t = SQL(sql: m)
        switch self {
        case .all(let parts): return join(parts, "AND", empty: "1")
        case .any(let parts): return join(parts, "OR", empty: "0")
        case .noneMatch(let inner):
            let n = m + "n"
            let nt = SQL(sql: n)
            return """
                NOT EXISTS (SELECT 1 FROM message \(nt) WHERE \(nt).accountId = \(t).accountId
                AND \(nt).threadId = \(t).threadId AND \(nt).hidden = 0 AND \(inner.sql(n, nowMs: nowMs)))
                """
        case .mailbox(let box):
            switch box {
            case .inbox: return "\(t).inbox = 1"
            case .sent: return "(\(t).sent = 1 AND \(t).trash = 0)"
            case .drafts: return "(\(t).draft = 1 AND \(t).trash = 0)"
            case .trash: return "\(t).trash = 1"
            case .spam: return "\(t).spam = 1"
            case .starred: return "(\(t).starred = 1 AND \(t).trash = 0 AND \(t).spam = 0)"
            case .all: return "(\(t).trash = 0 AND \(t).spam = 0)"
            case .snoozed: return "\(t).snoozedUntil > \(nowMs)"
            case .archive:
                return "(\(t).trash = 0 AND \(t).spam = 0 AND \(Filter.noneMatch(.mailbox(.inbox)).sql(m, nowMs: nowMs)))"
            }
        case .read(let value): return "\(t).read = \(value)"
        case .starred(let value): return "\(t).starred = \(value)"
        case .hasAttachment(let value): return "\(t).hasAttachments = \(value)"
        case .section(let value): return "\(t).inboxSection = \(value)"
        case .folder(let value): return "\(t).folderId = \(value)"
        case .label(let id):
            return "\(t).pk IN (SELECT messagePk FROM messageLabel WHERE labelId = \(id))"
        case .from(let value): return "instr(swiftLowercaseString(\(t).sender), \(value.lowercased())) > 0"
        case .to(let value):
            return "(instr(swiftLowercaseString(\(t).recipients), \(value.lowercased())) > 0 OR instr(swiftLowercaseString(\(t).cc), \(value.lowercased())) > 0)"
        case .subject(let value): return "instr(swiftLowercaseString(\(t).subject), \(value.lowercased())) > 0"
        case .before(let ms): return "\(t).receivedAt < \(ms)"
        case .largerThan(let bytes):
            return """
                \(t).pk IN (SELECT messagePk FROM body WHERE attachments <> '[]'
                AND (SELECT SUM(json_extract(j.value, '$.size')) FROM json_each(body.attachments) j) > \(bytes))
                """
        case .not(let inner): return "NOT \(inner.sql(m, nowMs: nowMs))"
        case .text(let value):
            guard let match = Self.ftsQuery(value) else { return "1" }
            return "\(t).pk IN (SELECT rowid FROM messageText WHERE messageText MATCH \(match))"
        case .ids(let ids): return "\(t).id IN \(ids)"
        case .threads(let ids): return "\(t).threadId IN \(ids)"
        }
    }

    /// Every word as a quoted prefix, so punctuation in a search is never read as query syntax.
    static func ftsQuery(_ text: String) -> String? {
        let words = text.split { !$0.isLetter && !$0.isNumber }
        return words.isEmpty ? nil : words.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    // MARK: Tabs

    /// The list behind a split inbox tab.
    public static func split(_ split: Split, among splits: [Split], nowMs: Int64) -> Filter {
        let inbox = Filter.mailbox(.inbox)
        guard !split.filters.isEmpty else {
            // "All" is the inbox without the tabs the user keeps out of it.
            let hidden = splits.filter { $0.hideFromAll == true && !$0.filters.isEmpty }
            guard !hidden.isEmpty else { return inbox }
            return .all([inbox, .noneMatch(.all([inbox, .any(hidden.map { $0.condition(nowMs: nowMs) })]))])
        }
        return .all([inbox, split.condition(nowMs: nowMs)])
    }
}

extension Split {
    private static let contentKinds: Set = ["LABEL", "CATEGORY", "FROM", "TO"]

    /// Whether the tab is about what mail is. Tabs like Unread are only about its state.
    var hasContentFilter: Bool { filters.contains { Self.contentKinds.contains($0.kind) } }

    /// Only a tab that cannot sweep up everything may fold into one row.
    var canBundle: Bool {
        !filters.isEmpty && (matchAll ? hasContentFilter : filters.allSatisfy { Self.contentKinds.contains($0.kind) })
    }

    func condition(nowMs: Int64) -> Filter {
        let parts = filters.map { filter -> Filter in
            let value = filter.value ?? ""
            switch filter.kind {
            case "UNREAD": return .read(false)
            case "STARRED": return .starred(true)
            case "FROM": return .from(value)
            case "TO": return .to(value)
            case "OLDER_THAN":
                let days: Int64 = ["3d": 3, "1w": 7, "1m": 30][value] ?? 0
                return .before(nowMs - days * 86_400_000)
            case "CATEGORY" where value == "focused" || value == "other": return .section(value)
            default: return .label(value)
            }
        }
        return matchAll ? .all(parts) : .any(parts)
    }
}
