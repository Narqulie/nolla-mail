import Foundation
import GRDB
import Testing
@testable import NollaCore

@Suite struct NotifyingTests {
    private let host = UUID().uuidString.lowercased()

    private func run(_ name: String, _ type: String? = nil, _ status: String = "APPLIED") -> RuleRun {
        RuleRun(id: name, status: status, rule: .init(id: name, name: name, systemType: type), actionItems: [])
    }

    @Test(arguments: [("To Reply", "TO_REPLY", NotifyLevel.notify), ("Calendar", "CALENDAR", .notify), ("Actioned", "ACTIONED", .quiet), ("FYI", "FYI", .quiet), ("Receipt", "RECEIPT", .quiet),
                      ("Marketing", "MARKETING", .off), ("Newsletter", "NEWSLETTER", .off), ("Notification", "NOTIFICATION", .off), ("Cold Email", "COLD_EMAIL", .off),
                      ("Needs action", "", .notify), ("Finance/Invoices (due)", "", .notify), ("Finance/Invoices", "", .quiet), ("Health/Appointments", "", .notify), ("Admin/Daycare", "", .notify),
                      ("Admin/Government", "", .notify), ("Work/Important", "", .notify), ("Work/Contracts", "", .quiet), ("Dev", "", .off), ("Social Noise", "", .off), ("Keep (forms)", "", .quiet)])
    func suggestedLevels(name: String, type: String, level: NotifyLevel) {
        #expect(NotifyChoices().level(of: .init(id: "", name: name, systemType: type.isEmpty ? nil : type)) == level)
    }

    @Test func theLoudestRuleCountsAndASenderComesFirst() throws {
        var choices = NotifyChoices()
        let runs = [run("Notification", "NOTIFICATION"), run("Needs action"), run("Finance")]
        #expect(choices.decide(from: "Ada", account: "a", runs: runs) == (.notify, "Needs action"))
        choices.rules["Needs action"] = .off
        #expect(choices.decide(from: "Ada", account: "a", runs: runs) == (.quiet, "Finance"))
        // The rule was not applied.
        #expect(choices.decide(from: "Ada", account: "a", runs: [run("To Reply", "TO_REPLY", "SKIPPED")]) == (.notify, nil))
        choices.unsorted["a"] = .quiet
        #expect(choices.decide(from: "Ada", account: "a", runs: []).level == .quiet && choices.decide(from: "Ada", account: "b", runs: []).level == .notify)
        choices.senders[NotifyChoices.key(for: "Ada <ADA\("@")example.com>")] = .off
        #expect(choices.decide(from: "\"Lovelace, Ada\" <ada\("@")Example.com>", account: "a", runs: runs) == (.off, nil))
        #expect(try JSONDecoder().decode(NotifyChoices.self, from: JSONEncoder().encode(choices)) == choices)
    }

    /// Answers of the server, one after the other, and what is told in the end.
    private func told(_ answers: [String?], seconds: Double = 5, read: Bool = false) async throws -> (told: [String], asked: Int) {
        let db = try MailDatabase(), host = host
        try await db.setAccounts([Account(id: "a", email: "a", provider: "google", disconnected: false)])
        try await db.pool.write { [db] in
            for id in ["m", "n"] {
                _ = try db.apply([JSONDecoder().decode(ProviderChange.self, from: Data(#"{"kind":"message_patch","key":{"accountId":"a","messageId":"\#(id)"},"reference":{"conversationId":"\#(id)"},"fields":{"read":\#(read),"roles":["inbox"]}}"#.utf8))], bodies: [], account: "a", in: $0)
            }
        }
        let service = MailService(server: StubServer.server(host) { _, _ in
            guard let answer = answers[min(StubServer.requests(host).count, answers.count) - 1] else { return (503, "") }
            return (200, #"{"rulesMap":{\#(answer)}}"#)
        }, database: db)
        let messages = try await db.pool.read { try Message.fetchAll($0, sql: "SELECT * FROM message ORDER BY id") }
        nonisolated(unsafe) var told: [String] = []
        await service.sort(messages, until: .now + seconds, pause: 0.01, decide: { NotifyChoices().decide(from: $0.sender, account: "a", runs: $1) }) { told.append("\($0.id) \($1.level) \($1.reason ?? "")") }
        return (told, StubServer.requests(host).count)
    }
    private static func sorted(_ id: String, _ rules: (String, String)...) -> String {
        #""\#(id)":[\#(rules.map { #"{"id":"\#($0.0)","status":"\#($0.1)","rule":\#($0.0.isEmpty ? "null" : #"{"id":"r","name":"\#($0.0)"}"#),"actionItems":[]}"# }.joined(separator: ","))]"#
    }

    @Test(.timeLimit(.minutes(1))) func waitsUntilMailIsSorted() async throws {
        let m = Self.sorted("m", ("Dev", "APPLIED")), n = Self.sorted("n", ("Needs action", "APPLYING"))
        // A failure and an empty answer say nothing. What notifies goes out at once, and what does not is looked at again.
        let result = try await told([nil, "", n, m + "," + n, m])
        #expect(result.told == ["n notify Needs action", "m off Dev"] && result.asked == 5)
    }

    @Test(.timeLimit(.minutes(1))) func aLouderRuleThatFollowsCounts() async throws {
        let both = Self.sorted("m", ("Dev", "APPLIED"), ("Needs action", "APPLIED")), n = Self.sorted("n", ("", "SKIPPED"))
        #expect(try await told([Self.sorted("m", ("Dev", "APPLIED")) + "," + n, both]).told == ["n notify ", "m notify Needs action"])
    }

    @Test(.timeLimit(.minutes(1))) func aRuleStillAtWorkIsNotTheLastWord() async throws {
        let working = Self.sorted("m", ("Dev", "APPLYING")) + "," + Self.sorted("n", ("", "SKIPPED"))
        let result = try await told([working], seconds: 0.5)
        #expect(result.told == ["n notify "])
    }

    @Test(.timeLimit(.minutes(1))) func mailReadMeanwhileIsNotToldOf() async throws {
        #expect(try await told([Self.sorted("m", ("Needs action", "APPLIED")) + "," + Self.sorted("n", ("", "SKIPPED"))], read: true).told == ["m off ", "n off "])
    }
}
