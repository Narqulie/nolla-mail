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
        choices.unsorted["a"] = .off
        #expect(choices.decide(from: "Ada", account: "a", runs: nil).level == .notify)
        choices.unsorted["a"] = .quiet
        #expect(choices.decide(from: "Ada", account: "a", runs: []).level == .quiet && choices.decide(from: "Ada", account: "b", runs: []).level == .notify)
        choices.senders[NotifyChoices.key(for: "Ada <ADA\("@")example.com>")] = .off
        #expect(choices.decide(from: "\"Lovelace, Ada\" <ada\("@")Example.com>", account: "a", runs: runs) == (.off, nil))
        #expect(try JSONDecoder().decode(NotifyChoices.self, from: JSONEncoder().encode(choices)) == choices)
    }

    /// Answers of the server, one after the other, and what is told in the end.
    private func told(_ answers: [String?], seconds: Double = 2.5, read: Bool = false, serverTells: Bool = false, cancelAfter: Double? = nil) async throws -> [String] {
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
        let work = Task {
            await service.sort(messages, until: .now + seconds, pause: 0.05, serverTells: serverTells, decide: { NotifyChoices().decide(from: $0.sender, account: "a", runs: $1) }) { told.append("\($0.id) \($1.level) \($1.reason ?? "")") }
        }
        if let cancelAfter {
            try await Task.sleep(for: .seconds(cancelAfter))
            work.cancel()
        }
        await work.value
        return told
    }
    private static func sorted(_ id: String, _ rules: (String, String)...) -> String {
        #""\#(id)":[\#(rules.map { #"{"id":"\#($0.0)","status":"\#($0.1)","rule":\#($0.0.isEmpty ? "null" : #"{"id":"r","name":"\#($0.0)","systemType":\#($0.0 == "To Reply" ? "\"TO_REPLY\"" : "null")}"#),"actionItems":[]}"# }.joined(separator: ","))]"#
    }
    private static let dev = sorted("m", ("Dev", "APPLIED")), needsAction = sorted("n", ("Needs action", "APPLYING"))

    /// A failure and an empty answer say nothing. What notifies goes out at once, and what does not is held to the end.
    @Test(.timeLimit(.minutes(1))) func waitsUntilMailIsSorted() async throws {
        #expect(try await told([nil, "", Self.needsAction, Self.dev], seconds: 8) == ["n notify Needs action", "m off Dev"])
    }

    /// The server writes a draft before it says that mail is to be replied to.
    @Test(.timeLimit(.minutes(1))) func aLouderRuleThatFollowsLateCounts() async throws {
        let both = Self.sorted("m", ("Dev", "APPLIED"), ("To Reply", "APPLIED"))
        #expect(try await told([Self.dev, Self.dev, Self.dev, Self.dev, both], seconds: 8) == ["m notify To Reply"])
    }

    /// The iPhone would tell of it twice.
    @Test(.timeLimit(.minutes(1))) func mailTheServerTellsOfIsHeld() async throws {
        #expect(try await told([Self.sorted("m", ("To Reply", "APPLIED")) + "," + Self.needsAction], serverTells: true) == ["n notify Needs action", "m notify To Reply"])
    }

    /// iOS wants the app to sleep before the time is over. What is known then has to do.
    @Test(.timeLimit(.minutes(1))) func whatIsKnownCountsWhenTimeIsCut() async throws {
        let start = Date.now
        #expect(try await told([Self.dev], seconds: 30, cancelAfter: 1) == ["m off Dev"])
        #expect(start.timeIntervalSinceNow > -10)
    }

    @Test(.timeLimit(.minutes(1))) func mailReadMeanwhileIsNotToldOf() async throws {
        #expect(try await told([Self.needsAction + "," + Self.dev], read: true) == ["n off ", "m off "])
    }

    /// Reading the database fails in a cancelled task, which must not count as unread.
    @Test(.timeLimit(.minutes(1))) func mailReadMeanwhileIsNotToldOfWhenTimeIsCut() async throws {
        #expect(try await told([Self.dev], seconds: 30, read: true, cancelAfter: 1) == ["m off "])
    }

    @Test func aServerThatHangsIsNotWaitedFor() async {
        #expect(await MailService.within(0.05) { try await Task.sleep(for: .seconds(30)); return 1 } == nil)
        #expect(await MailService.within(30) { 1 } == 1)
    }
}
