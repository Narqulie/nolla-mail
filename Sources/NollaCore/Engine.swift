import Foundation
import GRDB
import os

public enum AccountStatus: Sendable, Equatable {
    case syncing, ready, offline
    case problem(String)
}

/// What the engines tell the app.
public enum EngineEvent: Sendable {
    case status(account: String, AccountStatus)
    case newMail([Message])
    /// Mail that came while this device was away, once all of it is here.
    case missedMail([Message])
    case operationFailed(id: String, message: String)
    case signedOut
}

public enum Cancellation: Sendable {
    case cancelled, tooLate
    /// The server may have the message and could not be reached, so it may still go out.
    case unconfirmed
}

/// Keeps one account in step with the server. It does one thing at a time: the user's changes first, then new mail,
/// then the first full listing. A page read can therefore never overwrite a change that was sent after it.
public actor Engine {
    /// The first listing stops here. Older mail comes from the server when a search or a conversation needs it.
    static let offlineDays: Int64 = 365
    static let checkSeconds: Double = 60
    static let lowPrioritySeconds: Double = 600
    /// Gmail gives a user 6,000 units a minute, for all copies of Nolla and the server's own sorting together. The server
    /// reads whole messages, at 60 units each. (developers.google.com/workspace/gmail/api/reference/quota, December 2026)
    static let unitsPerMinute = 1500, unitsPerMessage = 60, unitsPerThread = 120
    static let pageSize = 10
    /// One search fits in the minute: 40 units to find a conversation and 60 to read its newest message.
    static let searchLimit = 14
    /// What fits in the minute beside the first page of changes.
    static let newestLimit = 8, newestUnits = 10 + newestLimit * (40 + unitsPerMessage)
    static let shortestRest: Double = 60, longestRest: Double = 900
    /// A change that keeps failing is given up after this many tries, about an hour and a half.
    static let maxAttempts = 12

    let account: String
    private let server: Server
    private let database: MailDatabase
    private let emit: @Sendable (EngineEvent) -> Void
    private var loop: Task<Void, Never>?
    private var sleeper: Task<Void, Never>?
    private var woken = false
    private var discovered = false
    private var nextCheck: [String: Date] = [:]
    /// Streams with more pages to read, and how often in a row each was put off.
    private var behind: Set<String> = [], putOff: [String: Int] = [:]
    /// The newest mail is to be looked up before the engine reads through the changes since the last time.
    private var wantsNewest = false, newestRefused = false
    /// The inbox may have more than one look brings, and how far back the listing has come.
    private var inboxHasMore = true, listedBackTo = Int64.max
    /// The conversation whose labels the server could not give at the last try.
    private var refusedThread: String?
    /// New mail that is too old to announce by itself.
    private var missed: [Message] = []
    /// Gmail units asked for in the last minute, whether or not the answer was good.
    private var spent: [(at: Date, units: Int)] = []
    /// Nothing is read from the mailbox before this, and how often in a row that was needed.
    private var restUntil = Date.distantPast, rests = 0
    /// When spam and the trash may be asked about again.
    private var hiddenMailDue = Date.distantPast
    private var restarted: [String: Date] = [:]
    private var resting = false
    private let now: @Sendable () -> Date
    private var failures = 0
    /// Changes that may have reached the server.
    private var dispatched: Set<String> = []

    init(account: String, server: Server, database: MailDatabase, now: @escaping @Sendable () -> Date = { .now },
         emit: @escaping @Sendable (EngineEvent) -> Void) {
        (self.account, self.server, self.database, self.now, self.emit) = (account, server, database, now, emit)
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { await run() }
    }

    func stop() {
        loop?.cancel()
        sleeper?.cancel()
        loop = nil
    }

    /// Runs the next step now. `check` also asks for new mail.
    func wake(check: Bool = false) {
        if check { nextCheck.removeAll() }
        woken = true
        sleeper?.cancel()
    }

    /// Whether the user's changes have gone out and new mail has been asked for since the last wake.
    var isCaughtUp: Bool {
        get async {
            // During a rest nobody can ask about held mail, so it is not waited for.
            let id = account, canAsk = restUntil <= now() && secondsUntilAffordable(Self.pageSize * Self.unitsPerMessage + 5) == 0
            let waiting = try? await database.pool.read { db in
                try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (SELECT 1 FROM operation WHERE accountId = ? AND accepted = 0 AND nextAttemptAt <= ?)
                        OR EXISTS (SELECT 1 FROM heldMail JOIN message ON pk = messagePk WHERE accountId = ? AND ?)
                    """, arguments: [id, MailDatabase.nowMs, id, canAsk])
            }
            return waiting == false && (!nextCheck.isEmpty || restUntil > now()) && !woken
        }
    }

    private func run() async {
        while !Task.isCancelled {
            var wait: Double
            do {
                wait = try await step()
                failures = 0
                if wait > 0, !resting { emit(.status(account: account, .ready)) }
            } catch is CancellationError { return } catch {
                guard !Task.isCancelled else { return }
                failures += 1
                wait = min(300, 2 * pow(2, Double(min(failures, 8))))
                switch error {
                case MailError.signedOut:
                    emit(.signedOut)
                    return
                case MailError.reconnectAccount:
                    wait = 900
                    emit(.status(account: account, .problem(error.localizedDescription)))
                case is URLError: emit(.status(account: account, .offline))
                default:
                    Logger.mail.error("Sync failed: \(error)")
                    emit(.status(account: account, .problem(error.localizedDescription)))
                }
            }
            await sleep(wait)
        }
    }

    private func sleep(_ seconds: Double) async {
        if !woken, seconds > 0 {
            let task = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
            sleeper = task
            await task.value
            sleeper = nil
        }
        woken = false
    }

    /// Does the most urgent piece of work and returns how long the next one can wait.
    func step() async throws -> Double {
        resting = false
        let operation = try await database.nextOperation(account: account)
        if let operation, operation.nextAttemptAt <= MailDatabase.nowMs {
            try await perform(operation)
            return 0
        }
        // The user's changes go out during a rest. Reading waits, also when something wakes the engine.
        func untilRested() -> Double {
            resting = true
            let rest = max(0.1, restUntil.timeIntervalSince(now()))
            return operation.map { min(rest, max(0.1, Double($0.nextAttemptAt - MailDatabase.nowMs) / 1000)) } ?? rest
        }
        if restUntil > now() { return untilRested() }
        do { return try await read(before: operation) } catch MailError.paused(let seconds) {
            rest(seconds)
            if rests > 2 { emit(.status(account: account, .problem(MailError.paused(seconds: 0).localizedDescription))) }
            return untilRested()
        }
    }

    /// Reads the next thing from the mailbox and returns how long the one after it can wait.
    private func read(before operation: Operation?) async throws -> Double {
        if !discovered {
            try await discover()
            return 0
        }
        let id = account
        let streams = try await database.pool.read { db in
            try Stream.fetchAll(db, sql: "SELECT * FROM stream WHERE accountId = ? ORDER BY low, rowid", arguments: [id])
        }
        let rest = secondsUntilAffordable(wantsNewest ? Self.newestUnits : Self.pageSize * Self.unitsPerMessage + 5)
        if wantsNewest, rest == 0 {
            wantsNewest = false
            do {
                let inbox = try await search(SearchQuery("in:inbox"), gmail: true, limit: Self.newestLimit)
                missed += inbox.older
                inboxHasMore = inbox.full
            } catch {
                // The server also says "paused" of a message it cannot read, and that would never end. The changes bring the mail too.
                if case MailError.paused = error { (wantsNewest, newestRefused) = (!newestRefused, true) } else { wantsNewest = error is URLError && (error as? URLError)?.code != .timedOut }
                if wantsNewest { throw error }
            }
            return 0
        }
        if rest == 0, try await settleHeldMail(streams) { return 0 }
        // New mail first, so it shows up during a long first listing.
        if let due = streams.first(where: { $0.checkpoint != nil && (nextCheck[$0.streamId] ?? .distantPast) <= now() && (rest == 0 || !behind.contains($0.streamId)) }) {
            try await check(due)
            return 0
        }
        let scan = streams.first { !$0.scanned }
        // A year of mail takes hours of an open app. That is only worth telling until the inbox and the newest mail are here.
        let isWaitedFor = !behind.isEmpty || wantsNewest || scan != nil
            // Outlook lists folder by folder, and each starts with its newest mail.
            && (streams.allSatisfy { !$0.scanned && $0.scanPage == nil } || scan?.kind != "folder" && inboxHasMore && listedBackTo > MailDatabase.nowMs - 30 * 86_400_000)
        if scan != nil || !behind.isEmpty { emit(.status(account: account, isWaitedFor ? .syncing : .ready)) }
        if rest > 0 {
            resting = isWaitedFor
            return operation.map { min(rest, max(0.1, Double($0.nextAttemptAt - MailDatabase.nowMs) / 1000)) } ?? rest
        }
        if let scan {
            try await scanPage(scan)
            return 0
        }
        if try await fillMissingBodies() { return 0 }
        if try await checkHiddenMail() { return 0 }
        var next = streams.compactMap { nextCheck[$0.streamId]?.timeIntervalSince(now()) }.min() ?? Self.checkSeconds
        if let operation { next = min(next, Double(operation.nextAttemptAt - MailDatabase.nowMs) / 1000) }
        return max(0.1, next)
    }

    // MARK: Sync

    var unitsSpent: Int { spent.reduce(0) { $0 + $1.units } }

    /// How long until this many more units fit in the minute.
    private func secondsUntilAffordable(_ units: Int) -> Double {
        let now = now()
        spent.removeAll { $0.at <= now - 60 }
        guard let first = spent.first, unitsSpent + units > Self.unitsPerMinute else { return 0 }
        return max(0.1, 60 - now.timeIntervalSince(first.at))
    }

    /// Asks for something that costs Gmail units. When the quota is used up, the whole mailbox rests, whoever asked:
    /// one refused request is tried up to five times on the server, and an earlier try only keeps the quota empty.
    private func mail<T: Decodable & Sendable>(_ path: String, units: Int, _ body: sending [String: Any]) async throws -> T {
        spent.append((now(), units))
        do { return try await server.mail(path, account: account, body) } catch MailError.paused(let seconds) {
            rest(seconds)
            throw MailError.paused(seconds: seconds)
        }
    }

    /// Each rest is twice as long as the last, until five good minutes have passed after one.
    private func rest(_ seconds: Double) {
        let now = now()
        guard restUntil <= now else { return }
        rests = restUntil > now - 300 ? rests + 1 : 1
        restUntil = now + min(max(Self.longestRest, seconds), max(1, seconds) * pow(2, Double(min(rests, 10) - 1)))
    }

    private var session: [String: Any] { ["accountId": account, "generation": "nolla"] }

    private func discover() async throws {
        var scopes: [Scope] = [], page: String?
        repeat {
            let result: ScopesResult = try await mail("scopes", units: 0, ["session": session, "page": page ?? NSNull()])
            scopes += result.scopes
            page = result.nextPage
        } while page != nil
        let found = scopes, id = account
        // A listing that goes on after a restart: whether the inbox is all here is not known any more.
        wantsNewest = try await database.pool.write { db in
            for scope in found {
                try Stream(accountId: id, streamId: scope.id, generation: "nolla", kind: scope.kind,
                           folderId: scope.folderId, low: scope.priority == "low").insert(db, onConflict: .ignore)
            }
            return try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM stream WHERE accountId = ? AND kind = 'account' AND scanned = 0 AND scanPage IS NOT NULL)", arguments: [id])!
        }
        discovered = true
    }

    private func check(_ stream: Stream) async throws {
        let result: ChangesResult
        do {
            result = try await mail("changes", units: 2, ["session": session, "position": stream.position.json, "pageSize": Self.pageSize])
        } catch MailError.resetRequired {
            try await restart(stream)
            return
        }
        switch result.status {
        case "page":
            guard let page = result.page else { throw MailError.server("The server sent an empty sync page.") }
            let id = account, database = database
            let new = try await database.pool.write { db in
                let new = try database.apply(page.changes, bodies: page.bodies ?? [], missing: page.requiredHydration,
                                             account: id, in: db)
                try db.execute(sql: "UPDATE stream SET checkpoint = ? WHERE accountId = ? AND streamId = ?",
                               arguments: [page.to.checkpoint, id, stream.streamId])
                return new
            }
            putOff[stream.streamId] = nil
            spent.append((now(), (page.changes.count + page.requiredHydration.count) * Self.unitsPerMessage))
            // Changes come oldest first. After a night there are many, and the newest mail would come last.
            if !page.roundComplete, behind.insert(stream.streamId).inserted { (wantsNewest, newestRefused) = (stream.kind == "account", false) }
            if page.roundComplete {
                behind.remove(stream.streamId)
                nextCheck[stream.streamId] = now() + (stream.low ? Self.lowPrioritySeconds : Self.checkSeconds)
            }
            missed += announce(new)
            if behind.isEmpty {
                // Older mail can be new to this device too: the first listing has not come to it, or it was too old to keep.
                let came = missed.filter { $0.receivedAt >= stream.scanStarted }
                if !came.isEmpty { emit(.missedMail(came)) }
                missed = []
            }
        case "reset_required": try await restart(stream)
        case "blocked_auth": throw MailError.reconnectAccount
        case "paused" where result.reason == "throttled":
            let seconds = max(Self.shortestRest, (result.retryAfterMs ?? 0) / 1000)
            rest(seconds)
            throw MailError.paused(seconds: seconds)
        default: // One folder is away, which says nothing about the others.
            let times = putOff[stream.streamId, default: 0]
            putOff[stream.streamId] = times + 1
            let wait = max(5, (result.retryAfterMs ?? 0) / 1000)
            nextCheck[stream.streamId] = now() + min(max(Self.longestRest, wait), wait * pow(2, Double(min(times, 8))))
        }
    }

    /// Returns what is too old for a notification of its own.
    private func announce(_ new: [Message]) -> [Message] {
        let line = MailDatabase.nowMs - 5 * 60_000, recent = new.filter { $0.receivedAt > line }
        if !recent.isEmpty { emit(.newMail(recent)) }
        return new.filter { $0.receivedAt <= line }
    }

    /// The server no longer knows our position: list the mailbox again.
    private func restart(_ stream: Stream) async throws {
        if let last = restarted[stream.streamId], last > now() - 600 { rest(Self.shortestRest) }
        restarted[stream.streamId] = now()
        try await database.pool.write { db in
            try db.execute(sql: """
                UPDATE stream SET checkpoint = NULL, scanId = NULL, scanPage = NULL, scanned = 0 WHERE accountId = ? AND streamId = ?
                """, arguments: [stream.accountId, stream.streamId])
        }
    }

    private func scanPage(_ stream: Stream) async throws {
        var stream = stream
        if stream.scanPage == nil {
            let scope = Scope(id: stream.streamId, kind: stream.kind, folderId: stream.folderId)
            let start: BootstrapResult = try await mail("bootstrap", units: 10, ["session": session, "scope": scope.json, "afterMs": NSNull()])
            stream.scanId = start.bootstrapId
            stream.scanPage = start.enumerationToken
            stream.scanStarted = MailDatabase.nowMs
            // Changes from this moment on are read alongside the listing.
            stream.checkpoint = start.catchUpFrom?.checkpoint
            // Mail that has been in the inbox for long would come late in the listing.
            if stream.kind == "account" { (wantsNewest, newestRefused) = (true, false) }
        }
        let result: EnumerationResult
        do {
            result = try await mail("enumeration", units: Self.pageSize * Self.unitsPerMessage + 5, [
                "session": session, "bootstrapId": stream.scanId!, "page": stream.scanPage!, "pageSize": Self.pageSize,
            ])
        } catch MailError.resetRequired {
            try await restart(stream)
            return
        }
        let oldest = result.changes.compactMap { change -> Int64? in
            if case .message(_, _, let fields) = change { return fields.receivedAtMs }
            return nil
        }.min()
        listedBackTo = oldest ?? listedBackTo
        let cutoff = MailDatabase.nowMs - Self.offlineDays * 86_400_000
        // Without a position from the start, only the last page tells where to go on from.
        let farEnough = stream.checkpoint != nil && (oldest ?? .max) < cutoff
        let stuck = result.nextPage != nil && result.nextPage == stream.scanPage
        let done = result.nextPage == nil || farEnough || stuck
        stream.scanPage = done ? nil : result.nextPage
        stream.scanned = done
        if stream.checkpoint == nil { stream.checkpoint = result.catchUpFrom?.checkpoint }

        let saved = stream, id = account, database = database
        try await database.pool.write { db in
            try database.apply(result.changes, bodies: result.bodies ?? [], missing: result.requiredHydration, account: id, in: db)
            try saved.update(db)
            // After a complete listing, mail in its range that it did not mention is gone from the mailbox.
            // Only the single-stream (Gmail) case can tell, since a folder listing says nothing of other folders.
            // Gmail leaves spam and the trash out of it.
            if done, !stuck, saved.kind == "account" {
                try db.execute(sql: "DELETE FROM message WHERE accountId = ? AND syncedAt < ? AND receivedAt >= ? AND spam = 0 AND trash = 0",
                               arguments: [id, saved.scanStarted, result.nextPage == nil ? 0 : (oldest ?? cutoff)])
            }
        }
    }

    /// Returns false when nothing is missing.
    private func fillMissingBodies() async throws -> Bool {
        let id = account
        let ids = try await database.pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT m.id FROM missingBody b JOIN message m ON m.pk = b.messagePk
                WHERE m.accountId = ? ORDER BY m.receivedAt DESC LIMIT ?
                """, arguments: [id, Self.pageSize])
        }
        guard !ids.isEmpty else { return false }
        try await loadBodies(ids)
        return true
    }

    /// A listing says nothing of spam and the trash, so mail there that was deleted for good before it is asked for by id,
    /// once for each listing. A search cannot tell: the server leaves out senders it ignores. Returns false when nothing is left to ask.
    private func checkHiddenMail() async throws -> Bool {
        guard hiddenMailDue <= now() else { return false }
        let id = account, database = database
        let ids = try await database.pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT m.id FROM message m JOIN stream s ON s.accountId = m.accountId AND s.kind = 'account'
                WHERE m.accountId = ? AND (m.spam = 1 OR m.trash = 1) AND m.syncedAt < s.scanStarted ORDER BY m.receivedAt DESC LIMIT ?
                """, arguments: [id, Self.pageSize / 2])
        }
        guard !ids.isEmpty else { return false }
        /// The next listing asks again. The clock can have been set back since the last one began.
        @Sendable func markAsked(_ db: Database) throws {
            for key in ids {
                try db.execute(sql: """
                    UPDATE message SET syncedAt = MAX(?, (SELECT MAX(scanStarted) FROM stream WHERE accountId = message.accountId)) WHERE accountId = ? AND id = ?
                    """, arguments: [MailDatabase.nowMs, id, key])
            }
        }
        let result: HydrationResult
        do {
            // The server asks Gmail twice for a message that is not there.
            result = try await mail("hydration", units: ids.count * 2 * Self.unitsPerMessage, [
                "session": session, "purpose": "metadata", "keys": ids.map { ["accountId": id, "messageId": $0] },
            ])
        } catch let error as MailError {
            // One message the server cannot read must not make the mailbox rest again and again, which holds up new mail.
            switch error {
            case .signedOut, .reconnectAccount: break
            // The server says this of any error it does not know, too.
            case .paused: hiddenMailDue = now() + 900
            default: try await database.pool.write(markAsked)
            }
            throw error
        }
        let gone = result.unresolved.filter(\.isGone).map(\.key.messageId)
        try await database.pool.write { db in
            try database.apply(result.changes, bodies: [], account: id, in: db)
            try markAsked(db)
            for key in gone { try db.execute(sql: "DELETE FROM message WHERE accountId = ? AND id = ?", arguments: [id, key]) }
        }
        return true
    }

    /// Fetches bodies for the reader or the backlog, and returns the messages the server gave none for.
    /// Only bodies are kept: the metadata that comes along may be older than what a parallel step has already saved.
    @discardableResult
    func loadBodies(_ ids: [String]) async throws -> [HydrationResult.Unresolved] {
        let result: HydrationResult = try await mail("hydration", units: ids.count * Self.unitsPerMessage, [
            "session": session, "purpose": "body", "keys": ids.map { ["accountId": account, "messageId": $0] },
        ])
        let id = account, database = database
        try await database.pool.write { db in
            try database.apply([], bodies: result.bodies, account: id, in: db)
            for key in ids {
                try db.execute(sql: "DELETE FROM missingBody WHERE messagePk IN (SELECT pk FROM message WHERE accountId = ? AND id = ?)",
                               arguments: [id, key])
            }
        }
        return result.unresolved
    }

    /// Completes a conversation with messages older than the local copy reaches. `unasked` means nobody waits for them.
    func completeThread(_ threadId: String, unasked: Bool = false) async throws {
        if unasked, restUntil > now() { throw MailError.paused(seconds: restUntil.timeIntervalSince(now())) }
        var page: String?
        repeat {
            let result: MembershipResult = try await mail("conversation-membership", units: Self.unitsPerThread, [
                "session": session, "conversation": ["accountId": account, "conversationId": threadId],
                "resolutionId": UUID().uuidString, "page": page ?? NSNull(), "pageSize": 50,
            ])
            guard let found = result.page else { return }
            try await addUnknown(found.changes)
            page = found.nextPage
        } while page != nil
    }

    /// Searches the whole mailbox on the server and returns the ids it found, after saving messages new to this device. `full` means it gave as many as were asked for, so there can be more, and `older` is inbox mail that was new to this device and not announced.
    func search(_ query: SearchQuery, gmail: Bool, limit: Int = searchLimit) async throws -> (ids: [String], full: Bool, older: [Message]) {
        // What is on this device is found without the server.
        func checkRested() throws { if restUntil > now() { throw MailError.paused(seconds: restUntil.timeIntervalSince(now())) } }
        try checkRested()
        var ids: [String], wanted: [String], full: Bool
        if gmail {
            // The mail API cannot search by person, date, size or label, so this asks for conversations instead.
            struct Found: Decodable {
                struct Thread: Decodable { var messages: [Message] }
                struct Message: Decodable { var id: String; var labelIds: [String]? }
                var threads: [Thread]
            }
            spent.append((now(), 10 + limit * 40))
            let found: Found
            do { found = try await server.get("/api/threads", account: account, query: ["q": query.text, "limit": "\(limit)", "view": "list"]) } catch MailError.paused(let seconds) {
                rest(seconds)
                throw MailError.paused(seconds: seconds)
            }
            ids = found.threads.flatMap { $0.messages.map(\.id) }
            // One message puts a conversation in the list. Opening it brings the others.
            // The last can be a draft of the answer, which says nothing of the mail in the inbox.
            wanted = found.threads.compactMap { thread in (thread.messages.last { $0.labelIds?.contains("INBOX") == true } ?? thread.messages.last)?.id }
            full = found.threads.count >= limit
        } else {
            guard let predicate = query.structured else { throw MailError.unsupported }
            let result: SearchResult = try await mail("search", units: 0, [
                "session": session, "predicate": predicate, "page": NSNull(), "pageSize": 50,
            ])
            ids = result.matches.map(\.messageId)
            wanted = ids
            full = result.nextPage != nil
        }
        let id = account
        let candidates = wanted
        let known = try await database.pool.read { db in
            try SQLRequest<String>("SELECT id FROM message WHERE accountId = \(id) AND id IN \(candidates)").fetchSet(db)
        }
        let unknown = candidates.filter { !known.contains($0) }
        var older: [Message] = []
        for start in stride(from: 0, to: unknown.count, by: 20) {
            try checkRested()
            let batch = unknown[start..<min(start + 20, unknown.count)]
            let found: HydrationResult = try await mail("hydration", units: gmail ? batch.count * Self.unitsPerMessage : 0, [
                "session": session, "purpose": "body", "keys": batch.map { ["accountId": account, "messageId": $0] },
            ])
            older += try await addUnknown(found.changes, bodies: found.bodies)
        }
        return (ids, full, older)
    }

    @discardableResult
    private func addUnknown(_ changes: [ProviderChange], bodies: [BodyObservation] = []) async throws -> [Message] {
        let id = account, database = database
        let added = try await database.pool.write { db in
            let new = try changes.filter { change in
                guard case .message(let message, _, _) = change else { return false }
                return try !Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM message WHERE accountId = ? AND id = ?)",
                                          arguments: [id, message])!
            }
            return try database.apply(new, bodies: bodies, account: id, in: db)
        }
        return announce(added)
    }

    /// Asks the server whether the conversation of held mail is muted, and archives the mail or tells of it. False when nothing is held.
    private func settleHeldMail(_ streams: [Stream]) async throws -> Bool {
        let id = account, database = database
        guard let threadId = try await database.pool.read({ db in
            try String.fetchOne(db, sql: "SELECT threadId FROM message JOIN heldMail ON messagePk = pk WHERE accountId = ? ORDER BY receivedAt DESC LIMIT 1", arguments: [id])
        }) else { return false }
        var labels: Set<String> = [], page: String?
        do {
            repeat {
                let result: MembershipResult = try await mail("conversation-membership", units: Self.unitsPerThread, [
                    "session": session, "conversation": ["accountId": account, "conversationId": threadId],
                    "resolutionId": UUID().uuidString, "page": page ?? NSNull(), "pageSize": 50,
                ])
                for case .message(_, _, let fields) in result.page?.changes ?? [] { labels.formUnion(fields.labelIds ?? []) }
                page = result.page?.nextPage
            } while page != nil
        } catch let error as MailError {
            switch error {
            case .signedOut, .reconnectAccount: throw error
            // The server also says this of a conversation it can never read, and that must not hold up the mailbox.
            case .paused where refusedThread != threadId:
                refusedThread = threadId
                throw error
            // Without an answer the mail stays in the inbox, where the user sees it.
            default: labels = []
            }
        } catch let error as URLError where error.code == .timedOut {
            // A conversation that is too long for the server to read in time would be next again and again.
            labels = []
        }
        refusedThread = nil
        let known = labels
        let left = try await database.pool.write { db in try database.settle(threadId, labels: known, account: id, in: db) }
        // The first listing can bring held mail too, which is no news.
        let line = streams.map(\.scanStarted).max() ?? 0, older = announce(left.filter { $0.receivedAt >= line })
        if behind.isEmpty { if !older.isEmpty { emit(.missedMail(older)) } } else { missed += older }
        return true
    }

    // MARK: Sending changes

    /// A change the server cannot take now waits for its next try, so that new mail does not wait for it.
    private func perform(_ operation: Operation) async throws {
        do {
            if operation.cancelled {
                if try await !withdraw(operation) { emit(.operationFailed(id: operation.id, message: "Undo came too late. The message has been sent.")) }
            } else { try await dispatch(operation) }
        } catch let error as MailError {
            switch error {
            case .server, .unsupported, .draftGone:
                try await database.finish(operation, applied: [])
                emit(.operationFailed(id: operation.id, message: error.localizedDescription))
            case .paused(let seconds): try await database.postpone(operation, seconds: max(1, seconds))
            case .noVerdict, .missing, .resetRequired: try await retry(operation, after: error)
            case .signedOut, .reconnectAccount: throw error
            }
        } catch let error as URLError where [.timedOut, .networkConnectionLost].contains(error.code) {
            // Says more about the connection than about the change, so it is no reason to ever give up.
            // A request that times out takes two minutes, so the next try has to be further away than that.
            try await database.postpone(operation, seconds: error.code == .timedOut ? 180 : 30)
            throw error
        }
    }

    private func retry(_ operation: Operation, after error: any Error) async throws {
        Logger.mail.error("Change \(operation.id) failed: \(error)")
        guard operation.attempts + 1 < Self.maxAttempts else { return try await giveUp(operation) }
        try await database.postpone(operation, seconds: min(900, 5 * pow(2, Double(operation.attempts))), failed: true)
        if operation.change == .send, !operation.cancelled, operation.attempts == 0 {
            emit(.operationFailed(id: operation.id, message: "The message is not sent yet, and Nolla keeps trying. \(error.localizedDescription)"))
        }
    }

    private func giveUp(_ operation: Operation) async throws {
        try await database.finish(operation, applied: [], uncertain: operation.change == .send)
        emit(.operationFailed(id: operation.id, message: operation.change == .send
            ? "It is not certain that the message was sent. Look in Sent before you send it again."
            : "The change could not be confirmed. The list shows what the server has."))
        nextCheck.removeAll()
    }

    private func dispatch(_ operation: Operation) async throws {
        let payload = try JSONSerialization.jsonObject(with: operation.payload)
        let result: OperationResult
        // Asking again with the same id is safe: the server recognises it, and all changes but a send can repeat.
        // A send always carries a delivery time, which makes the server keep one record per id.
        if operation.accepted {
            result = try await server.mail("operations/\(operation.id)", account: account,
                                           ["session": session, "operation": payload, "receiptId": NSNull()])
        } else {
            let first = dispatched.insert(operation.id).inserted
            do {
                result = try await server.mail("operations/\(operation.id)", method: "PUT", account: account,
                                               ["session": session, "operation": payload, "attemptId": UUID().uuidString])
            } catch let error as URLError where [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code) {
                if first { dispatched.remove(operation.id) }
                throw error
            }
        }
        let isSend = operation.change == .send
        switch result.status {
        case "confirmed":
            let applied = isSend ? operation.targets
                : (result.targets ?? []).filter { $0.outcome == "applied" }.map(\.key.messageId)
            try await database.finish(operation, applied: applied, result: result)
            if isSend { nextCheck.removeAll() }
            if !isSend, applied.count < operation.targets.count {
                emit(.operationFailed(id: operation.id, message: "Some messages could not be changed."))
            }
        case "accepted":
            try await database.postpone(operation, seconds: max(1, (result.retryAfterMs ?? 2000) / 1000), accepted: true)
        case "not_dispatched":
            if result.reason == "blocked_auth" { emit(.status(account: account, .problem(MailError.reconnectAccount.localizedDescription))) }
            try await database.postpone(operation, seconds: max(result.reason == "throttled" ? Self.shortestRest : 1, (result.retryAfterMs ?? 60_000) / 1000))
        case "rejected":
            try await database.finish(operation, applied: [])
            if result.code != "cancelled" {
                emit(.operationFailed(id: operation.id, message: Self.explain(result.code, isSend: isSend)))
            }
        default: // uncertain
            if operation.attempts < 5 {
                try await database.postpone(operation, seconds: 3 * pow(2, Double(operation.attempts)), failed: true)
            } else { try await giveUp(operation) }
        }
    }

    private static func explain(_ code: String?, isSend: Bool) -> String {
        switch code {
        case "not_found": "The message no longer exists."
        case "draft_changed": "The draft was changed somewhere else. Open it again before you discard it."
        case "snooze_expired": "The snooze time has already passed."
        case "snooze_failed", "snooze_cancelled": "The conversation could not be snoozed."
        case "provider_error", nil: isSend ? "The message could not be sent." : "The mail provider refused the change."
        case let code?: isSend ? "The message was not sent: \(code)" : "The change was refused (\(code))."
        }
    }

    /// Takes back a send. It is noted on this Mac first, so the message does not go out when the server cannot be asked now.
    func cancelSend(_ operationId: String) async throws -> Cancellation {
        guard let operation = try await database.cancel(operationId) else { return .tooLate }
        do { return try await withdraw(operation) ? .cancelled : .tooLate } catch {
            wake()
            return operation.accepted || dispatched.contains(operationId) ? .unconfirmed : .cancelled
        }
    }

    /// Tells the server about a cancelled send. It also takes the word for a message it has not seen yet.
    /// Returns false when the message has gone out; it then counts as an ordinary send again.
    private func withdraw(_ operation: Operation) async throws -> Bool {
        struct Answer: Decodable { var status: String }
        let answer: Answer = try await server.mail("operations/\(operation.id)", method: "DELETE", account: account, ["session": session])
        guard answer.status == "cancelled" else {
            try await database.restoreSend(operation)
            return false
        }
        try await database.finish(operation, applied: [])
        return true
    }
}
