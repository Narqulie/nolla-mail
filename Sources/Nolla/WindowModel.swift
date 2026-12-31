import GRDB
import NollaCore
import Observation
import SwiftUI

/// What a mail window shows besides its account.
enum Place: Hashable {
    case mailbox(Mailbox)
    /// By name, so one entry covers the same label in several accounts.
    case label(String)
    /// Messages the server will send later. They are not in the local store.
    case scheduled
    /// The files of all mail. The list of conversations then holds only the one that is open.
    case attachments
    /// Conversations the assistant or a notification pointed at.
    case picked([ThreadID])

    var title: String {
        switch self {
        case .mailbox(let box): box.title
        case .label(let name): name
        case .scheduled: "Send Later"
        case .attachments: "Attachments"
        case .picked(let ids): ids.count == 1 ? "Conversation" : "From the Assistant"
        }
    }
}

extension Mailbox {
    var title: String {
        switch self {
        case .inbox: "Inbox"
        case .starred: "Starred"
        case .snoozed: "Snoozed"
        case .drafts: "Drafts"
        case .sent: "Sent"
        case .archive: "Archive"
        case .all: "All Mail"
        case .spam: "Spam"
        case .trash: "Trash"
        }
    }

    var icon: String {
        switch self {
        case .inbox: "tray"
        case .starred: "star"
        case .snoozed: "clock"
        case .drafts: "doc"
        case .sent: "paperplane"
        case .archive: "archivebox"
        case .all: "envelope"
        case .spam: "xmark.bin"
        case .trash: "trash"
        }
    }
}

enum Panel: String, Identifiable {
    case snooze, labels, move
    var id: String { rawValue }
}

@Observable
final class WindowModel {
    let app: AppModel
    private(set) var accountId: String?
    var place: Place = .mailbox(.inbox) { didSet { if place != oldValue { tab = nil; reset(); findHiddenMail() } } }
    /// Name of the open split inbox tab. Nil is the first one.
    private(set) var tab: String?
    var searchText = "" { didSet { if searchText != oldValue { searchChanged() } } }
    var searchFocused = false
    var panel: Panel? { didSet { if panel == nil, oldValue != nil { focusList() } } }
    /// Drafts waiting for a yes: unlike the trash, discarding cannot be undone.
    var discarding: [Message] = []

    var paletteOpen = false { didSet { if !paletteOpen, oldValue { focusList() } } }
    var searchOptionsOpen = false { didSet { if searchOptionsOpen { paletteOpen = false } } }
    var editingTab: TabDraft?
    /// It holds its window, since an answer can outlast it. So a closed window lets go of its assistant.
    var assistant: AssistantModel {
        if let made { return made }
        let new = AssistantModel(window: self)
        if !stopped { made = new }
        return new
    }
    @ObservationIgnored private var made: AssistantModel?
    /// Observed, so that a window that is shown again takes its new assistant and not the one it was drawn with.
    private var stopped = false
    /// Translated conversations. They show the translation until it is removed.
    private(set) var translations: [ThreadID: Translation] = [:]
    var sender: SenderPrompt?

    private(set) var threads: [ThreadSummary] = [] { didSet { fold() } }
    /// The list as shown, with bundles folded.
    private(set) var rows: [ListRow] = []
    private(set) var openBundles: Set<String> = []
    private(set) var loaded = false
    var searchingServer: Bool { isSearching ? search == .running : hiddenBox.map { hidden[$0] == .running } ?? false }
    /// A server could not be asked, so older mail can be missing from the list.
    var searchFellShort: Bool { isSearching ? search == .short : hiddenBox.map { hidden[$0] == .short } ?? false }
    private enum Lookup { case running, short, full }
    private var search: Lookup?
    private var hidden: [Mailbox: Lookup] = [:]
    private var hiddenBox: Mailbox? { if case .mailbox(let box) = place, [.spam, .trash].contains(box) { box } else { nil } }
    private(set) var unread: [String: Int] = [:]
    let finder = Finder()
    /// The address of the link under the pointer.
    var hoveredLink = ""
    var selection: Set<ThreadID> = [] { didSet { if selection != oldValue { selectionChanged() } } }

    @ObservationIgnored private var limit = 100
    /// The open conversation, once reading it could take it off the list.
    @ObservationIgnored private var keep: ThreadID?
    @ObservationIgnored private var hits: [String: [String]] = [:]
    @ObservationIgnored private var listTask: Task<Void, Never>?
    @ObservationIgnored private var countTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored weak var window: Platform.Window?

    /// On the Mac the selected conversation is open. On the iPhone a tap opens one, and a selection is only a target for actions.
    @ObservationIgnored let opensSelection: Bool
    private(set) var opened: ThreadID?
    /// Several conversations are being picked on the iPhone.
    var selecting = false

    init(app: AppModel, opensSelection: Bool = true) { (self.app, self.opensSelection) = (app, opensSelection) }

    func open(_ id: ThreadID) {
        (opened, keep) = (id, id)
        observe()
        selection = [id]
    }

    /// Opens a conversation beside the list of files, or on top of it.
    func show(threadOf message: Message) {
        let id = ThreadID(accountId: message.accountId, threadId: message.threadId)
        guard opensSelection else { return open(id) }
        keep = id
        observe()
        selection = [id]
    }

    // MARK: Scope

    var accounts: [MailDatabase.AccountState] {
        accountId == nil ? app.accounts : app.accounts.filter { $0.id == accountId }
    }

    var tabs: [String] { place == .mailbox(.inbox) && !isSearching ? inboxTabs : [] }

    var inboxTabs: [String] {
        var names: [String] = []
        for account in accounts { for split in account.splits where !names.contains(split.name) { names.append(split.name) } }
        return names.count > 1 ? names : []
    }

    var openTab: String? { tab ?? tabs.first }
    var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespaces).isEmpty }
    var title: String { isSearching ? "Search" : place.title }

    var labels: [String] {
        Set(accounts.flatMap { $0.labels.filter { $0.isUserLabel && !$0.isHidden }.map(\.name) })
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func show(account: String?) {
        guard account != accountId else { return }
        accountId = account
        if case .label = place { place = .mailbox(.inbox) }
        tab = nil
        reset()
        findHiddenMail()
    }

    func show(tab name: String) {
        guard name != openTab else { return }
        tab = name
        reset()
    }

    func moveTab(by step: Int) {
        guard let openTab, let index = tabs.firstIndex(of: openTab) else { return }
        show(tab: tabs[(index + step + tabs.count) % tabs.count])
    }

    private func query(tab name: String?) -> ListQuery {
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        var parts: [String: Filter] = [:]
        for state in accounts {
            if isSearching {
                let local = SearchQuery(searchText, labels: state.labels).local
                parts[state.id] = hits[state.id].map { .any([local, .ids($0)]) } ?? local
                continue
            }
            switch place {
            case .mailbox(.inbox):
                guard let name else { parts[state.id] = .mailbox(.inbox); continue }
                if let split = state.splits.first(where: { $0.name == name }) {
                    parts[state.id] = .split(split, among: state.splits, nowMs: now)
                }
            case .mailbox(let box): parts[state.id] = .mailbox(box)
            case .label(let name):
                if let label = state.labels.first(where: { $0.name == name }) {
                    parts[state.id] = .all([.label(label.id), .mailbox(.all)])
                }
            case .picked(let ids): parts[state.id] = .threads(ids.filter { $0.accountId == state.id }.map(\.threadId))
            case .scheduled: break
            case .attachments: parts[state.id] = .any([])
            }
        }
        return ListQuery(parts: parts)
    }

    /// Selects conversations, in a list of their own when the current one lacks any of them.
    func reveal(_ ids: [ThreadID]) {
        func pick() { if !opensSelection, ids.count == 1 { open(ids[0]) } else { selection = Set(ids) } }
        if Set(ids).isSubset(of: rows.map(\.id)) { return pick() }
        guard let service = app.service else { return }
        func turn() {
            if accountId != nil, ids.contains(where: { $0.accountId != accountId }) { show(account: ids.count == 1 ? ids[0].accountId : nil) }
            searchText = ""
            place = .picked(ids)
            pick()
        }
        Task {
            var known = true
            for id in ids where (try? await service.database.messages(in: id))?.isEmpty != false { known = false }
            if known { turn() }
            do { for id in ids { try await service.completeThread(id) } } catch { if !known { app.show(error) } }
            if !known { turn() }
        }
    }

    /// Shows the search that was asked for outside the window. At the start it waits for the accounts.
    func takePendingSearch() {
        guard let text = app.pendingSearch, !app.accounts.isEmpty else { return }
        app.pendingSearch = nil
        selection = []
        searchText = text
    }

    /// Opens the conversation of a notification. At the start it waits for the accounts.
    func takePendingThread() {
        guard let thread = app.pendingThread, !app.accounts.isEmpty else { return }
        app.pendingThread = nil
        reveal([thread])
    }

    func showInbox(tab: String) {
        searchText = ""
        place = .mailbox(.inbox)
        show(tab: tab)
    }

    // MARK: Translation

    struct Translation {
        var language: String
        var subject = ""
        /// By message id. Empty while the server works.
        var texts: [String: String] = [:]
    }

    func translate() {
        guard let thread = openThread, let service = app.service else { return }
        if translations.removeValue(forKey: thread.id) != nil { return }
        let language = AppModel.translationLanguage, messages = thread.messages.filter { !$0.draft }
        translations[thread.id] = Translation(language: language)
        Task {
            do {
                var texts = [thread.subject]
                for message in messages {
                    var body = try await service.database.storedBody(message)
                    if body == nil {
                        try await service.loadBody(message)
                        body = try await service.database.storedBody(message)
                    }
                    texts.append(body.map(HTML.newText) ?? "")
                }
                let done = try await service.translate(texts, to: language, account: thread.id.accountId)
                guard translations[thread.id] != nil else { return }
                translations[thread.id] = Translation(language: language, subject: done[0], texts: Dictionary(uniqueKeysWithValues: zip(messages.map(\.id), done.dropFirst())))
            } catch {
                translations[thread.id] = nil
                app.show(error)
            }
        }
    }

    // MARK: Bundles

    private var showsBundles: Bool { place == .mailbox(.inbox) && !isSearching }
    var bundlesTabs: Bool { app.bundling(\.bundleInbox, key: AppModel.bundleKey, accounts: accounts) }
    var groupsSenders: Bool { app.bundling(\.groupBySender, key: AppModel.groupKey, accounts: accounts) }

    private func fold() {
        rows = ListRow.fold(threads, tabs: showsBundles && bundlesTabs, senders: showsBundles && groupsSenders, open: openBundles,
                            own: Set(app.accounts.map { $0.account.email.lowercased() }))
    }

    func toggleBundle(_ id: String) {
        openBundles.formSymmetricDifference([id])
        fold()
        // What closed with the bundle leaves the bundle itself selected.
        let left = selection.intersection(rows.map(\.id))
        if left != selection { selection = left.union([ThreadID(accountId: "", threadId: id)]) }
    }

    /// The bundle that is selected on its own.
    var openBundle: ListRow.Group? {
        guard selection.count == 1, let id = selection.first, id.accountId.isEmpty else { return nil }
        return rows.lazy.compactMap { if case .bundle(let group, _) = $0, group.id == id.threadId { group } else { nil } }.first
    }

    func setBundling(_ on: Bool, key: String) {
        UserDefaults.standard.set(on, forKey: key)
        fold()
    }

    // MARK: Lists

    private func reset() {
        selection = []
        limit = 100
        loaded = false
        observe()
    }

    /// Follows the database for the current list and the unread numbers.
    func observe() {
        guard !stopped else { return }
        guard let database = app.service?.database else { return }
        // The account of the last time can have left the server since.
        if accountId != nil, accounts.isEmpty, !app.accounts.isEmpty { return show(account: nil) }
        var query = query(tab: openTab)
        query.keep = keep
        if showsBundles {
            let now = Int64(Date.now.timeIntervalSince1970 * 1000)
            for state in accounts { query.addBundles(state.splits, account: state.id, viewed: openTab, nowMs: now) }
        }
        let shown = query, limit = limit
        listTask?.cancel()
        listTask = Task {
            do {
                for try await threads in database.threads(shown, limit: limit).values(in: database.pool) {
                    guard !Task.isCancelled else { return }
                    self.threads = threads
                    loaded = true
                    let present = Set(rows.map(\.id)).union(opened == nil ? [] : threads.map(\.id))
                    if !selection.isSubset(of: present) { selection.formIntersection(present) }
                }
            } catch { app.show(error) }
        }
        var counted = ["": ListQuery(parts: Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, .mailbox(.inbox)) }))]
        for name in tabs { counted[name] = self.query(tab: name) }
        countTask?.cancel()
        countTask = Task {
            do {
                for try await counts in database.unreadCounts(counted).values(in: database.pool) { unread = counts }
            } catch {}
        }
    }

    private static let longest = 1100
    /// Why the list ends where it does, when there may be more mail.
    var endNote: String? {
        if threads.count >= limit, limit >= Self.longest { return "These are the \(Self.longest) newest. Search finds older mail." }
        return isSearching && search == .full ? "Of the older mail, only the newest matches are here." : nil
    }

    /// The window is closed. Left alone, its tasks would go on following the database.
    func stop() {
        (stopped, made, search) = (true, nil, nil)
        for task in [listTask, countTask, searchTask, readTask] { task?.cancel() }
    }

    /// The window is on screen, for the first time or again.
    func start() {
        stopped = false
        // Closing ended the search before its answer.
        if isSearching { searchChanged() } else { observe() }
    }

    func loadMore() {
        // Bundles can fold a long list into few rows, which would otherwise load it to its end.
        guard threads.count >= limit, limit < Self.longest else { return }
        limit += 200
        observe()
    }

    @ObservationIgnored private var hiddenMailAsked: [String: Date] = [:]

    /// Gmail leaves spam and the trash out of its listing, so the newest mail there is asked for when one of them opens.
    /// That costs as much as a search, so it is not repeated at once.
    private func findHiddenMail() {
        guard let box = hiddenBox, let service = app.service else { return }
        let due = accounts.map(\.account).filter { $0.provider == "google" && hiddenMailAsked["\(box) \($0.id)", default: .distantPast] < .now - 300 }
        guard !due.isEmpty else { return }
        for account in due { hiddenMailAsked["\(box) \(account.id)"] = .now }
        let queries = Dictionary(uniqueKeysWithValues: due.map { ($0.id, SearchQuery("in:\(box.rawValue)")) })
        hidden[box] = .running
        // What it finds is stored, so it goes on when the user looks at something else.
        Task {
            let complete = await service.search(queries, accounts: due).complete
            hidden[box] = complete ? nil : .short
            // The next visit asks again.
            if !complete { for account in due { hiddenMailAsked["\(box) \(account.id)"] = nil } }
        }
    }

    private func searchChanged() {
        (hits, search) = ([:], nil)
        reset()
        searchTask?.cancel()
        guard isSearching, let service = app.service else { return }
        let queries = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, SearchQuery(searchText, labels: $0.labels)) })
        let accounts = accounts.map(\.account)
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            search = .running
            let found = await service.search(queries, accounts: accounts)
            guard !Task.isCancelled else { return }
            (hits, search) = (found.found, !found.complete ? .short : found.full ? .full : nil)
            observe()
        }
    }

    // MARK: Selection

    var selectedThreads: [ThreadSummary] {
        // An open conversation can be folded into a bundle in the list behind it.
        if let opened { return threads.filter { $0.id == opened } }
        var seen: Set<ThreadID> = []
        return rows.filter { selection.contains($0.id) }.flatMap(\.threads).filter { seen.insert($0.id).inserted }
    }
    var openThread: ThreadSummary? { selection.count == 1 && openBundle == nil ? selectedThreads.first : nil }

    func move(by step: Int, extend: Bool = false) {
        let threads = rows
        guard !threads.isEmpty else { return }
        let picked = threads.indices.filter { selection.contains(threads[$0].id) }
        guard let edge = step > 0 ? picked.last : picked.first else { selection = [threads[0].id]; return }
        let next = threads[min(max(edge + step, 0), threads.count - 1)].id
        if extend { selection.insert(next) } else { selection = [next] }
    }

    private func selectionChanged() {
        readTask?.cancel()
        if let opened, !selection.contains(opened) { self.opened = nil }
        if let keep, !selection.contains(keep) {
            self.keep = nil
            observe()
        }
    }

    /// Marks the open conversation as read, unless it is left at once.
    func readSoon() {
        guard let thread = openThread, thread.messages.contains(where: { !$0.read }) else { return }
        // Passing over a conversation with the arrow keys does not mark it read.
        readTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, openThread?.id == thread.id else { return }
            keep = thread.id
            observe()
            app.perform(.read(true), on: thread.messages.filter { !$0.read })
        }
    }

    /// Selects the neighbour before the current conversations leave the list.
    private func advance() {
        guard opensSelection else { return selection = [] }
        let threads = rows
        guard let last = threads.lastIndex(where: { selection.contains($0.id) }) else { return }
        let next = threads[(last + 1)...].first ?? threads[..<last].last { !selection.contains($0.id) }
        selection = next.map { [$0.id] } ?? []
    }

    // MARK: Actions

    /// The first button: out of the inbox, or back into it from a place where mail has left it.
    var leaveOrReturn: MailAction { [.mailbox(.trash), .mailbox(.spam), .mailbox(.archive), .mailbox(.snoozed)].contains(place) ? .moveToInbox : .archive }

    /// `shown` is the name the action had where the user chose it.
    func run(_ action: MailAction, shown: String? = nil) {
        let threads = selectedThreads
        let messages = threads.flatMap(\.messages)
        let count = threads.count == 1 ? "" : " \(threads.count) conversations"
        func leave(_ change: Change, _ targets: [Message], _ title: String, then next: [Step] = []) {
            guard !targets.isEmpty else { return }
            advance()
            app.perform([Step(change, targets)] + next, toast: title + count, name: change.name)
        }
        switch action {
        case .archive where threads.isEmpty, .moveToInbox where threads.isEmpty: break
        case .archive:
            let inbox = messages.filter(\.inbox)
            if inbox.isEmpty { app.show(Toast(text: "Already archived.")) } else { leave(.archive, inbox, "Archived") }
        case .moveToInbox:
            let trash = messages.filter(\.trash), spam = messages.filter(\.spam)
            if !trash.isEmpty { leave(.restore, trash, "Restored", then: [Step(.unarchive, trash.filter { !$0.sent })] + unmuting(threads)) } else if !spam.isEmpty {
                // The server takes the whole conversation out of spam and into the inbox, the user's own replies too.
                leave(.spam(false), spam, "Not spam", then: [Step(.archive, spam.filter(\.sent))] + unmuting(threads))
            } else {
                let mail = messages.filter { !$0.inbox && !$0.sent && !$0.draft }
                if mail.isEmpty { app.show(Toast(text: messages.contains(where: \.inbox) ? "Already in the inbox." : "Mail you wrote does not go to the inbox.")) } else { leave(.unarchive, mail, "Moved to inbox", then: unmuting(threads)) }
            }
        case .trash:
            let mail = messages.filter { !$0.trash && !$0.draft }
            if mail.isEmpty { discarding = messages.filter(\.draft) } else { leave(.trash, mail, "Moved to trash") }
        case .spam: leave(.spam(true), messages.filter { !$0.spam && !$0.draft }, "Marked as spam")
        case .toggleRead:
            readTask?.cancel()
            if threads.contains(where: \.unread) {
                app.perform(.read(true), on: messages.filter { !$0.read }, title: "Marked as read")
            } else {
                app.perform(.read(false), on: threads.map(\.newest), title: "Marked as unread")
            }
        case .toggleStar:
            if threads.contains(where: { !$0.starred }) {
                app.perform(.starred(true), on: threads.filter { !$0.starred }.map(\.newest))
            } else { app.perform(.starred(false), on: messages.filter(\.starred)) }
        case .snooze: if !threads.isEmpty { panel = .snooze }
        case .mute: toggleMute()
        case .label: if !threads.isEmpty { panel = .labels }
        case .move: if !threads.isEmpty { panel = .move }
        case .unsubscribe: askUnsubscribe()
        case .autoArchive: toggleAutoArchive(shown: shown)
        case .print:
            guard let thread = openThread else { return }
            Task { await Printer.print(thread, from: window) }
        case .reply, .replyAll, .forward:
            guard let thread = openThread, let message = thread.messages.last(where: { !$0.draft }) else { return }
            answer(message, action)
        case .translate: translate()
        case .find: if openThread != nil { finder.open() }
        case .assistant: assistant.isOpen.toggle()
        case .compose: app.openComposer(ComposeRequest(accountId: accountId))
        case .search: searchFocused = true
        case .undo: app.undo()
        }
    }

    func run(_ action: MailAction, on ids: Set<ThreadID>, shown: String? = nil) {
        selection = ids
        run(action, shown: shown)
        // A selection stays only where it is the open conversation, or while a panel asks what to do with it.
        if !opensSelection, opened == nil, panel == nil { selection = [] }
    }

    /// Reply, Reply All or Forward for one message, wherever it stands in its conversation.
    func answer(_ message: Message, _ action: MailAction) {
        app.openComposer(ComposeRequest(kind: action == .reply ? .reply : action == .replyAll ? .replyAll : .forward, message: message))
    }

    /// What an action would do to the selection.
    func title(of action: MailAction) -> String { title(of: action, for: selection) }

    func title(of action: MailAction, for ids: Set<ThreadID>) -> String {
        if action == .autoArchive, let message = incoming(in: rows.filter { ids.contains($0.id) }.flatMap(\.threads) + (ids == selection ? selectedThreads : [])) {
            return switch app.autoArchive(of: message) {
            case .on: "Stop Auto-Archiving Sender"
            case .filter: Self.byFilter
            case .off, nil: action.title
            }
        }
        if action == .translate, let thread = openThread, translations[thread.id] != nil { return "Show Original" }
        guard !ids.isEmpty, [.toggleRead, .toggleStar, .mute].contains(action) else { return action.title }
        let picked = rows.filter { ids.contains($0.id) }.flatMap(\.threads)
        if action == .mute { return !picked.isEmpty && picked.allSatisfy(isMuted) ? "Unmute" : "Mute" }
        if action == .toggleRead { return picked.contains(where: \.unread) ? "Mark as Read" : "Mark as Unread" }
        return picked.contains { !$0.starred } ? "Add Star" : "Remove Star"
    }

    func snooze(until date: Date) {
        // Of a conversation that is in the inbox, only what is there. The rest stays where it is.
        let messages = selectedThreads.flatMap { thread in
            let mail = thread.messages.filter { !$0.draft && !$0.trash && !$0.spam && (!$0.sent || $0.inbox) }
            return mail.contains(where: \.inbox) ? mail.filter(\.inbox) : mail
        }
        guard !messages.isEmpty else { return app.show(Toast(text: "This mail cannot be snoozed.", isError: true)) }
        advance()
        app.perform(.snooze(untilMs: Int64(date.timeIntervalSince1970 * 1000)), on: messages,
                    title: "Snoozed until \(date.formatted(.dateTime.weekday().hour().minute()))")
    }

    // MARK: Muting

    /// New mail of a muted conversation goes past the inbox, on every device: the label says which conversations are.
    func isMuted(_ thread: ThreadSummary) -> Bool {
        id(of: MailDatabase.mutedLabel, account: thread.id.accountId).map(thread.labelIds.contains) ?? false
    }

    private func unmuting(_ threads: [ThreadSummary]) -> [Step] {
        Dictionary(grouping: threads.filter(isMuted), by: \.id.accountId).compactMap { account, threads in
            id(of: MailDatabase.mutedLabel, account: account).map { Step(.label(id: $0, present: false), threads.flatMap(\.messages).filter { !$0.draft }) }
        }
    }

    private func toggleMute() {
        let threads = selectedThreads, count = threads.count == 1 ? "" : " \(threads.count) conversations"
        guard !threads.isEmpty, let service = app.service else { return }
        if threads.allSatisfy(isMuted) { return app.perform(unmuting(threads), toast: "Unmuted\(count)", name: "Unmute") }
        let messages = Dictionary(grouping: threads.flatMap(\.messages).filter { !$0.draft }, by: \.accountId)
        if threads.contains(where: { $0.messages.contains(where: \.inbox) }) { advance() }
        Task {
            do {
                var steps: [Step] = []
                for (account, messages) in messages {
                    var label = id(of: MailDatabase.mutedLabel, account: account)
                    if label == nil {
                        try await service.createLabel(MailDatabase.mutedLabel, account: account)
                        label = try await service.labelId(MailDatabase.mutedLabel, account: account)
                    }
                    guard let label else { throw MailError.server("The server did not make the label \(MailDatabase.mutedLabel).") }
                    steps += [Step(.label(id: label, present: true), messages), Step(.archive, messages.filter(\.inbox))]
                }
                app.perform(steps, toast: "Muted\(count). New replies skip the inbox.", name: "Mute")
            } catch { app.show(error) }
        }
    }

    /// The labels that all mailboxes of the selection have, so that what is done with one reaches all of it.
    func sharedLabels(hidden: Bool) -> [String] {
        let ids = Set(selectedThreads.map(\.id.accountId))
        let each = app.accounts.filter { ids.contains($0.id) }.map { Set($0.labels.filter { $0.isUserLabel && (hidden || !$0.isHidden) }.map(\.name)) }
        return each.dropFirst().reduce(each.first ?? []) { $0.intersection($1) }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    var labelsToMoveTo: [String] { sharedLabels(hidden: false) }

    /// Whether the selected conversations carry a label: all, none, or nil for some.
    func hasLabel(_ name: String) -> Bool? {
        let states = selectedThreads.map { thread in
            id(of: name, account: thread.id.accountId).map(thread.labelIds.contains) ?? false
        }
        return states.allSatisfy { $0 } ? true : states.contains(true) ? nil : false
    }

    func toggleLabel(_ name: String) {
        let present = hasLabel(name) != true
        for (account, threads) in Dictionary(grouping: selectedThreads, by: \.id.accountId) {
            guard let label = id(of: name, account: account) else { continue }
            app.perform(.label(id: label, present: present), on: threads.flatMap(\.messages).filter { !$0.draft },
                        title: present ? "Labelled \(name)" : "Removed \(name)")
        }
    }

    /// Files the conversations under a label and takes them out of the inbox, and out of the label being viewed.
    func move(toLabel name: String) {
        var steps: [Step] = []
        for (account, threads) in Dictionary(grouping: selectedThreads, by: \.id.accountId) {
            guard let label = id(of: name, account: account) else { continue }
            let messages = threads.flatMap(\.messages).filter { !$0.draft }
            steps.append(Step(.label(id: label, present: true), messages))
            if case .label(let open) = place, open != name, let old = id(of: open, account: account) {
                steps.append(Step(.label(id: old, present: false), messages))
            }
            steps.append(Step(.archive, messages.filter(\.inbox)))
        }
        guard steps.contains(where: { !$0.messages.isEmpty }) else { return app.show(Toast(text: "This mail cannot be moved to \(name).", isError: true)) }
        advance()
        app.perform(steps, toast: "Moved to \(name)", name: "Move")
    }

    func move(to folder: Folder, account: String) {
        let messages = selectedThreads.filter { $0.id.accountId == account }.flatMap(\.messages).filter { !$0.draft }
        advance()
        app.perform([Step(.move(folderId: folder.id), messages)], toast: "Moved to \(folder.displayName)", name: "Move")
    }

    // MARK: Labels and tabs

    /// The name to offer for a new label, when nothing has it yet.
    func newLabel(_ text: String, apply: Bool) -> String? {
        let name = text.trimmingCharacters(in: .whitespaces)
        return name.isEmpty || accountsLacking(name, apply: apply).isEmpty ? nil : name
    }

    /// The accounts of the selection, or the first of the window, without a label of this name.
    private func accountsLacking(_ name: String, apply: Bool) -> Set<String> {
        let ids = apply ? Set(selectedThreads.map(\.id.accountId)) : Set(accounts.prefix(1).map(\.id))
        return ids.filter { id in !(app.accounts.first { $0.id == id }?.labels ?? []).contains { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame } }
    }

    /// Makes a label where it is missing, and puts it on the selection.
    func createLabel(_ name: String, apply: Bool) {
        guard let service = app.service else { return }
        let missing = accountsLacking(name, apply: apply)
        let messages = Dictionary(grouping: selectedThreads.flatMap(\.messages).filter { !$0.draft }, by: \.accountId)
        Task {
            do {
                for account in missing { try await service.createLabel(name, account: account) }
                for (account, messages) in messages where apply {
                    guard let label = try await service.labelId(name, account: account) else { continue }
                    app.perform(.label(id: label, present: true), on: messages, title: "Labelled \(name)")
                }
                if !apply { app.show(Toast(text: "Created the label \(name)")) }
            } catch { app.show(error) }
        }
    }

    /// The accounts in view that have a tab of this name.
    func splits(named name: String) -> [(account: MailDatabase.AccountState, split: Split)] {
        accounts.compactMap { state in state.splits.first { $0.name == name }.map { (state, $0) } }
    }

    func deleteTab(_ name: String) {
        guard let service = app.service else { return }
        let targets = splits(named: name)
        Task {
            do { for (state, split) in targets { try await service.deleteSplit(split.id, account: state.id) } } catch { app.show(error) }
        }
    }

    func shiftTab(_ name: String, by step: Int) {
        guard let service = app.service else { return }
        let targets = splits(named: name)
        Task {
            do {
                for (state, split) in targets {
                    var ids = state.splits.map(\.id)
                    guard let index = ids.firstIndex(of: split.id), ids.indices.contains(index + step) else { continue }
                    ids.swapAt(index, index + step)
                    try await service.reorderSplits(ids, account: state.id)
                }
            } catch { app.show(error) }
        }
    }

    // MARK: Senders

    /// The newest mail of the sender the selection is about, or nil when it is about several.
    private var incoming: Message? { incoming(in: selectedThreads) }
    private func incoming(in threads: [ThreadSummary]) -> Message? {
        let all = threads.compactMap { $0.messages.last { !$0.sent && !$0.draft } }
        return Set(all.map { Address($0.sender).email.lowercased() }).count == 1 ? all.first : nil
    }

    private func askUnsubscribe() {
        guard let service = app.service, let message = incoming else { return Platform.refuse() }
        Task {
            do { sender = SenderPrompt(message: message, options: try await service.unsubscribeOptions(for: message)) } catch { app.show(error) }
        }
    }

    func unsubscribe(_ prompt: SenderPrompt, archive: Bool) {
        guard let service = app.service else { return }
        let email = prompt.address.email, account = prompt.message.accountId
        app.show(Toast(text: "Unsubscribing from \(prompt.address.display)"), seconds: 60)
        Task {
            do {
                if try await service.unsubscribe(from: email, prompt.options, account: account) {
                    app.show(Toast(text: "Unsubscribed from \(prompt.address.display)"))
                    if archive { await archiveAll(from: prompt) }
                } else {
                    let page = prompt.page
                    app.show(Toast(text: "\(prompt.address.display) wants you to finish on their page.", isError: true,
                                   action: page.map { page in ("Open Page", { Platform.open(page) }) }), seconds: 20)
                }
            } catch { app.show(error) }
        }
    }

    func block(_ prompt: SenderPrompt, archive: Bool) {
        Task {
            // Where a filter does it already, a second one could not be taken away again without the first.
            do {
                if try await app.learnAutoArchive(prompt.message) == .filter { sayFilter(prompt.address) } else { setAutoArchive(true, prompt.address, account: prompt.message.accountId) }
            } catch { app.show(error) }
            if archive { await archiveAll(from: prompt) }
        }
    }

    private func archiveAll(from prompt: SenderPrompt) async {
        guard let messages = try? await app.service?.database.inboxMessages(from: prompt.address.email, account: prompt.message.accountId) else { return }
        // The user can have opened other mail meanwhile, and that stays open.
        let leaving = Set(messages.map { ThreadID(accountId: $0.accountId, threadId: $0.threadId) })
        if selectedThreads.allSatisfy({ leaving.contains($0.id) }) { advance() }
        app.perform(.archive, on: messages, title: "Archived mail from \(prompt.address.display)")
    }

    private static let byFilter = "Auto-Archived by a Filter"
    private func sayFilter(_ address: Address) {
        app.show(Toast(text: "A filter in your mailbox archives mail from \(address.display). You can change it there."), seconds: 12)
    }

    /// Does what the menu says, also when the server has said something else since the menu was drawn.
    private func toggleAutoArchive(shown: String?) {
        guard let message = incoming else { return Platform.refuse() }
        let address = Address(message.sender), says = shown ?? title(of: .autoArchive), wantsIt = says == MailAction.autoArchive.title
        if says == Self.byFilter { return sayFilter(address) }
        Task {
            do {
                switch (try await app.learnAutoArchive(message), wantsIt) {
                case (.filter, _): sayFilter(address)
                case (.on, true): app.show(Toast(text: "New mail from \(address.display) skips the inbox already."))
                case (.off, false): app.show(Toast(text: "New mail from \(address.display) stays in the inbox already."))
                default: setAutoArchive(wantsIt, address, account: message.accountId)
                }
            } catch { app.show(error) }
        }
    }

    /// Asks about the sender of conversations that a menu is opened on.
    func learnSender(of ids: Set<ThreadID>) {
        guard let message = incoming(in: rows.filter { ids.contains($0.id) }.flatMap(\.threads)), app.autoArchive(of: message) == nil else { return }
        Task { _ = try? await app.learnAutoArchive(message) }
    }

    /// Finds out whether the sender of the open conversation is auto-archived, for the name of the command.
    func learnSender() async {
        // Passing over a conversation with the arrow keys asks nothing.
        if opensSelection { try? await Task.sleep(for: .milliseconds(600)) }
        guard !Task.isCancelled, openThread != nil, let message = incoming else { return }
        // Without an answer the command keeps its usual name, and asks again when it is used.
        _ = try? await app.learnAutoArchive(message)
    }

    private func setAutoArchive(_ on: Bool, _ address: Address, account: String) {
        guard let service = app.service else { return }
        Task {
            do {
                try await service.setAutoArchive(on, for: address.email, account: account)
                app.noteAutoArchive(on, address.email, account: account)
                app.pushUndo(toast: on ? "New mail from \(address.display) skips the inbox" : "New mail from \(address.display) stays in the inbox",
                             name: on ? "Auto-Archive" : "Stop Auto-Archive") { [app] in
                    do {
                        try await service.setAutoArchive(!on, for: address.email, account: account)
                        app.noteAutoArchive(!on, address.email, account: account)
                    } catch { app.show(error) }
                }
            } catch { app.show(error) }
        }
    }

    private func id(of label: String, account: String) -> String? {
        app.accounts.first { $0.id == account }?.labels.first { $0.name.localizedCaseInsensitiveCompare(label) == .orderedSame }?.id
    }
}

/// Asks before a sender is unsubscribed from or blocked.
struct SenderPrompt: Identifiable {
    var message: Message
    var options: Unsubscribe
    var id: String { message.id }
    var address: Address { Address(message.sender) }
    var page: URL? { options.links.first { $0.scheme?.lowercased() != "mailto" } }
    var mailto: URL? { page == nil ? options.links.first : nil }
}

/// Everything the keyboard, the menu and the toolbar can do to mail. One list, so they never disagree.
enum MailAction: CaseIterable {
    case reply, replyAll, forward, archive, moveToInbox, trash, spam, toggleRead, toggleStar, snooze, mute, label, move
    case unsubscribe, autoArchive, translate, find, print, assistant, compose, search, undo

    var title: String {
        switch self {
        case .reply: "Reply"
        case .replyAll: "Reply All"
        case .forward: "Forward"
        case .archive: "Archive"
        case .moveToInbox: "Move to Inbox"
        case .trash: "Move to Trash"
        case .spam: "Mark as Spam"
        case .toggleRead: "Mark as Read"
        case .toggleStar: "Add Star"
        case .snooze: "Snooze…"
        case .mute: "Mute"
        case .label: "Labels…"
        case .move: "Move…"
        case .unsubscribe: "Unsubscribe or Block…"
        case .autoArchive: "Auto-Archive Sender"
        case .translate: "Translate"
        case .find: "Find in Conversation"
        case .print: "Print…"
        case .assistant: "Assistant"
        case .compose: "New Message"
        case .search: "Search Mail"
        case .undo: "Undo"
        }
    }

    /// The same single keys as Inbox Zero on the web.
    var keys: [String] {
        switch self {
        case .reply: ["r"]
        case .replyAll: ["a"]
        case .forward: ["f"]
        case .archive: ["e"]
        case .moveToInbox: ["i"]
        case .trash: ["#", "\u{7F}"]
        case .spam: ["!"]
        case .toggleRead: ["u"]
        case .toggleStar: ["s"]
        case .snooze: ["h"]
        case .mute: ["m"]
        case .label: ["l"]
        case .move: ["v"]
        case .unsubscribe: ["U"]
        case .autoArchive: ["E"]
        case .translate: ["T"]
        case .find, .print, .assistant: []
        case .compose: ["c"]
        case .search: ["/"]
        case .undo: ["z"]
        }
    }

    var hint: String {
        guard let key = keys.first else { return self == .assistant ? "⌘J" : self == .find ? "⌘G" : "⌘P" }
        return key.first?.isUppercase == true ? "⇧\(key)" : key.uppercased()
    }

    var icon: String {
        switch self {
        case .reply: "arrowshape.turn.up.left"
        case .replyAll: "arrowshape.turn.up.left.2"
        case .forward: "arrowshape.turn.up.right"
        case .archive: "archivebox"
        case .moveToInbox: "tray.and.arrow.down"
        case .trash: "trash"
        case .spam: "xmark.bin"
        case .toggleRead: "envelope.badge"
        case .toggleStar: "star"
        case .snooze: "clock"
        case .mute: "speaker.slash"
        case .label: "tag"
        case .move: "folder"
        case .unsubscribe: "bell.slash"
        case .autoArchive: "archivebox.circle"
        case .translate: "translate"
        case .find: "text.magnifyingglass"
        case .print: "printer"
        case .assistant: "sparkles"
        case .compose: "square.and.pencil"
        case .search: "magnifyingglass"
        case .undo: "arrow.uturn.backward"
        }
    }

    /// The menu bar equivalents, the same as in Apple Mail. The rest have only their single key: Command-Delete, for
    /// one, belongs to the text in the search field.
    var shortcut: KeyboardShortcut? {
        switch self {
        case .reply: .init("r")
        case .replyAll: .init("r", modifiers: [.command, .shift])
        case .forward: .init("f", modifiers: [.command, .shift])
        case .archive: .init("a", modifiers: [.command, .control])
        case .spam: .init("j", modifiers: [.command, .shift])
        case .toggleRead: .init("u", modifiers: [.command, .shift])
        case .toggleStar: .init("l", modifiers: [.command, .shift])
        case .print: .init("p")
        default: nil
        }
    }

    static let menuGroups: [[MailAction]] = [[.reply, .replyAll, .forward], [.archive, .moveToInbox, .trash, .spam],
                                             [.toggleRead, .toggleStar, .snooze, .mute, .label, .move], [.unsubscribe, .autoArchive, .translate]]
    /// Starts with the swipe actions, so the two offer the same things first.
    static let contextGroups: [[MailAction]] = [[.archive, .trash, .toggleRead], [.reply, .replyAll, .forward],
                                                [.toggleStar, .moveToInbox, .mute, .spam], [.unsubscribe, .autoArchive]]
    var needsSelection: Bool { ![.compose, .search, .undo, .assistant].contains(self) }
}
