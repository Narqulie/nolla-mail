import Foundation

/// A search as typed. The syntax is Gmail's, so the server can run the same text on the whole mailbox.
public struct SearchQuery: Hashable, Sendable {
    public let text: String
    /// What this Mac can answer by itself.
    public let local: Filter

    /// `labels` turns label names into ids for the local part.
    public init(_ text: String, labels: [MailLabel] = [], now: Date = .now) {
        self.text = text
        var parts: [Filter] = [], words: [String] = [], scoped = false, understood = true
        for token in Self.tokens(text) {
            let negative = token.hasPrefix("-") && token.count > 1
            let pair = (negative ? String(token.dropFirst()) : token).split(separator: ":", maxSplits: 1).map(String.init)
            let value = pair.count == 2 ? pair[1].trimmingCharacters(in: ["\""]) : ""
            guard pair.count == 2, !value.isEmpty, Self.operators.contains(pair[0].lowercased()) else {
                let word = token.trimmingCharacters(in: ["\"", "-"])
                if word.isEmpty { continue }
                if negative { parts.append(.not(.text(word))) } else { words.append(word) }
                continue
            }
            if pair[0].lowercased() == "in", value.lowercased() == "anywhere" { scoped = true; continue }
            guard let filter = Self.filter(pair[0].lowercased(), value, labels: labels, now: now) else {
                understood = false
                continue
            }
            if case .mailbox(let box) = filter, [.trash, .spam].contains(box) { scoped = true }
            parts.append(negative ? .not(filter) : filter)
        }
        if !words.isEmpty { parts.append(.text(words.joined(separator: " "))) }
        if !scoped { parts.append(.mailbox(.all)) }
        // With an operator only the server knows, guessing here would show wrong mail.
        local = understood ? .all(parts) : .ids([])
    }

    private static let operators: Set = ["from", "to", "cc", "subject", "has", "is", "in", "label", "after", "before", "newer", "older",
                                         "newer_than", "older_than", "larger", "smaller", "filename", "category", "bcc", "list"]

    private static func filter(_ name: String, _ value: String, labels: [MailLabel], now: Date) -> Filter? {
        let ms = { (date: Date) in Int64(date.timeIntervalSince1970 * 1000) }
        switch (name, value.lowercased()) {
        // The user's own address. Who mail to it went to, only the server can tell.
        case ("from", "me"): return .mailbox(.sent)
        case ("to", "me"), ("cc", "me"): return nil
        case ("from", _): return .from(value)
        case ("to", _), ("cc", _): return .to(value)
        case ("subject", _): return .subject(value)
        case ("has", "attachment"): return .hasAttachment(true)
        case ("is", "unread"): return .read(false)
        case ("is", "read"): return .read(true)
        case ("is", "starred"), ("in", "starred"): return .starred(true)
        case ("is", "snoozed"), ("in", "snoozed"): return .mailbox(.snoozed)
        case ("in", let box): return ["inbox": .inbox, "sent": .sent, "drafts": .drafts, "spam": .spam, "trash": .trash][box].map { .mailbox($0) }
        case ("label", let wanted):
            // Gmail writes spaces and slashes in label names as dashes.
            let plain = { (name: String) in name.lowercased().replacing(/[\s\/]/, with: "-") }
            return labels.first { plain($0.name) == plain(wanted) }.map { .label($0.id) }
        case ("after", _), ("newer", _): return date(value).map { .not(.before(ms($0))) }
        case ("before", _), ("older", _): return date(value).map { .before(ms($0)) }
        case ("newer_than", _): return age(value, before: now).map { .not(.before(ms($0))) }
        case ("older_than", _): return age(value, before: now).map { .before(ms($0)) }
        case ("larger", _): return size(value).map { .largerThan($0) }
        case ("smaller", _): return size(value).map { .not(.largerThan($0)) }
        default: return nil
        }
    }

    static func date(_ text: String) -> Date? {
        let parts = text.split { "/-.".contains($0) }.compactMap { Int($0) }
        guard parts.count == 3, (1970...9999).contains(parts[0]), (1...12).contains(parts[1]), (1...31).contains(parts[2]) else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    private static func age(_ text: String, before now: Date) -> Date? {
        guard let match = text.wholeMatch(of: /(\d{1,4})([dwmy])/), let count = Int(match.1) else { return nil }
        let unit: Calendar.Component = ["d": .day, "w": .weekOfYear, "m": .month, "y": .year][String(match.2)]!
        return Calendar.current.date(byAdding: unit, value: -count, to: now)
    }

    private static func size(_ text: String) -> Int64? {
        guard let match = text.wholeMatch(of: /(?i)(\d{1,9})([km]?)b?/), let count = Int64(match.1) else { return nil }
        return count * (["": 1, "k": 1024, "m": 1024 * 1024][match.2.lowercased()] ?? 1)
    }

    static func tokens(_ query: String) -> [String] {
        var result: [String] = [], current = "", quoted = false
        for char in query {
            if char == "\"" { quoted.toggle() }
            if char.isWhitespace && !quoted {
                if !current.isEmpty { result.append(current) }
                current = ""
            } else { current.append(char) }
        }
        return current.isEmpty ? result : result + [current]
    }

    /// The server's own search format, for Outlook, which does not take Gmail's. It knows words, state and attachments.
    var structured: [String: Any]? {
        guard case .all(let parts) = local else { return nil }
        var out: [[String: Any]] = [], hasText = false
        for part in parts {
            switch part {
            case .mailbox(.all): break
            case .text(let value):
                out.append(["kind": "text", "field": "any", "value": value, "match": "term"])
                hasText = true
            case .subject(let value) where !hasText:
                out.append(["kind": "text", "field": "subject", "value": value, "match": "term"])
                hasText = true
            case .read(let value): out.append(["kind": "read", "value": value])
            case .starred(let value): out.append(["kind": "starred", "value": value])
            case .hasAttachment(let value): out.append(["kind": "has_attachment", "value": value])
            default: return nil
            }
        }
        return hasText ? ["kind": "all", "predicates": out] : nil
    }
}
