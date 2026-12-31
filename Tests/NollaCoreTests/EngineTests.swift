import Foundation
import GRDB
import Testing
@testable import NollaCore

/// A server made of closures. Each test has its own host, so tests can run side by side.
final class StubServer: URLProtocol, @unchecked Sendable {
    typealias Answer = @Sendable (_ method: String, _ path: String) -> (Int, String)?
    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [String: Answer] = [:]
    nonisolated(unsafe) private static var log: [String: [String]] = [:]

    /// `answer` returns a status and a body, or nil for no connection. A negative status is another `URLError` code.
    static func server(_ host: String, _ answer: @escaping Answer) -> Server {
        lock.withLock { answers[host] = answer }
        return Server(baseURL: URL(string: "https://\(host)")!, cookie: "c", protocolClasses: [StubServer.self])
    }
    static func requests(_ host: String) -> [String] { lock.withLock { log[host] ?? [] } }
    /// The mailbox a request is for, inside an answer.
    static var account: String { Thread.current.threadDictionary["account"] as? String ?? "" }
    /// The part of an address after the question mark, inside an answer.
    static var query: [String: String] { Thread.current.threadDictionary["query"] as? [String: String] ?? [:] }
    /// The JSON of a request, inside an answer.
    static var body: JSON { Thread.current.threadDictionary["body"] as? JSON ?? .null }
    nonisolated(unsafe) private static var bodies: [String: [(what: String, body: Data)]] = [:]
    /// The JSON sent to a path, oldest first.
    static func sent(_ host: String, to what: String) -> [JSON] { data(host, to: what).compactMap { try? JSONDecoder().decode(JSON.self, from: $0) } }
    static func data(_ host: String, to what: String) -> [Data] { lock.withLock { bodies[host] ?? [] }.filter { $0.what == what }.map(\.body) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!, host = url.host!, method = request.httpMethod!
        let body = request.httpBodyStream.map(Self.read)
        let answer = Self.lock.withLock {
            Self.log[host, default: []].append("\(method) \(url.lastPathComponent)")
            if let body { Self.bodies[host, default: []].append(("\(method) \(url.lastPathComponent)", body)) }
            return Self.answers[host]
        }
        // On a thread of its own, so that a slow answer holds up nothing else.
        nonisolated(unsafe) let load = self
        Thread.detachNewThread {
            Thread.current.threadDictionary["account"] = load.request.value(forHTTPHeaderField: "X-Email-Account-ID")
            Thread.current.threadDictionary["query"] = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { $1 }
            Thread.current.threadDictionary["body"] = body.flatMap { try? JSONDecoder().decode(JSON.self, from: $0) }
            let (status, text) = answer?(method, url.path) ?? (URLError.Code.notConnectedToInternet.rawValue, "")
            guard let client = load.client else { return }
            guard status >= 0 else { return client.urlProtocol(load, didFailWithError: URLError(URLError.Code(rawValue: status))) }
            client.urlProtocol(load, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(load, didLoad: Data(text.utf8))
            client.urlProtocolDidFinishLoading(load)
        }
    }
    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        stream.open()
        defer { stream.close() }
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data += buffer[..<count] }
        return data
    }
}

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [EngineEvent] = []
    func add(_ event: EngineEvent) { lock.withLock { all.append(event) } }
    var failures: [String] { lock.withLock { all.compactMap { if case .operationFailed(_, let text) = $0 { text } else { nil } } } }
    var new: [String] { lock.withLock { all.flatMap { event -> [String] in if case .newMail(let mail) = event { mail.map(\.id) } else { [] } } } }
    var missed: [[String]] { lock.withLock { all.compactMap { event -> [String]? in if case .missedMail(let mail) = event { mail.map(\.id) } else { nil } } } }
    /// By the last status.
    var isSyncing: Bool { lock.withLock { all.compactMap { event -> AccountStatus? in if case .status(_, let status) = event { status } else { nil } }.last == .syncing } }
    var signedOut: Bool { lock.withLock { all.contains { if case .signedOut = $0 { true } else { false } } } }
    var problems: [String] { lock.withLock { all.compactMap { if case .status(_, .problem(let text)) = $0 { text } else { nil } } } }
}

@Suite struct EngineTests {
    private let db: MailDatabase
    private let host = UUID().uuidString.lowercased()
    private let events = Events()

    init() throws {
        db = try MailDatabase()
        try db.pool.write { db in
            try db.execute(sql: "INSERT INTO account (id, position, json) VALUES ('a', 0, '{}')")
            try Stream(accountId: "a", streamId: "s", generation: "nolla", kind: "account", low: false, checkpoint: "c", scanned: true).insert(db)
        }
    }

    private func engine(_ answer: @escaping StubServer.Answer) -> Engine {
        Engine(account: "a", server: StubServer.server(host, answer), database: db) { [events] in events.add($0) }
    }

    private func mail(session: String = "compose") -> OutgoingMail {
        OutgoingMail(from: nil, to: ["ada@x.fi"], cc: [], bcc: [], subject: "Important", html: "<div>my words</div>", quotedHtml: "",
                     replyToMessageId: nil, replyToThreadId: nil, providerDraftId: nil, sessionId: session, draftMessageIds: [])
    }

    private func queued() async throws -> Int { try await db.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM operation")! } }
    private func unsent() async throws -> [KeptMessage] { try await db.pool.read { try MailDatabase.unsent($0) } }
    /// Makes postponed work due now.
    private func passTime() async throws { try await db.pool.write { try $0.execute(sql: "UPDATE operation SET nextAttemptAt = 0") } }

    @Test(arguments: ["NO_REFRESH_TOKEN", "MICROSOFT_AUTH_EXPIRED"])
    func oneDisconnectedMailboxDoesNotEndTheSession(code: String) async throws {
        let engine = engine { _, _ in (401, #"{"error":"Authorization required.","errorCode":"\#(code)","isKnownError":true}"#) }
        await engine.start()
        for _ in 0..<100 where events.problems.isEmpty && !events.signedOut { try await Task.sleep(for: .milliseconds(20)) }
        await engine.stop()
        #expect(!events.signedOut)
        #expect(events.problems.first == MailError.reconnectAccount.localizedDescription)
    }

    @Test(arguments: [(500, "{}"), (429, #"{"error":{"code":"throttled","retryAfterMs":1000}}"#), (409, #"{"status":"reset_required"}"#), (502, "<html>Bad gateway</html>")])
    func aChangeTheServerCannotTakeDoesNotStopNewMail(status: Int, body: String) async throws {
        try await db.enqueue(.archive, messages: ["m1"], account: "a")
        let engine = engine { method, path in
            method == "PUT" ? (status, body) : path.hasSuffix("scopes") ? (200, #"{"scopes":[],"nextPage":null}"#) : (200, #"{"status":"paused"}"#)
        }
        for _ in 0..<3 { _ = try await engine.step() }
        #expect(StubServer.requests(host).contains("POST changes"))
        #expect(try await queued() == 1)
        #expect(events.failures.isEmpty)
    }

    @Test func aFailingChangeHoldsBackOnlyChangesToTheSameMail() async throws {
        try await db.enqueue(.archive, messages: ["m1"], account: "a")
        try await db.enqueue(.starred(true), messages: ["m1"], account: "a")
        try await db.enqueue(.read(true), messages: ["m2"], account: "a")
        try await db.postpone(try #require(try await db.nextOperation(account: "a")), seconds: 60, failed: true)
        #expect(try await db.nextOperation(account: "a")?.change == .read(true))
    }

    /// Read and then unread has to end as unread, also when the first of the two waits for something else.
    @Test func aChangeThatWaitsHoldsBackLaterOnesToo() async throws {
        try await db.enqueue(.archive, messages: ["m1"], account: "a")
        try await db.enqueue(.read(true), messages: ["m1", "m2"], account: "a")
        try await db.enqueue(.read(false), messages: ["m2"], account: "a")
        try await db.postpone(try #require(try await db.nextOperation(account: "a")), seconds: 60, failed: true)
        #expect(try await db.nextOperation(account: "a")?.change == .archive)
    }

    /// Looking through mail must not go on using up a quota that is empty. What the user asks for is still tried.
    @Test func openingMailWaitsDuringARest() async throws {
        let engine = engine { _, path in path.hasSuffix("scopes") ? (200, #"{"scopes":[],"nextPage":null}"#) : (429, Self.throttled) }
        for _ in 0..<2 { _ = try await engine.step() }
        func asked() -> Int { StubServer.requests(host).count { $0.hasSuffix("conversation-membership") } }
        await #expect(throws: MailError.self) { try await engine.completeThread("t", unasked: true) }
        #expect(asked() == 0)
        await #expect(throws: MailError.self) { try await engine.completeThread("t") }
        #expect(asked() == 1)
    }

    @Test func aChangeThatKeepsFailingIsGivenUp() async throws {
        try await db.enqueue(.archive, messages: ["m1"], account: "a")
        let engine = engine { _, _ in (500, "{}") }
        for _ in 0...Engine.maxAttempts {
            try await passTime()
            _ = try? await engine.step()
        }
        #expect(try await queued() == 0)
        #expect(events.failures.count == 1)
    }

    @Test(arguments: [(302, ""), (403, "<html>Log in</html>"), (200, #"{"status":17}"#), (409, #"{"error":{"code":"unsupported_version"}}"#)])
    func anAnswerThatIsNoVerdictKeepsTheSendInTheQueue(status: Int, body: String) async throws {
        try await db.enqueue(mail(), account: "a")
        let engine = engine { _, _ in (status, body) }
        _ = try await engine.step()
        #expect(try await queued() == 1)
        // The user hears once that it is not out yet.
        try await passTime()
        _ = try await engine.step()
        #expect(events.failures.count == 1)
    }

    @Test func aRefusedSendLeavesItsTextOnThisMac() async throws {
        try db.keep(KeptMessage(id: "compose", accountId: "a", subject: "S", content: Data("text".utf8)))
        try await db.enqueue(mail(), account: "a")
        #expect(try await unsent().isEmpty)
        let engine = engine { _, _ in (400, #"{"error":{"code":"invalid"}}"#) }
        _ = try await engine.step()
        #expect(try await queued() == 0)
        #expect(events.failures.count == 1)
        #expect(try await unsent().map(\.content) == [Data("text".utf8)])
    }

    @Test func aDeliveredSendLeavesNothingBehind() async throws {
        try db.keep(KeptMessage(id: "compose", accountId: "a", subject: "S", content: Data("text".utf8)))
        try await db.enqueue(mail(), account: "a")
        let engine = engine { _, _ in (200, #"{"status":"confirmed","targets":[]}"#) }
        _ = try await engine.step()
        #expect(try await queued() == 0)
        #expect(try await db.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM keptMessage") } == 0)
    }

    /// Every answer the server can give to a change: what stays in the queue, what the user hears, and what the list shows.
    @Test(arguments: [
        (#"{"status":"confirmed","targets":[{"key":{"accountId":"a","messageId":"m1"},"outcome":"applied"},{"key":{"accountId":"a","messageId":"m2"},"outcome":"applied"}]}"#, 0, 0, ["m1", "m2"]),
        (#"{"status":"confirmed","targets":[{"key":{"accountId":"a","messageId":"m1"},"outcome":"applied"},{"key":{"accountId":"a","messageId":"m2"},"outcome":"not_found"}]}"#, 0, 1, ["m1"]),
        (#"{"status":"accepted","retryAfterMs":2000}"#, 1, 0, ["m1", "m2"]),
        (#"{"status":"not_dispatched","reason":"throttled","retryAfterMs":1000}"#, 1, 0, ["m1", "m2"]),
        (#"{"status":"not_dispatched","reason":"blocked_auth"}"#, 1, 0, ["m1", "m2"]),
        (#"{"status":"rejected","code":"not_found"}"#, 0, 1, []),
        (#"{"status":"rejected","code":"cancelled"}"#, 0, 0, []),
        (#"{"status":"uncertain"}"#, 1, 0, ["m1", "m2"]),
    ])
    func theAnswerToAChangeDecidesWhatHappens(answer: String, left: Int, failures: Int, archived: [String]) async throws {
        let mail = ["m1", "m2"].map { #"{"kind":"message_patch","key":{"accountId":"a","messageId":"\#($0)"},"reference":{"conversationId":"\#($0)"},"fields":{"roles":["inbox"]}}"# }
        try await db.pool.write { [db] in _ = try db.apply(try JSONDecoder().decode([ProviderChange].self, from: Data("[\(mail.joined(separator: ","))]".utf8)), bodies: [], account: "a", in: $0) }
        try await db.enqueue(.archive, messages: ["m1", "m2"], account: "a")
        _ = try await engine { _, _ in (200, answer) }.step()
        #expect(try await queued() == left && events.failures.count == failures)
        #expect(try await db.pool.read { try String.fetchAll($0, sql: "SELECT id FROM message WHERE inbox = 0 ORDER BY id") } == archived)
        guard left == 1, let waiting = try await db.nextOperation(account: "a") else { return }
        #expect(waiting.nextAttemptAt > MailDatabase.nowMs)
        // The server asks for a minute when Gmail is busy, and an accepted change is only followed, not sent again.
        #expect(!answer.contains("throttled") || waiting.nextAttemptAt > MailDatabase.nowMs + 50_000)
        #expect(waiting.accepted == answer.contains("accepted"))
        try await passTime()
        _ = try await engine { _, _ in (200, answer) }.step()
        #expect(StubServer.requests(host).last?.hasPrefix(answer.contains("accepted") ? "POST" : "PUT") == true)
    }

    /// The server refuses a message for good. It is not tried again, and its text is still here.
    @Test func aRejectedSendIsNotTriedAgain() async throws {
        try db.keep(KeptMessage(id: "compose", accountId: "a", subject: "S", content: Data()))
        try await db.enqueue(mail(), account: "a")
        _ = try await engine { _, _ in (200, #"{"status":"rejected","code":"provider_error"}"#) }.step()
        #expect(try await queued() == 0 && events.failures == ["The message could not be sent."])
        #expect(try await unsent().map(\.maybeSent) == [false])
    }

    @Test func undoOffline() async throws {
        let id = try await db.enqueue(mail(), account: "a")
        let offline = engine { _, _ in nil }
        _ = try? await offline.step()
        #expect(try await offline.cancelSend(id) == .cancelled)
        // Back online, the server hears of the undo and never of the message.
        let before = StubServer.requests(host).count
        let online = engine { method, _ in method == "DELETE" ? (200, #"{"status":"cancelled"}"#) : (500, "{}") }
        _ = try await online.step()
        #expect(StubServer.requests(host).dropFirst(before) == ["DELETE \(id)"])
        #expect(try await queued() == 0)
        #expect(events.failures.isEmpty)
    }

    @Test func undoOfAMessageTheServerHoldsIsUncertainOffline() async throws {
        try db.keep(KeptMessage(id: "compose", accountId: "a", subject: "S", content: Data("text".utf8)))
        let id = try await db.enqueue(mail(), account: "a")
        try await db.postpone(try #require(try await db.nextOperation(account: "a")), seconds: 0, accepted: true)
        #expect(try await engine { _, _ in nil }.cancelSend(id) == .unconfirmed)
        #expect(try await unsent().count == 1)
        // It turns out to have gone out, and the user is told.
        let online = engine { method, _ in method == "DELETE" ? (200, #"{"status":"too_late"}"#) : (200, #"{"status":"confirmed","targets":[]}"#) }
        _ = try await online.step()
        #expect(events.failures.count == 1)
        _ = try await online.step()
        #expect(try await queued() == 0)
        #expect(try await unsent().isEmpty)
    }

    @Test func undoIsUncertainWhenTheAnswerToTheSendWasLost() async throws {
        let id = try await db.enqueue(mail(), account: "a")
        nonisolated(unsafe) var tries = 0
        let engine = engine { _, _ in
            tries += 1
            return tries == 1 ? (URLError.Code.networkConnectionLost.rawValue, "") : nil
        }
        _ = try? await engine.step()
        try await passTime()
        _ = try? await engine.step()
        #expect(tries == 2)
        #expect(try await engine.cancelSend(id) == .unconfirmed)
    }

    @Test func aServerThatDoesNotAnswerIsOfflineAndNeverAReasonToGiveUp() async throws {
        try await db.enqueue(.archive, messages: ["m1"], account: "a")
        let engine = engine { _, _ in (URLError.Code.timedOut.rawValue, "") }
        for _ in 0...Engine.maxAttempts {
            try await passTime()
            await #expect(throws: URLError.self) { try await engine.step() }
        }
        #expect(try await queued() == 1)
    }

    @Test func aMessageThatMayBeSentKeepsItsWarning() async throws {
        let message = KeptMessage(id: "compose", accountId: "a", subject: "S", content: Data())
        try db.keep(message)
        try await db.enqueue(mail(), account: "a")
        let engine = engine { _, _ in (500, "{}") }
        for _ in 0..<Engine.maxAttempts {
            try await passTime()
            _ = try await engine.step()
        }
        #expect(try await unsent().map(\.maybeSent) == [true])
        try db.keep(message)
        #expect(try await unsent().map(\.maybeSent) == [true])
    }

    @Test func anAnswerThatComesAfterTheUndoDoesNotHoldItUp() async throws {
        let id = try await db.enqueue(mail(), account: "a"), before = try #require(try await db.nextOperation(account: "a"))
        _ = try await db.cancel(id)
        try await db.postpone(before, seconds: 60, accepted: true)
        #expect(try await db.nextOperation(account: "a")?.nextAttemptAt == 0)
    }

    @Test func textEditedAfterAnUndoOutlivesTheOldMessage() async throws {
        try db.keep(KeptMessage(id: "compose", accountId: "a", subject: "S", content: Data("old".utf8)))
        _ = try await db.enqueue(mail(), account: "a")
        let operation = try #require(try await db.nextOperation(account: "a"))
        try db.keep(KeptMessage(id: "compose", accountId: "a", subject: "S", content: Data("new".utf8)))
        let engine = engine { _, _ in (200, #"{"status":"confirmed","targets":[]}"#) }
        _ = try await engine.step()
        #expect(try await queued() == 0 && operation.change == .send)
        #expect(try await unsent().map(\.content) == [Data("new".utf8)])
    }

    @Test func keptTextShowsAgainWhenItsAccountComesBack() async throws {
        let account = Account(id: "a", email: "me", provider: "google", disconnected: false)
        try db.keep(KeptMessage(id: "compose", accountId: "a", subject: "S", content: Data()))
        try await db.enqueue(mail(), account: "a")
        try await db.setAccounts([])
        try await db.setAccounts([account])
        #expect(try await unsent().count == 1)
    }

    /// Runs the engine on a clock of its own and returns when each request was made, in seconds.
    private func requests(minutes: Double, listing: Bool = true, discovers: Bool = true, wakes: Bool = false,
                          _ answer: @escaping StubServer.Answer) async throws -> [(at: Double, what: String)] {
        if listing { try await db.pool.write { try $0.execute(sql: "UPDATE stream SET scanned = 0, scanId = 'b', scanPage = 'p'") } }
        let start = Date.now
        nonisolated(unsafe) var clock = start
        let engine = Engine(account: "a", server: StubServer.server(host) { method, path in
            discovers && path.hasSuffix("scopes") ? (200, #"{"scopes":[],"nextPage":null}"#) : answer(method, path)
        }, database: db, now: { clock }, emit: events.add)
        var made: [(Double, String)] = []
        while clock < start + minutes * 60 {
            let before = StubServer.requests(host).count
            let wait = try await engine.step()
            made += StubServer.requests(host).dropFirst(before).map { (clock.timeIntervalSince(start), String($0.split(separator: " ")[1])) }
            // Coming to the front, a pull on the list and a finished change all wake the engine.
            if wakes, wait > 0 { await engine.wake(check: true) }
            clock += wakes ? min(wait, 5) : wait
        }
        return made
    }

    private static let noChanges = #"{"status":"page","page":{"to":{"streamId":"s","generation":"nolla","checkpoint":"c"},"changes":[],"requiredHydration":[],"roundComplete":true}}"#
    private static let throttled = #"{"error":{"code":"throttled","message":"x","retryable":true,"retryAfterMs":15000}}"#

    /// Seen on 28 December: the listing was refused while the cheap question for changes still worked.
    @Test(arguments: [false, true]) func aRefusedListingRestsTheWholeMailbox(wakes: Bool) async throws {
        let made = try await requests(minutes: 46, wakes: wakes) { _, path in
            path.hasSuffix("changes") ? (200, Self.noChanges) : (429, Self.throttled)
        }
        let listings = made.filter { $0.what == "enumeration" }.map(\.at)
        // After 1, 2, 4, 8 and then 15 minutes, never longer. The look at the inbox takes the first two turns.
        #expect(listings.count == 5)
        #expect(zip(listings.dropFirst(), listings).map(-).max()! <= Engine.longestRest + 60)
        for (gap, least) in zip(zip(listings.dropFirst(), listings).map(-), [240.0, 480, 900, 900]) { #expect(gap >= least) }
        #expect(!made.contains { request in listings.contains { request.at > $0 && request.at < $0 + 60 } })
    }

    /// Every start of the app while the server is away or the quota is used up.
    @Test(arguments: [(503, "<html>Bad gateway</html>", 4), (502, "", 4), (429, Self.throttled, 3),
                      (503, #"{"error":{"code":"unavailable","message":"x","retryable":true,"retryAfterMs":1000}}"#, 9)])
    func aServerThatRefusesEverythingIsAskedLessAndLess(status: Int, body: String, most: Int) async throws {
        for listing in [false, true] {
            let before = StubServer.requests(host).count
            let made = try await requests(minutes: 5, listing: listing, discovers: false) { _, _ in (status, body) }
            #expect((2...most).contains(made.count) && made.count == StubServer.requests(host).count - before, "\(made)")
        }
    }

    @Test func aSearchFitsInOneMinutesShareAndWaitsDuringARest() async throws {
        let host = host
        let threads = (0..<Engine.searchLimit).map { t in "{\"messages\":[" + (0..<9).map { "{\"id\":\"\(t)-\($0)\"}" }.joined(separator: ",") + "]}" }.joined(separator: ",")
        let engine = engine { _, path in
            // The first search is two requests. Everything after it is refused.
            StubServer.requests(host).count > 2 ? (429, #"{"error":"Too many requests","isKnownError":true}"#)
                : path.hasSuffix("threads") ? (200, "{\"threads\":[\(threads)]}") : (200, #"{"changes":[],"unresolved":[],"bodies":[]}"#)
        }
        #expect(try await engine.search(SearchQuery("x"), gmail: true).ids.count == 9 * Engine.searchLimit)
        #expect(StubServer.requests(host) == ["GET threads", "POST hydration"])
        #expect(await engine.unitsSpent <= Engine.unitsPerMinute)
        for _ in 0..<3 { await #expect(throws: MailError.self) { try await engine.search(SearchQuery("x"), gmail: true) } }
        #expect(StubServer.requests(host).count == 3)
    }

    /// After a night away the changes come oldest first, 20 a minute. The newest mail must not wait for all of them.
    @Test func newMailComesBeforeOlderChanges() async throws {
        @Sendable func patch(_ id: String) -> String { #"{"kind":"message_patch","key":{"accountId":"a","messageId":"\#(id)"},"reference":{"conversationId":"\#(id)"},"fields":{"receivedAtMs":\#(id == "new" ? MailDatabase.nowMs : 1),"read":false,"roles":["inbox"]}}"# }
        let older = (0..<Engine.pageSize).map { patch("old\($0)") }.joined(separator: ",")
        let made = try await requests(minutes: 3, listing: false) { _, path in
            path.hasSuffix("changes") ? (200, Self.noChanges.replacing(#""changes":[]"#, with: #""changes":[\#(older)]"#).replacing(#""roundComplete":true"#, with: #""roundComplete":false"#))
                : path.hasSuffix("threads") ? (200, #"{"threads":[{"messages":[{"id":"new","labelIds":["INBOX"]},{"id":"reply","labelIds":["DRAFT"]}]}]}"#)
                : (200, #"{"changes":[\#(StubServer.body["keys"].array.compactMap { $0["messageId"].string }.map(patch).joined(separator: ","))],"bodies":[],"unresolved":[]}"#)
        }
        #expect(made.filter { $0.at < 1 }.map(\.what) == ["scopes", "changes", "threads", "hydration"])
        #expect(made.filter { $0.what == "threads" }.count == 1)
        #expect(try await db.message(anyOf: ["new"], account: "a") != nil)
        #expect(events.new == ["new"])
        #expect(events.isSyncing)
        for minute in 0..<3 { #expect(made.filter { Int($0.at / 60) == minute && $0.what == "changes" }.count <= 2) }
    }

    /// The look at the newest mail keeps to the share too, and is not given up because Gmail was busy.
    @Test func theLookAtTheNewestMailWaitsForItsTurn() async throws {
        let host = host, older = (0..<Engine.pageSize).map { #"{"kind":"message_deleted","key":{"accountId":"a","messageId":"\#($0)"}}"# }.joined(separator: ",")
        let made = try await requests(minutes: 4, listing: false) { _, path in
            path.hasSuffix("changes") ? (200, Self.noChanges.replacing(#""changes":[]"#, with: #""changes":[\#(older)]"#).replacing(#""roundComplete":true"#, with: #""roundComplete":false"#))
                : StubServer.requests(host).count { $0.hasSuffix("threads") } == 1 ? (429, Self.throttled) : (200, #"{"threads":[]}"#)
        }
        let looks = made.filter { $0.what == "threads" }.map(\.at)
        #expect(looks.count == 2 && looks[1] - looks[0] >= 60)
        // No page of changes goes before it.
        #expect(made.filter { $0.what == "changes" && $0.at < looks.last ?? 0 }.count == 1)
    }

    /// The server says "try later" of any error it does not know, such as one message it cannot read.
    @Test(arguments: ["throttled", "unavailable"]) func aLookThatNeverWorksDoesNotHoldUpTheChanges(code: String) async throws {
        let older = (0..<Engine.pageSize).map { #"{"kind":"message_deleted","key":{"accountId":"a","messageId":"\#($0)"}}"# }.joined(separator: ",")
        let made = try await requests(minutes: 10, listing: false) { _, path in
            path.hasSuffix("changes") ? (200, Self.noChanges.replacing(#""changes":[]"#, with: #""changes":[\#(older)]"#).replacing(#""roundComplete":true"#, with: #""roundComplete":false"#))
                : (429, Self.throttled.replacing("throttled", with: code))
        }
        #expect(made.count { $0.what == "threads" } == 2 && made.count { $0.what == "changes" } > 5, "\(made)")
    }

    /// What the server says of a conversation that still looks muted here: that it is, that it was unmuted elsewhere, or nothing.
    enum Verdict: CaseIterable { case muted, unmuted, busy, broken, silent }

    /// The device can have been away, have started again, or read the inbox before the folder where the label was taken off.
    @Test(arguments: Verdict.allCases, [true, false]) func aReplyIsArchivedOnlyWhenTheServerSaysMuted(verdict: Verdict, afterRestart: Bool) async throws {
        @Sendable func patch(_ id: String, _ thread: String, _ fields: String) -> String { #"{"kind":"message_patch","key":{"accountId":"a","messageId":"\#(id)"},"reference":{"conversationId":"\#(thread)"},"fields":{\#(fields)}}"# }
        @Sendable func old(_ label: String) -> String { patch("old", "t", #""receivedAtMs":1,"roles":[],"labelIds":[\#(label)]"#) }
        let host = host, reply = patch("reply", "t", #""receivedAtMs":\#(MailDatabase.nowMs + 60_000),"read":false,"roles":["inbox"]"#)
        try await db.setLabels([MailLabel(id: "L", name: MailDatabase.mutedLabel, type: "user")], account: "a")
        try await db.pool.write { [db] in
            for json in [old(#""L""#)] + (afterRestart ? [reply] : []) {
                let told = try db.apply([JSONDecoder().decode(ProviderChange.self, from: Data(json.utf8))], bodies: [], account: "a", in: $0)
                #expect(told.isEmpty)
            }
        }
        let made = try await requests(minutes: 8, listing: false) { _, path in
            if path.hasSuffix("conversation-membership") {
                switch verdict {
                case .busy: return (429, Self.throttled)
                case .broken: return (500, "")
                case .silent: return (URLError.Code.timedOut.rawValue, "")
                case .muted, .unmuted: return (200, #"{"status":"page","page":{"changes":[\#(old(verdict == .muted ? #""L""# : "")),\#(reply)],"nextPage":null}}"#)
                }
            }
            guard path.hasSuffix("changes") else { return (503, "") }
            let isFirst = StubServer.requests(host).count { $0.hasSuffix("changes") } == 1
            return (200, Self.noChanges.replacing(#""changes":[]"#, with: #""changes":[\#(isFirst ? reply : "")]"#))
        }
        let changes = try await db.pool.read { try NollaCore.Operation.fetchAll($0, sql: "SELECT * FROM operation ORDER BY seq") }
        #expect(changes.map(\.change) == (verdict == .muted ? [.archive, .label(id: "L", present: true)] : []) && changes.allSatisfy { $0.targets == ["reply"] })
        #expect(events.new == (verdict == .muted ? [] : ["reply"]))
        #expect(try await db.message(anyOf: ["reply"], account: "a")?.inbox == (verdict != .muted))
        // Asked once, or twice when the server was busy, and new mail is asked for all the same.
        #expect((1...2).contains(made.count { $0.what == "conversation-membership" }) && made.count { $0.what == "changes" } > 2, "\(made)")
    }

    /// Mail of the night is told of once, when all of it is here, and mail that was found by a search is not told of at all.
    @Test func mailOfTheNightIsToldOfOnce() async throws {
        @Sendable func patch(_ id: String) -> String { #"{"kind":"message_patch","key":{"accountId":"a","messageId":"\#(id)"},"reference":{"conversationId":"\#(id)"},"fields":{"receivedAtMs":\#(id == "m2" ? 999 : 1000),"read":false,"roles":["inbox"]}}"# }
        let host = host
        // Mail from before the listing is not news, however new it is to this device.
        try await db.pool.write { try $0.execute(sql: "UPDATE stream SET scanStarted = 1000") }
        _ = try await requests(minutes: 4, listing: false) { _, path in
            guard path.hasSuffix("changes") else {
                return path.hasSuffix("threads") ? (200, #"{"threads":[{"messages":[{"id":"newest"}]}]}"#) : (200, #"{"changes":[\#(patch("newest"))],"bodies":[],"unresolved":[]}"#)
            }
            let page = StubServer.requests(host).count { $0.hasSuffix("changes") }
            return (200, Self.noChanges.replacing(#""changes":[]"#, with: #""changes":[\#(page < 4 ? patch("m\(page)") : "")]"#).replacing(#""roundComplete":true"#, with: #""roundComplete":\#(page >= 3)"#))
        }
        #expect(events.missed.map { $0.sorted() } == [["m1", "m3", "newest"]])
        #expect(events.new.isEmpty)
        #expect(try await db.unread(among: ["m1", "newest", "gone"], account: "a").map(\.id).sorted() == ["m1", "newest"])
    }

    @Test func throttledChangesRestLongerEachTime() async throws {
        let made = try await requests(minutes: 14, listing: false) { _, _ in (200, #"{"status":"paused","reason":"throttled","retryAfterMs":1000}"#) }
        #expect(made.filter { $0.what == "changes" }.map { ($0.at / 60).rounded() } == [0, 1, 3, 7])
    }

    /// Five good minutes after a rest, a refusal is a new one and not the next of a row.
    @Test func aLaterRefusalStartsWithAShortRest() async throws {
        nonisolated(unsafe) var pages = 0
        let made = try await requests(minutes: 14) { _, path in
            if path.hasSuffix("changes") { return (200, Self.noChanges) }
            pages += 1
            // The first and the sixteenth page are refused.
            return [1, 16].contains(pages) ? (429, Self.throttled) : (200, #"{"changes":[],"requiredHydration":[],"nextPage":"p\#(pages)"}"#)
        }
        let listings = made.filter { $0.what == "enumeration" }.map(\.at)
        try #require(listings.count > 16)
        #expect(listings[15] > listings[1] + 300)
        #expect((60..<120).contains(listings[16] - listings[15]))
    }

    /// One new start is normal after a long time away. A server that keeps asking for one is not.
    @Test func aListingThatKeepsStartingOverIsPutOff() async throws {
        let made = try await requests(minutes: 30) { _, path in
            path.hasSuffix("changes") ? (200, Self.noChanges)
                : path.hasSuffix("bootstrap") ? (200, #"{"bootstrapId":"b","enumerationToken":"p","catchUpFrom":null}"#) : (409, #"{"status":"reset_required"}"#)
        }
        #expect((2...6).contains(made.filter { $0.what == "bootstrap" }.count))
    }

    /// What a full listing does not mention is gone from the mailbox. It says nothing of mail older than it reached,
    /// nor of spam and trash, which Gmail leaves out.
    @Test(arguments: [false, true]) func aListingRemovesOnlyWhatIsGone(reachesTheEnd: Bool) async throws {
        let now = MailDatabase.nowMs, day: Int64 = 86_400_000
        func patch(_ id: String, daysOld: Int64, roles: String = "\"inbox\"") -> String {
            #"{"kind":"message_patch","key":{"accountId":"a","messageId":"\#(id)"},"reference":{"conversationId":"\#(id)"},"fields":{"receivedAtMs":\#(now - daysOld * day),"roles":[\#(roles)]}}"#
        }
        let known = [patch("listed", daysOld: 1), patch("gone", daysOld: 2), patch("ancient", daysOld: 800),
                     patch("spam", daysOld: 2, roles: "\"spam\""), patch("trash", daysOld: 2, roles: "\"trash\"")]
        try await db.pool.write { [db] in
            try db.apply(try JSONDecoder().decode([ProviderChange].self, from: Data("[\(known.joined(separator: ","))]".utf8)), bodies: [], account: "a", in: $0)
            try $0.execute(sql: "UPDATE message SET syncedAt = 1")
            try $0.execute(sql: "UPDATE stream SET scanned = 0")
        }
        let page = [patch("listed", daysOld: 1), patch("oldest", daysOld: 400)].joined(separator: ",")
        let engine = engine { _, path in
            if path.hasSuffix("scopes") { return (200, #"{"scopes":[],"nextPage":null}"#) }
            if path.hasSuffix("hydration") { return (200, #"{"changes":[],"bodies":[],"unresolved":[]}"#) }
            if path.hasSuffix("bootstrap") { return (200, #"{"bootstrapId":"b","enumerationToken":"p","catchUpFrom":{"streamId":"s","generation":"nolla","checkpoint":"c"}}"#) }
            return path.hasSuffix("changes") ? (200, Self.noChanges) : (200, #"{"changes":[\#(page)],"requiredHydration":[],"nextPage":\#(reachesTheEnd ? "null" : "\"p2\"")}"#)
        }
        for _ in 0..<4 { _ = try await engine.step() }
        #expect(StubServer.requests(host).filter { $0 == "POST enumeration" }.count == 1)
        let left = try await db.pool.read { try String.fetchSet($0, sql: "SELECT id FROM message") }
        #expect(left == Set(["listed", "oldest", "spam", "trash"] + (reachesTheEnd ? [] : ["ancient"])))
    }

    /// Gmail's listing leaves out the trash and spam, so mail deleted there for good is asked for by id, once.
    @Test func mailDeletedForGoodLeavesTheTrash() async throws {
        @Sendable func patch(_ id: String, _ role: String) -> String {
            #"{"kind":"message_patch","key":{"accountId":"a","messageId":"\#(id)"},"reference":{"conversationId":"\#(id)"},"fields":{"receivedAtMs":\#(MailDatabase.nowMs),"roles":["\#(role)"]}}"#
        }
        let known = (1...6).map { patch("gone\($0)", $0 % 2 == 0 ? "trash" : "spam") } + [patch("kept", "trash"), patch("odd", "spam"), patch("busy", "trash"), patch("mail", "inbox")]
        try await db.pool.write { [db] in
            try db.apply(try JSONDecoder().decode([ProviderChange].self, from: Data("[\(known.joined(separator: ","))]".utf8)), bodies: [], account: "a", in: $0)
            try $0.execute(sql: "UPDATE message SET syncedAt = 1; UPDATE stream SET kind = 'account', scanned = 1, scanStarted = 1000")
        }
        let engine = engine { _, path in
            if path.hasSuffix("scopes") { return (200, #"{"scopes":[],"nextPage":null}"#) }
            guard path.hasSuffix("hydration") else { return (200, Self.noChanges) }
            let asked = StubServer.body["keys"].array.compactMap { $0["messageId"].string }
            let gone = asked.filter { $0.hasPrefix("gone") }.map { #"{"key":{"accountId":"a","messageId":"\#($0)"},"reason":"not_found"}"# }
            // A later version may have other reasons than this one.
            let busy = asked.contains("busy") ? [#"{"key":{"accountId":"a","messageId":"busy"},"reason":"throttled"}"#] : []
            // The server passes over a message it cannot read, without a word.
            return (200, #"{"changes":[\#(asked.contains("kept") ? patch("kept", "trash") : "")],"bodies":[],"unresolved":[\#((gone + busy).joined(separator: ","))]}"#)
        }
        for _ in 0..<12 { _ = try await engine.step() }
        #expect(try await db.pool.read { try String.fetchSet($0, sql: "SELECT id FROM message") } == ["kept", "odd", "busy", "mail"])
        let asked = StubServer.sent(host, to: "POST hydration").flatMap { $0["keys"].array.compactMap { $0["messageId"].string } }
        #expect(asked.count == 9 && Set(asked).count == 9 && !asked.contains("mail"))
        #expect(await engine.unitsSpent <= Engine.unitsPerMinute)
    }

    /// One message the server cannot read, and a clock that was set back. Neither may keep the engine at the same five messages.
    @Test(arguments: [0, 86_400_000]) func theTrashIsAskedForOnce(ahead: Int64) async throws {
        let known = #"[{"kind":"message_patch","key":{"accountId":"a","messageId":"m"},"reference":{"conversationId":"m"},"fields":{"receivedAtMs":1,"roles":["trash"]}}]"#
        try await db.pool.write { [db] in
            try db.apply(try JSONDecoder().decode([ProviderChange].self, from: Data(known.utf8)), bodies: [], account: "a", in: $0)
            try $0.execute(sql: "UPDATE message SET syncedAt = 1; UPDATE stream SET kind = 'account', scanned = 1, scanStarted = ?", arguments: [MailDatabase.nowMs + ahead])
        }
        let engine = engine { _, path in
            if path.hasSuffix("scopes") { return (200, #"{"scopes":[],"nextPage":null}"#) }
            guard path.hasSuffix("hydration") else { return (200, Self.noChanges) }
            return ahead == 0 ? (500, "{}") : (200, #"{"changes":[],"bodies":[],"unresolved":[]}"#)
        }
        for _ in 0..<8 { _ = try? await engine.step() }
        #expect(StubServer.requests(host).filter { $0 == "POST hydration" }.count == 1)
        #expect(try await db.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM message") } == 1)
    }

    /// The server also calls it busy when it cannot read one of the messages. Nothing was checked, so nothing counts as checked,
    /// and new mail does not wait for it again and again.
    @Test func theTrashIsLeftAloneForAWhileWhenGmailIsBusy() async throws {
        let known = #"[{"kind":"message_patch","key":{"accountId":"a","messageId":"m"},"reference":{"conversationId":"m"},"fields":{"receivedAtMs":1,"roles":["trash"]}}]"#
        try await db.pool.write { [db] in
            try db.apply(try JSONDecoder().decode([ProviderChange].self, from: Data(known.utf8)), bodies: [], account: "a", in: $0)
            try $0.execute(sql: "UPDATE message SET syncedAt = 1; UPDATE stream SET kind = 'account', scanned = 1, scanStarted = 1000")
        }
        let made = try await requests(minutes: 40, listing: false) { _, path in path.hasSuffix("hydration") ? (429, Self.throttled) : (200, Self.noChanges) }
        let asked = made.filter { $0.what == "hydration" }.map(\.at)
        #expect(asked.count == 3 && zip(asked.dropFirst(), asked).allSatisfy { $0 - $1 >= 900 })
        #expect(try await db.pool.read { try Int.fetchOne($0, sql: "SELECT syncedAt FROM message") } == 1)
    }

    /// A year of mail takes hours. "Getting mail" ends when the newest mail and the inbox are here.
    @Test(arguments: [(inbox: 0, days: 1, false), (Engine.newestLimit, 1, true), (Engine.newestLimit, 40, false), (-1, 1, true)])
    func aLongListingIsToldOfOnlyUntilTheInboxIsHere(inbox: Int, days: Int64, isSyncing: Bool) async throws {
        try await db.pool.write { try $0.execute(sql: "UPDATE stream SET scanned = 0, checkpoint = NULL") }
        let threads = (0..<max(0, inbox)).map { #"{"messages":[{"id":"i\#($0)","labelIds":["INBOX"]}]}"# }.joined(separator: ",")
        let events = events
        nonisolated(unsafe) var atStart = false
        let made = try await requests(minutes: 3, listing: false) { _, path in
            if path.hasSuffix("changes") { return (200, Self.noChanges) }
            if path.hasSuffix("threads") { return inbox < 0 ? (500, "") : (200, #"{"threads":[\#(threads)]}"#) }
            if path.hasSuffix("hydration") { return (200, #"{"changes":[],"bodies":[],"unresolved":[]}"#) }
            if path.hasSuffix("bootstrap") {
                atStart = events.isSyncing
                return (200, #"{"bootstrapId":"b","enumerationToken":"p","catchUpFrom":{"streamId":"s","generation":"nolla","checkpoint":"c"}}"#)
            }
            let old = MailDatabase.nowMs - days * 86_400_000
            return (200, #"{"changes":[{"kind":"message_patch","key":{"accountId":"a","messageId":"m"},"reference":{"conversationId":"m"},"fields":{"receivedAtMs":\#(old),"read":true,"roles":[]}}],"requiredHydration":[],"nextPage":"p\#(UUID().uuidString)"}"#)
        }
        #expect(atStart && events.isSyncing == isSyncing)
        #expect(made.count { $0.what == "threads" } == 1 && made.count { $0.what == "enumeration" } > 2, "\(made)")
    }

    @Test func aLongListingStaysWithinItsShare() async throws {
        nonisolated(unsafe) var pages = 0
        let made = try await requests(minutes: 10) { _, path in
            if path.hasSuffix("changes") { return (200, Self.noChanges) }
            pages += 1
            return (200, #"{"changes":[],"requiredHydration":[],"nextPage":"p\#(pages)"}"#)
        }
        let listings = made.filter { $0.what == "enumeration" }.map(\.at)
        // Two a minute, and the look at the inbox takes the place of one.
        #expect(listings.count == 19)
        for at in listings {
            #expect(listings.count { $0 >= at && $0 < at + 60 } * Engine.pageSize * Engine.unitsPerMessage <= Engine.unitsPerMinute)
        }
    }

    @Test func theUsersChangesGoOutDuringARest() async throws {
        try await db.pool.write { try $0.execute(sql: "UPDATE stream SET scanned = 0, scanId = 'b', scanPage = 'p'") }
        let engine = engine { _, path in
            path.hasSuffix("scopes") ? (200, #"{"scopes":[],"nextPage":null}"#) : path.hasSuffix("changes") ? (200, Self.noChanges) : (429, Self.throttled)
        }
        while try await engine.step() == 0 {}
        try await db.enqueue(.archive, messages: ["m1"], account: "a")
        _ = try await engine.step()
        #expect(StubServer.requests(host).last?.hasPrefix("PUT") == true)
    }

    @Test func anEmptyAccountListErasesNothing() async throws {
        try await db.enqueue(mail(), account: "a")
        try await db.enqueue(.archive, messages: ["m1"], account: "a")
        let service = MailService(server: StubServer.server(host) { _, _ in (200, #"{"emailAccounts":[]}"#) }, database: db)
        try await service.refreshAccounts()
        #expect(try await queued() == 2)
        #expect(try await db.waiting() == (2, 1))
    }

    @Test func undoOnline() async throws {
        let id = try await db.enqueue(mail(), account: "a")
        #expect(try await engine { _, _ in (200, #"{"status":"cancelled"}"#) }.cancelSend(id) == .cancelled)
        #expect(try await queued() == 0)
        #expect(try await engine { _, _ in (200, #"{"status":"cancelled"}"#) }.cancelSend(id) == .tooLate)
    }
}
