import NollaCore
import SwiftUI

/// One conversation with the server's assistant. It belongs to one account, whose mail is all its tools can reach.
@Observable
final class AssistantChat {
    let accountId: String
    private(set) var messages: [ChatMessage] = []
    private(set) var busy = false
    private(set) var problem: String?
    /// Results of what the user confirmed, by tool call. The stored chat has them too, but only after a reload.
    private(set) var confirmed: [String: JSON] = [:]
    private(set) var confirming: Set<String> = []
    private(set) var dismissed: Set<String> = []
    private(set) var edited: Set<String> = []
    /// Conversations archived from a card in this chat.
    private(set) var archived: Set<String> = []

    @ObservationIgnored private let window: WindowModel
    @ObservationIgnored let chatId: String
    @ObservationIgnored private var replyId: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var handled: [String: [String]] = [:]
    @ObservationIgnored private var screenCalls: Set<String> = []

    init(window: WindowModel, accountId: String, chatId: String = UUID().uuidString.lowercased()) {
        (self.window, self.accountId, self.chatId) = (window, accountId, chatId)
    }

    var mentioned: [String: MentionedMail] { ChatText.mentioned(in: messages) }
    var questions: [ChatMessage] { messages.filter(\.isUser) }

    /// What came after the question with this number.
    func replies(to question: Int) -> [ChatMessage] {
        let starts = messages.indices.filter { messages[$0].isUser }
        guard starts.indices.contains(question) else { return [] }
        let end = starts.indices.contains(question + 1) ? starts[question + 1] : messages.endIndex
        return Array(messages[(starts[question] + 1)..<end])
    }

    func cancel() { task?.cancel() }

    /// Waits for the reply, also when it is stopped or picked up again on the way. False when the chat was left.
    func finish() async -> Bool {
        while busy {
            guard let task, !task.isCancelled else { return false }
            await task.value
        }
        return true
    }

    func load(changed: @escaping () -> Void) {
        busy = true
        task = Task { await follow(changed: changed) }
    }

    /// Loads the stored chat, again until the server has finished the reply it is writing.
    private func follow(changed: () -> Void = {}) async {
        guard let service = window.app.service else { return }
        defer { if !Task.isCancelled { busy = false } }
        do {
            for _ in 0..<200 {
                let chat = try await service.chat(chatId, account: accountId)
                guard !Task.isCancelled else { return }
                messages = chat.messages
                for call in messages.flatMap(\.tools) { recall(call) }
                changed()
                guard chat.busy else { return }
                try await Task.sleep(for: .seconds(3))
            }
        } catch is CancellationError {} catch { problem = error.localizedDescription }
    }

    // MARK: Asking

    /// `note` is what Nolla adds for the assistant. Only a chat that `steers` may change what the window shows.
    /// `unsent` gets the reason when the server did not take the question.
    func ask(_ text: String, note: String? = nil, steers: Bool = true, unsent: @escaping (String) -> Void) {
        guard !busy, let service = window.app.service else { return }
        (problem, busy, replyId) = (nil, true, nil)
        let first = messages.isEmpty, chat = chatId, account = accountId, before = messages, handled = handled
        let texts = [text, note].compactMap(\.self).filter { !$0.isEmpty }
        messages.append(ChatMessage(id: UUID().uuidString, isUser: true, parts: texts.map { .text($0) }))
        task = Task {
            do {
                let reply = try await service.ask(texts, chat: chat, view: mailView, handled: handled, account: account)
                self.handled = [:]
                if first { Task { try? await service.renameChat(chat, text.prefix(60).description, account: account) } }
                do {
                    for try await message in reply {
                        guard !Task.isCancelled else { return }
                        replyId = message.id
                        if messages.last?.isUser == false { messages[messages.count - 1] = message } else { messages.append(message) }
                        if steers { followScreen(message) }
                    }
                    guard !Task.isCancelled else { return }
                    busy = false
                    await settle()
                } catch is CancellationError {} catch {
                    // The server keeps writing when the connection breaks, so the rest is picked up from there.
                    if !Task.isCancelled { await follow() }
                }
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                (messages, busy) = (before, false)
                unsent(error.localizedDescription)
            }
        }
    }

    func stop() {
        guard busy, let service = window.app.service else { return }
        let id = replyId, chat = chatId, account = accountId
        task?.cancel()
        task = Task {
            if let id { try? await service.stopReply(id, chat: chat, account: account) }
            await follow()
        }
    }

    /// Takes in what the reply changed on the server.
    private func settle() async {
        guard let reply = messages.last, !reply.isUser, let service = window.app.service else { return }
        let done = reply.tools.filter { !$0.running && $0.problem == nil }
        if done.contains(where: { ["manageSplitInbox", "updateAssistantSettings", "createRule", "updateRule", "manageInbox"].contains($0.name) }) {
            try? await service.refreshSettings()
        }
        if let tab = done.last(where: { $0.name == "manageSplitInbox" && ["create", "update"].contains($0.output["action"].string) })?.output["split"]["name"].string {
            for _ in 0..<20 where !window.inboxTabs.contains(tab) { try? await Task.sleep(for: .milliseconds(100)) }
            window.showInbox(tab: tab)
        }
        await service.checkForMail()
    }

    /// The assistant can point the window at mail. Only while it is answering, never from an old chat.
    private func followScreen(_ message: ChatMessage) {
        for call in message.tools where call.name == "controlMailScreen" && call.input != .null && screenCalls.insert(call.id).inserted {
            let ids = call.input["threadIds"].strings.map { ThreadID(accountId: accountId, threadId: $0) }
            switch call.input["action"].string {
            case "search": if let query = call.input["query"].string { window.searchText = query }
            case "open_thread" where ids.count == 1, "select_threads" where !ids.isEmpty: window.reveal(ids)
            default: break
            }
        }
    }

    // MARK: What the assistant is told

    /// What the window shows, without any mail content.
    private var mailView: JSON {
        let place: JSON
        func named(_ kind: String, _ name: String) -> JSON { .object(["kind": .string(kind), "name": .string(name)]) }
        if window.isSearching {
            place = .object(["kind": .string("search"), "query": .string(window.searchText)])
        } else if case .label(let name) = window.place {
            place = named("label", name)
        } else if window.place == .mailbox(.inbox), let tab = window.openTab, let found = window.splits(named: tab).first(where: { $0.account.id == accountId }) {
            place = .object(["kind": .string("split"), "name": .string(tab), "matchAll": .bool(found.split.matchAll), "filters": .array(found.split.filters.map { filter in
                let label = filter.kind == "LABEL" ? found.account.labels.first { $0.id == filter.value }?.name : nil
                return .object(["kind": .string(filter.kind), "value": (label ?? filter.value).map(JSON.string) ?? .null])
            })])
        } else { place = named("mailbox", window.place.title) }
        let selected = window.selectedThreads.filter { $0.id.accountId == accountId }
        return .object([
            "view": place, "allAccounts": .bool(window.accountId == nil && window.app.accounts.count > 1), "selectedCount": .number(Double(selected.count)),
            "selectedThreads": .array(selected.prefix(50).map { .object(["threadId": .string($0.id.threadId), "messageId": .string($0.newest.id)]) }),
        ])
    }

    // MARK: Cards

    func open(_ mail: MentionedMail) { window.reveal([ThreadID(accountId: accountId, threadId: mail.threadId)]) }

    func archive(_ mail: MentionedMail) {
        guard let service = window.app.service else { return }
        let id = ThreadID(accountId: accountId, threadId: mail.threadId)
        Task {
            do {
                try await service.completeThread(id)
                let messages = try await service.database.messages(in: id)
                window.app.perform(.archive, on: messages.filter(\.inbox), title: "Archived")
                archived.insert(mail.threadId)
                handled["archive_threads", default: []].append(mail.threadId)
            } catch { window.app.show(error) }
        }
    }

    func dismiss(_ call: ToolCall, edited moved: Bool = false) {
        dismissed.insert(call.id)
        if moved {
            edited.insert(call.id)
            Self.remember(call.id, as: Self.editedKey)
        }
    }

    // The server still lists as waiting what this app settled itself. A mail must not go out twice, so it is remembered here.
    private static let approvedKey = "approvedCalls", editedKey = "editedCalls"
    /// Approvals being carried out in any window.
    private static var underway: Set<String> = []

    private static func remembers(_ id: String, as key: String) -> Bool { UserDefaults.standard.stringArray(forKey: key)?.contains(id) == true }
    private static func remember(_ id: String, as key: String) {
        UserDefaults.standard.set(Array(((UserDefaults.standard.stringArray(forKey: key) ?? []) + [id]).suffix(500)), forKey: key)
    }

    /// Takes in what another window, or an earlier run, did about a card. Returns whether it is settled.
    @discardableResult
    private func recall(_ call: ToolCall) -> Bool {
        if Self.remembers(call.id, as: Self.approvedKey) { confirmed[call.id] = .null } else if Self.remembers(call.id, as: Self.editedKey) {
            dismissed.insert(call.id)
            edited.insert(call.id)
        } else { return false }
        return true
    }

    /// Who each prepared reply goes to, by tool call. Mail can ask for replies to an address that is not its sender's.
    private(set) var replyRecipients: [String: String] = [:]
    private(set) var lookupsFailed: Set<String> = []

    func findReplyRecipient(for call: ToolCall) async {
        guard replyRecipients[call.id] == nil, let service = window.app.service else { return }
        do {
            var message = try await original(of: call, service)
            // Inbox Zero, when it sends the reply itself, answers the user's own mail to the user.
            if !call.dynamic { message.sent = false }
            replyRecipients[call.id] = try await service.replyRecipient(of: message)
        } catch is CancellationError {} catch { lookupsFailed.insert(call.id) }
    }

    private func original(of call: ToolCall, _ service: MailService) async throws -> Message {
        if let thread = call.output["reference"]["threadId"].string { try await service.completeThread(ThreadID(accountId: accountId, threadId: thread)) }
        guard let id = call.output["pendingAction"]["messageId"].string, let message = try await service.database.message(anyOf: [id], account: accountId) else {
            throw MailError.server("The message this is about could not be loaded.")
        }
        return message
    }

    /// Which mail a prepared reply or forward is about, and whether that mail was sent to this mailbox.
    func source(of call: ToolCall) async -> (messageId: String, addressed: Bool)? {
        guard let service = window.app.service, let message = try? await original(of: call, service),
              let id = try? await service.header("message-id", of: message), !id.isEmpty else { return nil }
        let own = window.app.accounts.first { $0.id == accountId }?.account.email.lowercased()
        return (id, (message.recipients + message.cc).contains { Address($0).email.lowercased() == own })
    }

    /// Hands the text to a compose window, where it can get files, a signature or a time. The card is done with then.
    func edit(_ call: ToolCall, text: String) async {
        guard !recall(call), !Self.underway.contains(call.id) else { return }
        do {
            let request = try await request(for: call, text: text)
            guard !recall(call), !Self.underway.contains(call.id) else { return }
            dismiss(call, edited: true)
            window.app.openComposer(request)
        } catch { window.app.show(error) }
    }

    /// The message the assistant prepared, for a compose window.
    func request(for call: ToolCall, text: String) async throws -> ComposeRequest {
        let plan = call.output["pendingAction"]
        var request = ComposeRequest(accountId: accountId, to: plan["to"].string ?? "")
        if plan["messageId"].string != nil, let service = window.app.service {
            request = ComposeRequest(kind: call.pendingAction == "forward_email" ? .forward : .reply, message: try await original(of: call, service))
            if request.kind == .reply { request.to = replyRecipients[call.id] ?? "" } else { request.to = plan["to"].string ?? "" }
        }
        (request.subject, request.cc, request.bcc, request.text) = (plan["subject"].string ?? "", plan["cc"].string ?? "", plan["bcc"].string ?? "", text)
        return request
    }

    /// Does what the user approved without the server's approval call, which knows nothing of tools that Claude Code ran.
    private func approveHere(_ call: ToolCall, action: String, text: String, service: MailService) async throws {
        switch action {
        case _ where ToolCall.isMail(action):
            let request = try await request(for: call, text: text), compose = ComposeModel(app: window.app)
            await compose.open(request)
            // Signing out has to find its text too.
            window.app.composing.append(compose)
            let sent = await compose.send(unattended: true)
            window.app.composing.removeAll { $0 === compose }
            // A forgotten attachment or a wrong address is settled in the window.
            guard sent else {
                ComposeModel.undone[request.id] = compose
                window.app.openComposer(request)
                return dismiss(call, edited: true)
            }
        case "trash_threads", "delete_drafts":
            var messages: [Message] = []
            for id in call.output["pendingAction"]["threadIds"].strings.map({ ThreadID(accountId: accountId, threadId: $0) }) {
                try await service.completeThread(id)
                messages += try await service.database.messages(in: id)
            }
            if action == "trash_threads" { window.app.perform(.trash, on: messages.filter { !$0.trash }, title: "Moved to trash") } else {
                for draft in messages where draft.draft { try await service.discardDraft(service.draft(for: draft).draftId, account: accountId) }
            }
        default: throw MailError.server("Nothing was changed. Inbox Zero cannot take this approval while Claude Code is its AI. Make the change in its web app’s settings.")
        }
        confirmed[call.id] = .null
        Self.remember(call.id, as: Self.approvedKey)
    }

    func confirm(_ call: ToolCall, in message: ChatMessage, text: String, changed: Bool) {
        guard let service = window.app.service, let action = call.pendingAction, !recall(call), Self.underway.insert(call.id).inserted else { return }
        confirming.insert(call.id)
        Task {
            defer {
                confirming.remove(call.id)
                Self.underway.remove(call.id)
            }
            do {
                if action == "delete_split" {
                    guard let id = call.output["pendingDelete"]["id"].string else { return }
                    try await service.deleteSplit(id, account: accountId)
                    confirmed[call.id] = .null
                } else if call.dynamic {
                    try await approveHere(call, action: action, text: text, service: service)
                } else {
                    confirmed[call.id] = try await service.confirm(call, action: action, text: changed ? text : nil, message: message.id, chat: chatId, account: accountId)
                }
            } catch { window.app.show(error) }
        }
    }

    func cleanup(_ id: String) async -> CleanupJob? { try? await window.app.service?.cleanup(id, account: accountId) }
}
