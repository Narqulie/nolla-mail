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
        guard let service else { return }
        tasks.forEach { $0.cancel() }
        badgeTask?.cancel()
        await spotlight?.stop()
        spotlight = nil
        // Mail that nobody is signed in for must not show in the system's search. What stays here goes there again after signing in.
        do {
            try await Spotlight.erase()
            if !erase { try await service.database.spotlightAgain() }
        } catch { show(error) }
        await Platform.leaving(service)
        await service.stop()
        erasing = erase
        defer { erasing = false }
        self.service = nil
        (accounts, unsent) = ([], [])
        status = [:]
        startProblem = nil
        undoStack = []
        undoTitle = nil
        Platform.setBadge(0)
        if erase {
            // An open message could otherwise store its text again behind the erasing.
            composing.forEach { $0.stopKeeping() }
            Preview.removeOldFiles()
            if let shared = SharedMail.folder { try? FileManager.default.removeItem(at: shared) }
            if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().removeAllDeliveredNotifications() }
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
        Task { do { try await service.refreshSettings() } catch { settingsRead = .now - 240 } }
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
    static let codeCategory = "code"

    private func observeBadge() {
        guard let database = service?.database else { return }
        badgeTask?.cancel()
        let all = ListQuery(parts: Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, Filter.mailbox(.inbox)) }))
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
        for request in requests {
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
        if !done.isEmpty { center.removeDeliveredNotifications(withIdentifiers: done) }
    }

    private var notifies: Bool {
        !Platform.isActive && Bundle.main.bundleIdentifier != nil && UserDefaults.standard.object(forKey: Self.notificationsKey) as? Bool ?? true
    }

    /// One notification per account for all the mail that came while this device was away.
    private func notifyMissed(_ messages: [Message]) {
        guard notifies, let database = service?.database, let account = messages.first?.accountId else { return }
        Task {
            let name = "missed-\(account)-", center = UNUserNotificationCenter.current()
            // A computer that wakes now and then in the night adds to what is already there. The new one has a name of its own, or
            // else tidying up after the old one could take it along.
            let earlier = await center.deliveredNotifications().map(\.request).filter { $0.identifier.hasPrefix(name) }
            let known = earlier.flatMap { $0.content.userInfo["messages"] as? [String] ?? [] }
            guard let unread = try? await database.unread(among: known + messages.map(\.id), account: account), !unread.isEmpty else { return }
            defer { center.removeDeliveredNotifications(withIdentifiers: earlier.map(\.identifier)) }
            guard unread.count > 1 else { return notify(unread) }
            let content = UNMutableNotificationContent()
            (content.title, content.body) = ("\(unread.count) new messages", Self.senders(of: unread))
            if accounts.count > 1 { content.subtitle = accounts.first { $0.id == account }?.account.email ?? "" }
            content.sound = .default
            content.threadIdentifier = account
            content.userInfo = ["account": account, "messages": unread.map(\.id)]
            try? await center.add(UNNotificationRequest(identifier: name + UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// "Leah, Rina Levi and 3 others".
    static func senders(of messages: [Message]) -> String {
        var names: [String] = []
        for name in messages.map({ Address($0.sender).display }) where !names.contains(name) { names.append(name) }
        if names.count > 3 { names = names.prefix(2) + ["\(names.count - 2) others"] }
        return names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    private func notify(_ messages: [Message]) {
        guard notifies else { return }
        Task {
            // The server may have told of it already.
            let told = Set(await UNUserNotificationCenter.current().deliveredNotifications().compactMap { $0.request.content.userInfo["messageId"] as? String })
            for message in messages.suffix(5) where !told.contains(message.id) { tell(message) }
        }
    }

    private func tell(_ message: Message) {
        let content = UNMutableNotificationContent()
        let sender = Address(message.sender).display
        content.title = sender
        content.subtitle = message.subject
        content.body = message.preview
        if let code = LoginCode.find(subject: message.subject, preview: HTML.plainText(message.preview)) {
            (content.title, content.subtitle, content.body) = (code, "", "\(sender): \(message.subject)")
            content.categoryIdentifier = Self.codeCategory
        }
        content.sound = .default
        content.threadIdentifier = message.accountId
        content.userInfo = ["account": message.accountId, "thread": message.threadId,
                            "code": content.categoryIdentifier == Self.codeCategory ? content.title : ""]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: message.id, content: content, trigger: nil))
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
