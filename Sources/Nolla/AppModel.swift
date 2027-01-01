import AuthenticationServices
import GRDB
import NollaCore
import Observation
import SwiftUI
import UserNotifications

struct Toast: Identifiable {
    let id = UUID()
    var text: String
    var isError = false
    /// Label and action of the button, for example Undo.
    var action: (title: String, run: () -> Void)?
}

/// State shared by all windows: the session, the accounts, undo and notifications.
@Observable
final class AppModel {
    static let shared = AppModel()

    private(set) var service: MailService?
    private(set) var accounts: [MailDatabase.AccountState] = [] { didSet { openWaiting() } }
    private(set) var status: [String: AccountStatus] = [:]
    /// Why the last try to reach the server at the start failed.
    private(set) var startProblem: String?
    private(set) var toast: Toast?
    /// The messages in open windows.
    var composing: [ComposeModel] = []
    private var unsent: [KeptMessage] = []
    /// Text that only this Mac has and no window shows.
    var leftBehind: [KeptMessage] { unsent.filter { kept in !composing.contains { $0.sessionId == kept.id } } }
    /// A conversation a notification asked for. The front mail window takes it.
    var pendingThread: ThreadID?
    /// What to search for, asked from outside a window.
    var pendingSearch: String?
    var signedIn: Bool { service != nil }
    /// The mail of the last session is being deleted. A new session would write to the same file, so it has to wait.
    private(set) var erasing = false
    @ObservationIgnored private var isLeaving = false
    @ObservationIgnored private var mustErase = false
    /// Shows a message to write: a window on the Mac, a sheet on the iPhone. The app sets it as it starts.
    @ObservationIgnored var showComposer: ((ComposeRequest) -> Void)? { didSet { openWaiting() } }
    /// Mail links from other apps, until there is a window and an account to write from.
    @ObservationIgnored private var waitingLinks: [URL] = []

    func open(mailLink url: URL) {
        guard url.scheme?.lowercased() == "mailto" else { return }
        waitingLinks.append(url)
        openWaiting()
    }

    private func openWaiting() {
        guard !waitingLinks.isEmpty, showComposer != nil, let account = accounts.first?.id else { return }
        let links = waitingLinks
        waitingLinks = []
        for link in links { openComposer(ComposeRequest(accountId: account, mailto: link)) }
    }

    /// Opens a message to write. A draft that is open already comes to the front.
    func openComposer(_ request: ComposeRequest) {
        if let open = composing.first(where: { $0.isEditing(request) }) { open.bringForward() } else { showComposer?(request) }
    }

    @ObservationIgnored private var undoStack: [(title: String, run: () async -> Void)] = []
    private(set) var undoTitle: String?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var spotlight: Spotlight?
    @ObservationIgnored private var widgetTask: Task<Void, Never>?
    @ObservationIgnored private var badgeTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var signInSession: ASWebAuthenticationSession?

    private static let serverKey = "server"
    var serverURL: URL? { UserDefaults.standard.url(forKey: Self.serverKey) }

    init() {
        #if DEBUG
        // Lets a development build use the made-up mailbox without the Keychain or a browser.
        let env = ProcessInfo.processInfo.environment
        if let server = env["NOLLA_SERVER"].flatMap(URL.init(string:)), let cookie = env["NOLLA_COOKIE"] {
            connect(server, cookie: cookie)
            return
        }
        #endif
        if let server = serverURL, let cookie = Keychain.session(for: server) { connect(server, cookie: cookie) }
    }

    /// For tests.
    init(service: MailService, accounts: [MailDatabase.AccountState] = []) { (self.service, self.accounts) = (service, accounts) }

    // MARK: Session

    /// Accepts "mail.example.com" as well as a full address. Plain http is only for this computer.
    static func server(from text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard var parts = URLComponents(string: text.contains("://") ? text : "https://\(text)"),
              let host = parts.host, !host.isEmpty else { return nil }
        guard parts.scheme == "https" || (parts.scheme == "http" && ["localhost", "127.0.0.1"].contains(host)) else { return nil }
        (parts.path, parts.query, parts.fragment, parts.user, parts.password) = ("", nil, nil, nil, nil)
        return parts.url
    }

    func signIn(server: URL, provider: String) async throws {
        let flow = SignIn(baseURL: server, provider: provider)
        let anchor = WindowAnchor()
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: flow.url, callback: .customScheme(SignIn.callbackScheme)) { @Sendable url, error in
                // Called on a background queue. Without @Sendable the closure belongs to the main actor and Swift stops the app.
                if let url { continuation.resume(returning: url) } else {
                    continuation.resume(throwing: error ?? MailError.server("Sign-in did not complete. Try again."))
                }
            }
            session.presentationContextProvider = anchor
            signInSession = session
            session.start()
        }
        withExtendedLifetime(anchor) { signInSession = nil }
        let cookie = try await flow.finish(callback: callback)
        try Keychain.setSession(cookie, for: server)
        UserDefaults.standard.set(server, forKey: Self.serverKey)
        connect(server, cookie: cookie)
    }

    private func connect(_ server: URL, cookie: String) {
        do {
            let folder = URL.applicationSupportDirectory.appending(path: "Nolla/\(server.host ?? "server")-\(server.port ?? 443)")
            let database = try MailDatabase(url: folder.appending(path: "mail.sqlite"))
            let service = MailService(server: Server(baseURL: server, cookie: cookie), database: database)
            self.service = service
            Platform.connected(service, folder: folder)
            spotlight = Spotlight(database)
            tasks = [
                Task { [weak self] in
                    do {
                        for try await accounts in database.accounts().values(in: database.pool) {
                            guard !Task.isCancelled else { return }
                            let gone = Set(self?.accounts.map(\.id) ?? []).subtracting(accounts.map(\.id))
                            if !gone.isEmpty { Spotlight.forget(gone) }
                            self?.accounts = accounts
                            self?.observeBadge()
                        }
                    } catch { self?.show(error) }
                },
                Task { [weak self] in
                    do { for try await unsent in database.unsent().values(in: database.pool) { self?.unsent = unsent } } catch { self?.show(error) }
                },
                Task(priority: .utility) { try? await database.indexAgain() },
                Task { [weak self] in do { for try await _ in database.unreadMark().values(in: database.pool) { await self?.tidyNotifications() } } catch {} },
                Task { [weak self] in for await event in service.events { self?.handle(event) } },
                Task { [weak self] in
                    try? await service.startOffline()
                    // Retried until the server answers, since labels, tabs and new accounts come with it.
                    var pause = 30.0
                    while !Task.isCancelled {
                        do {
                            try await service.start()
                            self?.startProblem = nil
                            return
                        } catch MailError.signedOut {
                            self?.handle(.signedOut)
                            return
                        } catch { self?.startProblem = error.localizedDescription }
                        try? await Task.sleep(for: .seconds(pause))
                        // Without an account nothing works yet, and the user is waiting for the server to come back.
                        if self?.accounts.isEmpty == false { pause = min(900, pause * 2) }
                    }
                },
            ]
            if Bundle.main.bundleIdentifier != nil {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { @Sendable _, _ in }
            }
        } catch { show(error) }
    }

    /// What signing out would lose, in a sentence for the question before it.
    func lossAtSignOut() async -> String {
        guard let waiting = try? await service?.database.waiting() else { return " Nolla could not check whether mail is still waiting to be sent." }
        let changes = waiting.changes - waiting.messages, unsent = waiting.messages + leftBehind.count
        let signatures = (try? await service?.database.writtenSignatures()) ?? 0
        let parts = [(unsent, unsent == 1 ? "1 message that is not sent" : "\(unsent) messages that are not sent"),
                     (changes, changes == 1 ? "1 change the server does not have yet" : "\(changes) changes the server does not have yet"),
                     (signatures, signatures == 1 ? "1 signature written on this \(Platform.device)" : "\(signatures) signatures written on this \(Platform.device)")]
            .filter { $0.0 > 0 }.map(\.1)
        let open = composing.filter(\.hasContent).count
        return (parts.isEmpty ? "" : " You would lose \(parts.formatted(.list(type: .and).locale(Locale(identifier: "en")))).")
            + (open == 0 ? "" : open == 1 ? " A message is open. What is not in Drafts yet is erased with it." : " \(open) messages are open. What is not in Drafts yet is erased with them.")
    }

    /// Ends the session. The mail on this Mac goes too, unless the server ended it and the user will sign in again.
    func signOut(erase: Bool) async {
        // Two mailboxes can both hear that the session is over.
        guard let service else { return }
        mustErase = mustErase || erase
        guard !isLeaving else { return }
        isLeaving = true
        defer { (isLeaving, mustErase) = (false, false) }
        tasks.forEach { $0.cancel() }
        badgeTask?.cancel()
        widgetTask?.cancel()
        // Without their entry here they tell of nothing more.
        let running = sortings.values
        sortings = [:]
        for task in running { task.cancel() }
        for task in running { await task.value }
        await spotlight?.stop()
        spotlight = nil
        // Mail that nobody is signed in for must not show in the system's search. What stays here goes there again after signing in.
        do {
            try await Spotlight.erase()
            if !erase { try await service.database.spotlightAgain() }
        } catch { show(error) }
        await Platform.leaving(service)
        await service.stop()
        // The user can have asked for it while the server's own sign-out was on its way.
        let erase = mustErase
        erasing = erase
        defer { erasing = false }
        self.service = nil
        (accounts, unsent) = ([], [])
        status = [:]
        startProblem = nil
        undoStack = []
        undoTitle = nil
        (autoArchived, settingsRead) = ([:], .distantPast)
        Platform.setBadge(0)
        if erase {
            // An open message could otherwise store its text again behind the erasing.
            composing.forEach { $0.stopKeeping() }
            Preview.removeOldFiles()
            if let shared = SharedMail.folder { try? FileManager.default.removeItem(at: shared) }
            if Bundle.main.bundleIdentifier != nil {
                UNUserNotificationCenter.current().removeAllDeliveredNotifications()
                UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
            }
            // These name people who wrote to the user.
            notifyChoices = NotifyChoices()
            for key in [Self.trustedKey, InvitationCard.answersKey] { UserDefaults.standard.removeObject(forKey: key) }
            do { try await service.database.eraseAll() } catch { show(error) }
            // The session ends after that. If Nolla is killed before, the next start opens the mailbox, and the user can see
            // that it is still here. The server may be away, and signing out here does not depend on it.
            Task { try? await service.endSession() }
        }
        guard let serverURL else { return }
        do { try Keychain.setSession(nil, for: serverURL) } catch {
            // Without an address, the next start does not sign in with what is left.
            UserDefaults.standard.removeObject(forKey: Self.serverKey)
            show(error)
        }
    }

    private func handle(_ event: EngineEvent) {
        switch event {
        case .status(let account, let new): if status[account] != new { status[account] = new }
        case .operationFailed(_, let message): show(Toast(text: message, isError: true))
        case .newMail(let messages): notify(messages)
        case .missedMail(let messages): notifyMissed(messages)
        case .signedOut:
            Task {
                await signOut(erase: false)
                show(MailError.signedOut)
            }
        }
    }

    // MARK: Changes and undo

    func perform(_ change: Change, on messages: [Message], title: String? = nil) {
        perform([Step(change, messages)], toast: title, name: change.name)
    }

    /// Several changes that are one act for the user, and one undo. Without a toast there is nothing to undo either.
    func perform(_ steps: [Step], toast: String?, name: String) {
        let steps = steps.filter { !$0.messages.isEmpty }
        guard let service, !steps.isEmpty else { return }
        Task {
            var undo: [Step] = []
            do { for step in steps { undo = (try await service.perform(step.change, on: step.messages) ?? []) + undo } } catch { return show(error) }
            guard let toast else { return }
            guard !undo.isEmpty else { return show(Toast(text: toast)) }
            pushUndo(toast: toast, name: name) { [undo] in
                do {
                    var changed = false
                    for step in undo where try await service.perform(step.change, on: step.messages) != nil { changed = true }
                    if !changed { AppModel.shared.show(Toast(text: "There was nothing left to undo.")) }
                } catch { AppModel.shared.show(error) }
            }
        }
    }

    // MARK: Inbox folding

    static let bundleKey = "bundleInbox", groupKey = "groupBySender"

    /// This Mac's own choice, or else what is set in Inbox Zero.
    func bundling(_ setting: KeyPath<InboxPreferences, Bool>, key: String, accounts: [MailDatabase.AccountState]) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? accounts.contains { $0.preferences[keyPath: setting] }
    }

    /// Tabs and labels can change in the web app.
    /// Asked for at most every five minutes, and one minute after a failure. These requests are outside the engines' share.
    @ObservationIgnored private var settingsRead = Date.distantPast
    func refreshSettings() {
        guard let service, settingsRead < .now - 300 else { return }
        settingsRead = .now
        Task {
            do { try await service.refreshSettings() } catch { settingsRead = .now - 240 }
            // A menu in the list is drawn once, so what it says has to be known before.
            for account in accounts where !account.account.disconnected {
                let asked = Date.now
                for (email, state) in (try? await service.autoArchivedSenders(account: account.id)) ?? [] {
                    let sender = Sender(account: account.id, email: email.lowercased())
                    if self.service === service, autoArchived[sender].map({ $0.asked < asked }) != false { autoArchived[sender] = (state, asked) }
                }
            }
        }
    }

    func send(_ mail: OutgoingMail, account: String, reopen: @escaping () -> Void) async throws {
        guard let service else { throw MailError.signedOut }
        let id = try await service.send(mail, account: account)
        pushUndo(toast: "Sending", name: "Send", seconds: Double(MailDatabase.undoSendSeconds)) { [weak self] in
            do {
                switch try await service.cancelSend(id, account: account) {
                case .cancelled: reopen()
                case .unconfirmed:
                    reopen()
                    self?.show(Toast(text: "The server cannot be reached, so the message may still go out.", isError: true))
                case .tooLate: self?.show(Toast(text: "This can no longer be undone. Look in Sent.", isError: true))
                }
            } catch { self?.show(error) }
        }
    }

    /// `toast` says what happened; `name` completes "Undo …" in the Edit menu.
    func pushUndo(toast: String, name: String, seconds: Double = 8, _ run: @escaping () async -> Void) {
        undoStack = undoStack.suffix(19) + [(name, run)]
        undoTitle = "Undo \(name)"
        show(Toast(text: toast, action: ("Undo", { [weak self] in self?.undo() })), seconds: seconds)
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        undoTitle = undoStack.last.map { "Undo \($0.title)" }
        toast = nil
        Task { await last.run() }
    }

    func show(_ error: any Error) {
        if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin || error is CancellationError { return }
        show(Toast(text: error.localizedDescription, isError: true))
    }

    /// Hands a saved draft to the server to send later or to follow up on. Undo takes it back while it can.
    func schedule(_ mail: OutgoingMail, request: String, sendAt: Date?, remindAt: Date?, account: String, reopen: @escaping () -> Void) async throws {
        guard let service else { throw MailError.signedOut }
        let id = try await service.schedule(mail, request: request, sendAt: sendAt, remindAt: remindAt, account: account)
        let format = Date.FormatStyle.dateTime.weekday().day().month().hour().minute()
        guard let sendAt else {
            // Sent at once, so there is nothing left to take back.
            return show(Toast(text: "Sent. You will be reminded \(remindAt?.formatted(format) ?? "") if nobody replies."))
        }
        pushUndo(toast: "Will be sent \(sendAt.formatted(format))", name: "Send Later") {
            do {
                try await service.cancelScheduled(id, account: account)
                reopen()
            } catch { AppModel.shared.show(error) }
        }
    }

    func show(_ new: Toast, seconds: Double = 8) {
        toast = new
        AccessibilityNotification.Announcement(new.text).post()
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { toast = nil }
        }
    }

    // MARK: Notifications

    static let notificationsKey = "notifications"
    static let languageKey = "translateTo"
    static var translationLanguage: String {
        UserDefaults.standard.string(forKey: languageKey).flatMap { $0.isEmpty ? nil : $0 } ?? Locale.current.language.languageCode?.identifier ?? "en"
    }
    static let codeCategory = "code", mailCategory = "mail"
    static let choicesKey = "notifyChoices"
    /// It stays on this device, since the server has no place for it.
    var notifyChoices = UserDefaults.standard.data(forKey: choicesKey).flatMap { try? JSONDecoder().decode(NotifyChoices.self, from: $0) } ?? NotifyChoices() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(notifyChoices), forKey: Self.choicesKey) }
    }
    /// The two answers a notification offers. False for any other.
    func answer(_ action: String, sender: String?) -> Bool {
        guard let level = [Self.always: NotifyLevel.notify, Self.never: .off][action] else { return false }
        if let sender, !sender.isEmpty { notifyChoices.senders[sender] = level }
        return true
    }
    private static let always = "always", never = "never"
    static var mailActions: UNNotificationCategory {
        UNNotificationCategory(identifier: mailCategory, actions: [
            UNNotificationAction(identifier: never, title: "Never Notify About This Sender", icon: .init(systemImageName: "bell.slash")),
            UNNotificationAction(identifier: always, title: "Always Notify About This Sender", icon: .init(systemImageName: "bell")),
        ], intentIdentifiers: [])
    }

    // MARK: Auto-archived senders

    private struct Sender: Hashable { var account, email: String }
    private var autoArchived: [Sender: (state: AutoArchive, asked: Date)] = [:]
    @ObservationIgnored private var asking: [Sender: Task<AutoArchive, any Error>] = [:]

    /// Nil when the server has not been asked.
    func autoArchive(of message: Message) -> AutoArchive? { autoArchived[Self.sender(of: message)]?.state }

    /// Asks the server, unless it did so a short while ago. The web app can change it too.
    @discardableResult
    func learnAutoArchive(_ message: Message) async throws -> AutoArchive {
        let sender = Self.sender(of: message)
        if let known = autoArchived[sender], known.asked.timeIntervalSinceNow > -600 { return known.state }
        guard let service else { throw MailError.signedOut }
        let asked = Date.now, task = asking[sender] ?? Task { try await service.autoArchive(of: sender.email, account: sender.account) }
        asking[sender] = task
        defer { asking[sender] = nil }
        let state = try await task.value
        // The user can have changed it meanwhile.
        if let known = autoArchived[sender], known.asked > asked { return known.state }
        if self.service === service { autoArchived[sender] = (state, asked) }
        return state
    }

    func noteAutoArchive(_ on: Bool, _ email: String, account: String) {
        if accounts.contains(where: { $0.id == account }) { autoArchived[Sender(account: account, email: email.lowercased())] = (on ? .on : .off, .now) }
    }
    private static func sender(of message: Message) -> Sender { Sender(account: message.accountId, email: Address(message.sender).email.lowercased()) }

    private func observeBadge() {
        guard let database = service?.database else { return }
        badgeTask?.cancel()
        let all = ListQuery(parts: Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, Filter.mailbox(.inbox)) }))
        #if os(iOS)
        let unread = ListQuery(parts: all.parts.mapValues { .all([$0, .read(false)]) })
        widgetTask?.cancel()
        widgetTask = Task { do { for try await threads in database.threads(unread, limit: 3).values(in: database.pool) { Platform.showUnread(threads) } } catch {} }
        #endif
        badgeTask = Task {
            do {
                for try await counts in database.unreadCounts(["all": all]).values(in: database.pool) {
                    Platform.setBadge(counts["all"] ?? 0)
                }
            } catch {}
        }
    }

    /// Takes away the notifications of mail that was read, archived or deleted, here or on another device.
    func tidyNotifications() async {
        guard Bundle.main.bundleIdentifier != nil, let database = service?.database else { return }
        let center = UNUserNotificationCenter.current()
        var done: [String] = []
        let requests = await center.deliveredNotifications().map(\.request), shown = Set(requests.map(\.identifier))
        for request in await requests + center.pendingNotificationRequests() {
            let info = request.content.userInfo
            if let id = info["messageId"] as? String, let account = info["emailAccountId"] as? String {
                // The server told of it. It can be faster than the mail, which is then not here yet.
                guard let known = try? await database.message(anyOf: [id], account: account) else { continue }
                if shown.contains(id) || known.read || !known.inbox { done.append(request.identifier) }
            }
            // The server's login codes do not say which message they are from.
            guard let account = info["account"] as? String else { continue }
            let ids = info["messages"] as? [String] ?? [request.identifier]
            if let left = try? await database.unread(among: ids, account: account), left.isEmpty { done.append(request.identifier) }
        }
        guard !done.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: done)
        center.removePendingNotificationRequests(withIdentifiers: done)
    }

    private var notifies: Bool {
        !Platform.isActive && Bundle.main.bundleIdentifier != nil && UserDefaults.standard.object(forKey: Self.notificationsKey) as? Bool ?? true
    }

    /// One notification per account for all the mail that came while this device was away.
    private func notifyMissed(_ messages: [Message]) {
        guard notifies, let service, let account = messages.first?.accountId else { return }
        let database = service.database, id = UUID()
        sortings[id] = Task { await Platform.finish {
            defer { sortings[id] = nil }
            let name = "missed-\(account)-", center = UNUserNotificationCenter.current()
            // A computer that wakes now and then in the night adds to what is already there. The new one has a name of its own, or
            // else tidying up after the old one could take it along.
            let earlier = await center.deliveredNotifications().map(\.request).filter { $0.identifier.hasPrefix(name) }
            let known = earlier.flatMap { $0.content.userInfo["messages"] as? [String] ?? [] }
            guard let all = try? await database.unread(among: known + messages.map(\.id), account: account), !all.isEmpty else { return }
            defer { center.removeDeliveredNotifications(withIdentifiers: earlier.map(\.identifier)) }
            // This mail came a while ago and has been sorted. When the server cannot say how, all of it counts.
            let runs = await MailService.within(10) {
                var runs: [String: [RuleRun]] = [:]
                for start in stride(from: 0, to: all.count, by: 50) { runs.merge(try await service.sorting(of: Array(all[start..<min(start + 50, all.count)]))) { $1 } }
                return runs
            }
            guard sortings[id] != nil else { return }
            let decided = all.map { ($0, decide($0, runs?[$0.id])) }.filter { $0.1.level > .off }
            let unread = decided.map(\.0), isLoud = decided.contains { $0.1.level == .notify }
            guard unread.count > 1 else {
                if let (message, notice) = decided.first { await tell(message, notice) }
                return
            }
            let content = UNMutableNotificationContent()
            (content.title, content.body) = ("\(unread.count) new messages", Self.senders(of: decided.filter { !isLoud || $0.1.level == .notify }.map(\.0)))
            if accounts.count > 1 { content.subtitle = accounts.first { $0.id == account }?.account.email ?? "" }
            if isLoud { content.sound = .default } else { content.interruptionLevel = .passive }
            content.threadIdentifier = account
            content.userInfo = ["account": account, "messages": unread.map(\.id)]
            try? await center.add(UNNotificationRequest(identifier: name + UUID().uuidString, content: content, trigger: nil))
        } }
    }

    /// "Leah, Rina Levi and 3 others".
    static func senders(of messages: [Message]) -> String {
        var names: [String] = []
        for name in messages.map({ Address($0.sender).display }) where !names.contains(name) { names.append(name) }
        if names.count > 3 { names = names.prefix(2) + ["\(names.count - 2) others"] }
        return names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    /// How long new mail waits for Inbox Zero to sort it.
    private static let patience = 20.0
    private var sortings: [UUID: Task<Void, Never>] = [:]
    /// Returns when the notifications of all mail so far are out. At `end` what is known by then has to do.
    func finishNotifying(by end: Date) async {
        let running = Array(sortings.values)
        let limit = Task {
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow)))
            running.forEach { $0.cancel() }
        }
        for task in running { await task.value }
        limit.cancel()
    }

    private func decide(_ message: Message, _ runs: [RuleRun]?) -> MailService.Notice {
        Self.code(in: message) != nil ? (.notify, nil) : notifyChoices.decide(from: message.sender, account: message.accountId, runs: runs)
    }
    private static func code(in message: Message) -> String? { LoginCode.find(subject: message.subject, preview: HTML.plainText(message.preview)) }

    private func notify(_ messages: [Message]) {
        guard notifies, let service else { return }
        let id = UUID(), end = Date.now + Self.patience
        sortings[id] = Task {
            var unsorted: [Message] = []
            for message in messages {
                if Self.code(in: message) != nil || notifyChoices.senders[NotifyChoices.key(for: message.sender)] != nil {
                    await tell(message, decide(message, nil))
                } else {
                    // The system shows this one by itself, also when Nolla is put to sleep or the server never answers.
                    await tell(message, (.notify, nil), at: end)
                    unsorted.append(message)
                }
            }
            await Platform.finish {
                await service.sort(unsorted, until: end - 2, serverTells: Platform.serverTells, decide: decide) { if self.sortings[id] != nil { await self.tell($0, $1) } }
            }
            sortings[id] = nil
        }
    }

    /// Off takes back what was to come.
    private func tell(_ message: Message, _ notice: MailService.Notice, at date: Date? = nil) async {
        let center = UNUserNotificationCenter.current(), (level, reason) = notice
        guard level > .off else { return center.removePendingNotificationRequests(withIdentifiers: [message.id]) }
        let content = UNMutableNotificationContent()
        let sender = Address(message.sender).display
        content.title = sender
        content.subtitle = message.subject
        content.body = [reason, message.preview].compactMap { $0 }.joined(separator: " · ")
        content.categoryIdentifier = Self.mailCategory
        if let code = Self.code(in: message) {
            (content.title, content.subtitle, content.body) = (code, "", "\(sender): \(message.subject)")
            content.categoryIdentifier = Self.codeCategory
        }
        if level == .notify { content.sound = .default } else { content.interruptionLevel = .passive }
        content.threadIdentifier = message.accountId
        content.userInfo = ["account": message.accountId, "thread": message.threadId,
                            "sender": NotifyChoices.key(for: message.sender),
                            "code": content.categoryIdentifier == Self.codeCategory ? content.title : ""]
        let request = UNNotificationRequest(identifier: message.id, content: content, trigger: date.map { UNTimeIntervalNotificationTrigger(timeInterval: max(1, $0.timeIntervalSinceNow), repeats: false) })
        // The server may have told of it already.
        let isTold = await center.deliveredNotifications().contains { $0.request.content.userInfo["messageId"] as? String == message.id }
        // One that waits for its time stays when another of the same name is shown at once.
        center.removePendingNotificationRequests(withIdentifiers: [message.id])
        if !isTold { try? await center.add(request) }
    }

    /// Opens a message that was chosen in the system's search.
    func open(spotlight id: String) {
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let database = service?.database else { return }
        Task {
            if let message = try? await database.message(anyOf: [parts[1]], account: parts[0]) { open(ThreadID(accountId: parts[0], threadId: message.threadId)) } else {
                show(Toast(text: "This mail is no longer on this \(Platform.device).", isError: true))
            }
        }
    }

    func open(_ thread: ThreadID) {
        pendingThread = thread
        Platform.bringForward()
    }

    // MARK: Remote images

    static let remoteImagesKey = "remoteImages"
    private static let trustedKey = "remoteImageSenders"

    func allowsImages(from sender: String) -> Bool {
        UserDefaults.standard.bool(forKey: Self.remoteImagesKey)
            || UserDefaults.standard.stringArray(forKey: Self.trustedKey)?.contains(Address(sender).email.lowercased()) == true
    }

    func alwaysAllowImages(from sender: String) {
        let all = Set(UserDefaults.standard.stringArray(forKey: Self.trustedKey) ?? []).union([Address(sender).email.lowercased()])
        UserDefaults.standard.set(all.sorted(), forKey: Self.trustedKey)
    }
}

extension Change {
    var name: String {
        switch self {
        case .archive: "Archive"
        case .unarchive: "Move to Inbox"
        case .trash: "Move to Trash"
        case .restore: "Restore"
        case .read(let value): value ? "Mark as Read" : "Mark as Unread"
        case .starred(let value): value ? "Add Star" : "Remove Star"
        case .spam(let value): value ? "Mark as Spam" : "Not Spam"
        case .label(_, let present): present ? "Add Label" : "Remove Label"
        case .snooze: "Snooze"
        case .move: "Move"
        case .discardDraft: "Discard Draft"
        case .send: "Send"
        }
    }
}

private final class WindowAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { Platform.signInAnchor }
}
