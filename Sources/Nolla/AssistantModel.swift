import NollaCore
import SwiftUI

/// The assistant panel of one window. Each mailbox has a chat of its own on the server; together they are one conversation here.
@Observable
final class AssistantModel {
    struct Turn: Identifiable {
        struct Ask: Identifiable {
            let chat: AssistantChat
            /// Which question of that chat this is.
            let number: Int
            var problem: String?
            /// Unlike the account alone, this stays unique among all turns on screen.
            var id: String { "\(chat.accountId) \(number)" }

            var replies: [ChatMessage] { problem == nil ? chat.replies(to: number) : [] }
            var text: String { replies.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n") }
            /// Why there is no whole answer.
            var trouble: String? { problem ?? (SharedChat.isCutShort(text) ? "The assistant could not finish its reply." : nil) }
            /// Whether this mailbox has anything to add to the answer.
            var counts: Bool { trouble == nil && (SharedChat.verdict(text) == .answer || replies.flatMap(\.tools).contains { $0.pendingAction != nil }) }
        }
        let id: String
        var text: String
        var asks: [Ask]
        /// The mailbox whose assistant writes the answer.
        var lead: String
        /// The one answer, when several mailboxes had something to say.
        var merge: Ask?
        /// Cards that repeat what another mailbox prepared.
        var repeats: Set<String> = []
        var isShared: Bool { asks.count > 1 }
        /// The merged answer, once some of it is there.
        var answer: Ask? { merge.flatMap { $0.text.isEmpty || $0.trouble != nil ? nil : $0 } }
    }

    /// An earlier conversation, with its chat in each mailbox.
    struct Earlier: Identifiable {
        var chats: [(account: String, chat: ChatSummary)]
        var id: String { SharedChat.base(of: chats[0].chat.id) }
        var newest: ChatSummary { chats.map(\.chat).max { $0.updatedAt < $1.updatedAt }! }
    }

    var isOpen = false { didSet { if isOpen { focusRequested = true } } }
    var focusRequested = false
    var draft = ""
    /// Narrows All Accounts to one account.
    var chosen: String?
    private(set) var turns: [Turn] = []
    private(set) var chats: [String: AssistantChat] = [:]
    private(set) var history: [Earlier] = []
    private(set) var problem: String?
    /// The turn that is on its way through the mailboxes.
    private(set) var answering: String?

    /// The two hold each other, since an answer can outlast its window.
    @ObservationIgnored private let window: WindowModel
    @ObservationIgnored private var base = UUID().uuidString.lowercased()
    @ObservationIgnored private var stopped = false

    init(window: WindowModel) { self.window = window }

    var busy: Bool { answering != nil || chats.values.contains(where: \.busy) }
    /// The accounts the next question can go to.
    var scope: [String] {
        if let one = window.accountId ?? chosen { return [one] }
        return window.app.accounts.map(\.id)
    }
    func email(of account: String) -> String { window.app.accounts.first { $0.id == account }?.account.email ?? "" }

    /// Every mail the conversation knows, for the links in an answer.
    func mentioned(in chat: AssistantChat) -> [String: MentionedMail] {
        var all = chat.mentioned
        for other in chats.values { all.merge(SharedChat.links(other.mentioned, account: other.accountId)) { old, _ in old } }
        return all
    }

    func startNew() {
        chats.values.forEach { $0.cancel() }
        (turns, chats, problem, chosen, answering, base) = ([], [:], nil, nil, nil, UUID().uuidString.lowercased())
        focusRequested = true
    }

    // MARK: Asking

    func ask(_ text: String, only account: String? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines), accounts = account.map { [$0] } ?? scope
        guard !text.isEmpty, !busy, !accounts.isEmpty else { return }
        guard text.count <= 20_000 else { problem = "That is too long for one question. The limit is 20,000 characters."; return }
        (isOpen, draft, problem, stopped) = (true, "", nil, false)
        // New mail in All Accounts goes out from the first account, so its assistant is the one that writes it.
        let open = accounts.count > 1 ? window.openThread?.id.accountId : nil
        let turn = Turn(id: SharedChat.newTurn(), text: text, asks: [], lead: open ?? accounts[0])
        let shown = turns.last.map(shownAnswer)
        turns.append(turn)
        answering = turn.id
        Task {
            await answer(turn, accounts: accounts, open: open, shown: shown)
            if answering == turn.id { answering = nil }
        }
    }

    private func answer(_ turn: Turn, accounts: [String], open: String?, shown: String?) async {
        if let open {
            guard await gather(turn, from: [open], as: .first, shown: shown) else { return }
            // Nothing in this mailbox is a reason to look in the others, too.
            guard !stopped, let ask = current(turn)?.asks.first, ask.trouble == nil, !ask.text.isEmpty, !ask.counts else { return }
        }
        guard await gather(turn, from: accounts, as: accounts.count > 1 ? .share : .only, shown: shown), let asked = current(turn), asked.isShared else { return }
        await findRepeats(turn.id)
        let having = asked.asks.filter(\.counts)
        guard !stopped, having.count > 1, let writer = having.first(where: { $0.chat.accountId == turn.lead }) ?? having.first else { return }
        let others = having.filter { $0.id != writer.id && SharedChat.verdict($0.text) == .answer }.map { ask in
            (email(of: ask.chat.accountId), SharedChat.portable(ask.text, mentioned: mentioned(in: ask.chat), account: ask.chat.accountId))
        }
        guard !others.isEmpty else { return }
        let merge = Turn.Ask(chat: writer.chat, number: writer.chat.questions.count)
        change(turn.id) { $0.merge = merge }
        writer.chat.ask("", note: SharedChat.mergeNote(turn: turn.id, question: turn.text, others: others), steers: false) { [weak self] reason in
            self?.change(turn.id) { $0.merge?.problem = reason }
        }
        _ = await writer.chat.finish()
    }

    /// Asks these mailboxes at once and waits for all. False when nobody got the question or the conversation was left.
    private func gather(_ turn: Turn, from accounts: [String], as role: SharedChat.Role, shown: String?) async -> Bool {
        let asks = accounts.map { id in
            let chat = chats[id] ?? AssistantChat(window: window, accountId: id, chatId: SharedChat.chatId(base, account: id))
            chats[id] = chat
            return Turn.Ask(chat: chat, number: chat.questions.count)
        }
        change(turn.id) { $0.asks = asks }
        let mark = SharedChat.Mark(turn: turn.id, role: role), all = window.app.accounts.map(\.account.email)
        for ask in asks {
            let id = ask.chat.accountId
            let note = all.count > 1 ? SharedChat.note(mark, mailbox: (id, email(of: id)), all: all, lead: email(of: turn.lead), shown: shown) : nil
            ask.chat.ask(turn.text, note: note, steers: id == turn.lead) { [weak self] reason in
                self?.change(turn.id) { turn in
                    if let place = turn.asks.firstIndex(where: { $0.id == ask.id }) { turn.asks[place].problem = reason }
                }
            }
        }
        for ask in asks {
            guard await ask.chat.finish() else { return false }
            // The question arrived and the answer did not.
            if let reason = ask.chat.problem, ask.replies.isEmpty {
                change(turn.id) { turn in
                    if let place = turn.asks.firstIndex(where: { $0.id == ask.id }), turn.asks[place].problem == nil { turn.asks[place].problem = reason }
                }
            }
        }
        guard let now = current(turn) else { return false }
        // Nobody got it: the text goes back where it can be sent again.
        if now.asks.allSatisfy({ $0.problem != nil }) {
            turns.removeAll { $0.id == turn.id }
            (draft, problem) = (draft.isEmpty ? turn.text : draft, now.asks.first?.problem)
            return false
        }
        return true
    }

    private func current(_ turn: Turn) -> Turn? { turns.first { $0.id == turn.id } }
    private func change(_ id: String, _ edit: (inout Turn) -> Void) {
        if let index = turns.firstIndex(where: { $0.id == id }) { edit(&turns[index]) }
    }

    /// What the user read, with links that work in every mailbox's chat.
    private func shownAnswer(_ turn: Turn) -> String {
        let asks = turn.answer.map { [$0] } ?? turn.asks.filter(\.counts)
        return asks.map { SharedChat.portable($0.text, mentioned: mentioned(in: $0.chat), account: $0.chat.accountId) }.joined(separator: "\n\n")
    }

    /// Settled before any card can be used, since cards wait until the assistant is done.
    private func findRepeats(_ id: String) async {
        guard let turn = turns.first(where: { $0.id == id }), turn.isShared else { return }
        let cards = turn.asks.flatMap { ask in
            ask.replies.flatMap(\.tools).compactMap { call in call.pendingAction.map { (ask.chat, call, $0) } }.filter { ["send_email", "reply_email", "forward_email"].contains($0.2) }
        }
        guard Set(cards.map(\.0.accountId)).count > 1 else { return }
        var prepared: [SharedChat.Prepared] = []
        for (chat, call, action) in cards {
            let source = action == "send_email" ? nil : await chat.source(of: call)
            prepared.append(.init(account: chat.accountId, call: call.id, action: action, source: source?.messageId, addressed: source?.addressed ?? false))
        }
        change(id) { $0.repeats = SharedChat.repeats(prepared, lead: $0.lead) }
    }

    func stop() {
        stopped = true
        chats.values.forEach { $0.stop() }
    }

    // MARK: Earlier chats

    func loadHistory() async {
        guard let service = window.app.service else { return }
        var found: [String: Earlier] = [:]
        for account in window.app.accounts.map(\.id) {
            for chat in (try? await service.chats(account: account)) ?? [] { found[SharedChat.base(of: chat.id), default: Earlier(chats: [])].chats.append((account, chat)) }
        }
        history = found.values.filter { entry in window.accountId.map { one in entry.chats.contains { $0.account == one } } ?? true }
            .sorted { $0.newest.updatedAt > $1.newest.updatedAt }
    }

    func open(_ earlier: Earlier) {
        startNew()
        base = earlier.id
        // A chat made elsewhere has an id without the mailbox in it. It goes on alone.
        if earlier.chats.count == 1 { chosen = earlier.chats[0].account }
        chats = Dictionary(uniqueKeysWithValues: earlier.chats.map { ($0.account, AssistantChat(window: window, accountId: $0.account, chatId: $0.chat.id)) })
        let opened = chats
        for chat in opened.values {
            chat.load { [weak self] in
                guard let self, chats[chat.accountId] === chat else { return }
                turns = Self.turns(in: window.app.accounts.compactMap { self.chats[$0.id] })
            }
        }
        Task {
            for chat in opened.values { guard await chat.finish() else { return } }
            for turn in turns { await findRepeats(turn.id) }
        }
    }

    /// Puts the questions and answers of the chats back together.
    static func turns(in chats: [AssistantChat]) -> [Turn] {
        var result: [Turn] = [], places: [String: Int] = [:]
        for chat in chats {
            for (number, question) in chat.questions.enumerated() {
                let ask = Turn.Ask(chat: chat, number: number), text = question.text
                guard let mark = question.mark else {
                    result.append(Turn(id: "\(chat.accountId) \(number)", text: text.isEmpty ? "Image" : text, asks: [ask], lead: chat.accountId))
                    continue
                }
                if places[mark.turn] == nil {
                    places[mark.turn] = result.count
                    result.append(Turn(id: mark.turn, text: "", asks: [], lead: chat.accountId))
                }
                let place = places[mark.turn]!
                switch mark.role {
                case .merge: (result[place].merge, result[place].lead) = (ask, chat.accountId)
                case .first, .only, .share:
                    // The first mailbox was asked again with the others when the question was a wider one.
                    if mark.role == .share { result[place].asks.removeAll { $0.chat.questions[$0.number].mark?.role == .first } }
                    if mark.role != .first || result[place].asks.isEmpty { result[place].asks.append(ask) }
                    if !text.isEmpty { result[place].text = text }
                }
            }
        }
        // Questions without a mark are older than those with one, and all in one chat.
        let marked = result.filter { places[$0.id] != nil && !$0.asks.isEmpty }.sorted { ($0.id.count, $0.id) < ($1.id.count, $1.id) }
        return result.filter { places[$0.id] == nil } + marked
    }

    func delete(_ earlier: Earlier) {
        guard let service = window.app.service else { return }
        if chats.values.contains(where: { chat in earlier.chats.contains { $0.chat.id == chat.chatId } }) { startNew() }
        Task {
            for (account, chat) in earlier.chats {
                do { try await service.deleteChat(chat.id, account: account) } catch { window.app.show(error) }
            }
            await loadHistory()
        }
    }
}
