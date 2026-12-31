import Foundation

/// How loudly to tell of new mail.
public enum NotifyLevel: Int, Codable, Comparable, CaseIterable, Sendable {
    /// Quiet mail is in the list of notifications, without a sound and without lighting up the screen.
    case off, quiet, notify
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// What the user wants to be told of. Inbox Zero sorts new mail with its rules, and each rule has a level here.
public struct NotifyChoices: Codable, Equatable, Sendable {
    /// By the name of the rule, since several mailboxes can have the same ones. Without an entry the suggestion counts.
    public var rules: [String: NotifyLevel] = [:]
    /// By address. A sender comes before the rules.
    public var senders: [String: NotifyLevel] = [:]
    /// By account, for mail that no rule fits.
    public var unsorted: [String: NotifyLevel] = [:]

    public init() {}

    public static func key(for sender: String) -> String { Address(sender).email.lowercased() }

    public func level(of rule: RuleRun.Rule) -> NotifyLevel { rules[rule.name] ?? Self.suggested(for: rule) }

    /// Inbox Zero's own rules are known by their kind, and the user's by the words in their names.
    static func suggested(for rule: RuleRun.Rule) -> NotifyLevel {
        switch rule.systemType {
        case "TO_REPLY", "CALENDAR", "OTP": return .notify
        case "MARKETING", "NEWSLETTER", "NOTIFICATION", "COLD_EMAIL": return .off
        case .some: return .quiet
        case nil: break
        }
        let words = Set(rule.name.lowercased().split { !$0.isLetter }.map(String.init))
        if !words.isDisjoint(with: ["important", "urgent", "action", "due", "appointment", "appointments", "daycare", "school", "government"]) { return .notify }
        return words.isDisjoint(with: ["dev", "social", "promotions", "ads"]) ? .quiet : .off
    }

    /// The loudest rule decides, and is the reason to show. Without `runs` the mail has not been sorted, and nothing speaks against it.
    public func decide(from sender: String, account: String, runs: [RuleRun]?) -> (level: NotifyLevel, reason: String?) {
        if let level = senders[Self.key(for: sender)] { return (level, nil) }
        guard let runs else { return (.notify, nil) }
        let fitting = runs.filter { $0.status != "SKIPPED" }.compactMap(\.rule).map { (level: level(of: $0), reason: $0.name) }
        guard let loudest = fitting.max(by: { $0.level < $1.level }) else { return (unsorted[account] ?? .notify, nil) }
        return (loudest.level, loudest.reason)
    }
}

extension MailService {
    public typealias Notice = (level: NotifyLevel, reason: String?)

    /// Asks the server what it made of new mail, and hands over each message once its level is certain. Loud mail does not wait.
    /// A quiet answer is held until `end`: rules act one after the other, and the server can write a draft before it says that a louder
    /// one fits. Mail to reply to is held too where the server tells of it by itself. What is never sorted is left out.
    public func sort(_ messages: [Message], until end: Date, pause: Double = 2, serverTells: Bool = false, decide: @MainActor (Message, [RuleRun]) -> Notice,
                     settled: @MainActor (Message, Notice) async -> Void) async {
        var left = messages, held: [String: Notice] = [:]
        func settle(_ message: Message, _ notice: Notice) async {
            left.removeAll { $0.id == message.id }
            // Meanwhile it can have been read, or a rule has archived it.
            // In a task of its own, since the database refuses to read in one that was cancelled.
            let isGone = await Task { (try? await database.unread(among: [message.id], account: message.accountId))?.isEmpty == true }.value
            // The app can have slept since the answer. Then the system has told of it, and once more would be too much.
            if .now < end + 1 { await settled(message, isGone ? (.off, nil) : notice) }
        }
        while !left.isEmpty, !Task.isCancelled, .now < end {
            let some = left
            let runs = await Self.within(end.timeIntervalSinceNow) { try await self.sorting(of: some) }
            for message in some {
                guard let its = runs?[message.id], !its.isEmpty else { continue }
                let notice = await decide(message, its)
                if notice.level == .notify, !serverTells || !its.contains(where: { $0.rule?.systemType == "TO_REPLY" }) { await settle(message, notice) } else { held[message.id] = notice }
            }
            if !left.isEmpty { try? await Task.sleep(for: .seconds(min(pause, max(0, end.timeIntervalSinceNow)))) }
        }
        for message in left { if let notice = held[message.id] { await settle(message, notice) } }
    }

    /// What the work gives, or nil when it fails or takes too long.
    public static func within<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async throws -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { try? await work() }
            group.addTask {
                try? await Task.sleep(for: .seconds(max(0, seconds)))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}
