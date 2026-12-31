import NollaCore
import SwiftUI

/// Mailboxes, then a list, then a conversation. The app starts at the list.
struct PhoneRoot: View {
    private enum Screen: Hashable { case list, thread }

    @Environment(AppModel.self) private var app
    @State private var model = WindowModel(app: .shared, opensSelection: false)
    @SceneStorage("account") private var savedAccount = ""
    @State private var showsList = true
    @State private var composing: ComposeRequest?
    /// Messages to open once the sheet in front of them is gone.
    @State private var next: [ComposeRequest] = []
    /// What another app shared, while the user says which mailbox it goes from.
    @State private var shared: SharedMail?
    /// The one a message was opened for. It is there until the message has read it.
    @State private var taken: UUID?
    @State private var waiting: Task<Void, Never>?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack(path: path) {
            Mailboxes(model: model) { showsList = true }
                .navigationDestination(for: Screen.self) { screen in
                    switch screen {
                    case .list: PhoneList(model: model)
                    case .thread: PhoneThread(model: model)
                    }
                }
        }
        .modifier(MailDialogs(model: model))
        .sheet(item: $model.panel, onDismiss: composeNext) { panel in
            switch panel {
            case .snooze: SnoozePanel(model: model)
            case .labels: LabelPanel(model: model)
            case .move: MovePanel(model: model)
            }
        }
        .sheet(isPresented: Bindable(model.assistant).isOpen, onDismiss: composeNext) {
            AssistantView(window: model, model: model.assistant).padding(.top, 8).presentationDragIndicator(.visible).environment(app)
        }
        .sheet(item: $composing, onDismiss: composeNext) { PhoneComposer(request: $0).environment(app) }
        // Files are in a draft of one mailbox, so it is chosen before they go there.
        .confirmationDialog("Send From", isPresented: Binding { shared != nil } set: { if !$0 { leaveShared() } }, titleVisibility: .visible, presenting: shared) { mail in
            ForEach(app.accounts) { account in Button(account.account.email) { compose(mail, from: account.id) } }
        }
        .onChange(of: phase) { if phase == .active { takeShared() } }
        .onChange(of: composing?.id) { if composing == nil {
            takeShared()
            Task {
                // A conversation that opens while the message still slides away gets its buttons twice.
                while Platform.showsSheet { try? await Task.sleep(for: .milliseconds(100)) }
                takePendingThread()
                takePendingSearch()
            }
        } }
        .onAppear {
            app.showComposer = { request in
                guard composing != nil || model.panel != nil || model.assistant.isOpen else { return composing = request }
                next.append(request)
                if composing != nil { app.show(Toast(text: "Send or close this message first. The new one opens then.", isError: true)) }
                model.panel = nil
                model.assistant.isOpen = false
            }
            if !savedAccount.isEmpty { model.show(account: savedAccount) }
            model.start()
            takePendingThread()
            takePendingSearch()
            takeShared()
        }
        .onChange(of: app.accounts) {
            model.observe()
            takeShared()
            takePendingThread()
            takePendingSearch()
        }
        .onChange(of: model.accountId) { savedAccount = model.accountId ?? "" }
        .onChange(of: app.pendingThread) { takePendingThread() }
        .onChange(of: app.pendingSearch) { takePendingSearch() }
        .modifier(SpotlightAnswers())
        // From the widget.
        .onOpenURL { url in
            guard url.scheme == "nolla", let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.host == "thread" else { return }
            let values = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { $1 }
            if let account = values["account"], let id = values["id"], app.accounts.isEmpty || app.accounts.contains(where: { $0.id == account }) { app.open(ThreadID(accountId: account, threadId: id)) }
        }
        .onChange(of: model.opened) {
            guard model.opened != nil else { return }
            showsList = true
            // The assistant opened a conversation: it is behind the sheet.
            model.assistant.isOpen = false
        }
        .onChange(of: model.place) { showsList = true }
    }

    private var path: Binding<[Screen]> {
        Binding {
            (showsList ? [.list] : []) + (showsList && model.opened != nil ? [.thread] : [])
        } set: { path in
            if !path.contains(.thread), model.opened != nil { model.selection = [] }
            showsList = path.contains(.list)
        }
    }

    private func composeNext() {
        if composing == nil, !next.isEmpty { composing = next.removeFirst() }
    }

    private func takeShared() {
        waiting?.cancel()
        waiting = Task {
            guard let mail = SharedMail.folder.flatMap(SharedMail.next), mail.id != taken else { return }
            if composing == nil { (model.panel, model.assistant.isOpen) = (nil, false) } else {
                app.show(Toast(text: "Send or close this message first. What you shared then opens in a new one.", isError: true))
            }
            // Nothing can show over another sheet, and a message that is being written stays.
            repeat { try? await Task.sleep(for: .milliseconds(300)) } while !Task.isCancelled && Platform.showsSheet
            if !Task.isCancelled { openShared() }
        }
    }

    private func openShared() {
        guard shared == nil, let first = app.accounts.first?.id, let mail = SharedMail.folder.flatMap(SharedMail.next), mail.id != taken else { return }
        if let account = model.accountId ?? (app.accounts.count == 1 || mail.files.isEmpty ? first : nil) { compose(mail, from: account) } else { shared = mail }
    }

    /// The question is gone. Without an answer the user wants no message. The answer can come just after this.
    private func leaveShared() {
        let mail = shared
        shared = nil
        Task { if let mail, mail.id != taken { SharedMail.folder.map(mail.remove) } }
    }

    private func compose(_ mail: SharedMail, from account: String) {
        guard let folder = SharedMail.folder else { return }
        taken = mail.id
        app.openComposer(ComposeRequest(accountId: account, shared: mail, in: folder))
    }

    private func takePendingSearch() {
        guard app.pendingSearch != nil else { return }
        guard composing == nil else { return app.show(Toast(text: "Send or close this message first. The search opens then.", isError: true)) }
        (model.panel, model.assistant.isOpen, model.searchOptionsOpen, model.editingTab, showsList) = (nil, false, false, nil, true)
        model.takePendingSearch()
    }

    private func takePendingThread() {
        guard app.pendingThread != nil else { return }
        guard composing == nil else { return app.show(Toast(text: "Send or close this message first. The conversation opens then.", isError: true)) }
        model.takePendingThread()
    }
}

/// Where mail is: the mailboxes and labels of one account or all.
private struct Mailboxes: View {
    let model: WindowModel
    let open: () -> Void
    @Environment(AppModel.self) private var app
    @State private var showsSettings = false

    var body: some View {
        List {
            if app.accounts.count > 1 {
                Section {
                    Picker("Account", selection: Binding { model.accountId } set: { model.show(account: $0) }) {
                        Text("All Accounts").tag(String?.none)
                        ForEach(app.accounts) { Text($0.account.email).tag(String?.some($0.id)) }
                    }
                }
            }
            Section {
                ForEach(Mailbox.allCases, id: \.self) { box in
                    row(box.title, box.icon, .mailbox(box), count: box == .inbox ? model.unread[""] ?? 0 : 0)
                    if box == .sent { row("Send Later", Symbol.sendLater, .scheduled) }
                    if box == .all { row("Attachments", "paperclip", .attachments) }
                }
            }
            if !model.labels.isEmpty {
                Section("Labels") { ForEach(model.labels, id: \.self) { row($0, "tag", .label($0)) } }
            }
        }
        .washed()
        .navigationTitle("Mailboxes")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Settings", systemImage: "gearshape") { showsSettings = true } } }
        // A search or a conversation from outside is behind it.
        .onChange(of: model.searchText) { showsSettings = false }
        .onChange(of: model.opened) { showsSettings = false }
        .sheet(isPresented: $showsSettings) {
            SettingsView().navigationTitle("Settings")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showsSettings = false } } }
                .dialog().environment(app)
        }
    }

    private func row(_ title: String, _ icon: String, _ place: Place, count: Int = 0) -> some View {
        Button {
            model.searchText = ""
            model.place = place
            open()
        } label: {
            HStack {
                Label { Text(title) } icon: { Symbol(name: icon).foregroundStyle(.tint) }
                Spacer()
                if count > 0 { Text("\(count)").foregroundStyle(.secondary).monospacedDigit() }
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }.contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

private struct PhoneList: View {
    @Bindable var model: WindowModel
    @Environment(AppModel.self) private var app

    private static let batch: [MailAction] = [.archive, .trash, .toggleRead, .snooze]

    var body: some View {
        Group {
            if model.isSearching { ThreadList(model: model) } else if model.place == .scheduled { ScheduledList(model: model).topBar { EmptyView() } } else if model.place == .attachments {
                FileList(model: model)
            } else { ThreadList(model: model) }
        }
        .washed()
        .environment(\.editMode, .constant(model.selecting ? .active : .inactive))
        .refreshable { await app.service?.catchUp(within: 15) }
        .navigationTitle(model.title)
        .navigationSubtitle(status)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $model.searchText, prompt: "Search mail")
        .modifier(SearchSuggestions(model: model))
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .overlay(alignment: .bottom) { ToastView() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Assistant", systemImage: MailAction.assistant.icon) { model.assistant.isOpen = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if model.selecting { Button("Done", systemImage: "checkmark") { stopEditing() } } else {
                    Menu("More", systemImage: "ellipsis") {
                        UndoButton()
                        Button("Select", systemImage: "checkmark.circle") { withAnimation { model.selecting = true } }
                        Button("Search Options…", systemImage: "slider.horizontal.3") { model.searchOptionsOpen = true }
                        Toggle("Bundle Low-Priority Mail", isOn: Binding { model.bundlesTabs } set: { model.setBundling($0, key: AppModel.bundleKey) })
                        Toggle("Group by Sender", isOn: Binding { model.groupsSenders } set: { model.setBundling($0, key: AppModel.groupKey) })
                    }
                }
            }
            if model.selecting {
                ToolbarItemGroup(placement: .bottomBar) {
                    ForEach(Self.batch, id: \.self) { action in
                        Button(model.title(of: action), systemImage: action.icon) { act(action) }
                        Spacer()
                    }
                    Menu("More", systemImage: "ellipsis") {
                        ForEach([MailAction.label, .move, .toggleStar, .moveToInbox, .mute, .spam], id: \.self) { action in
                            Button(model.title(of: action), systemImage: action.icon) { act(action) }
                        }
                    }
                }
            } else {
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button(MailAction.compose.title, systemImage: MailAction.compose.icon) { model.run(.compose) }
                }
            }
        }
        .onChange(of: model.selection) { if model.selecting, model.selection.isEmpty, model.panel == nil, acted { stopEditing() } }
    }

    /// Set once an action has been run on the selection, which ends selecting when the mail leaves the list.
    @State private var acted = false

    private func act(_ action: MailAction) {
        guard !model.selection.isEmpty else { return }
        acted = true
        model.run(action, on: model.selection)
    }

    private func stopEditing() {
        acted = false
        withAnimation { model.selecting = false }
        model.selection = []
    }

    private var status: String {
        let shown = model.accounts.compactMap { app.status[$0.id] }
        if shown.contains(.offline) { return "Offline. Changes are sent later." }
        if shown.contains(.syncing) { return "Getting mail" }
        return model.accountId.flatMap { id in app.accounts.first { $0.id == id }?.account.email }
            ?? (app.accounts.count > 1 ? "All Accounts" : app.accounts.first?.account.email ?? "")
    }
}

/// The Mac has this in its Edit menu. The notice with the same button is gone after a few seconds.
private struct UndoButton: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if let title = app.undoTitle { Button(title, systemImage: "arrow.uturn.backward") { app.undo() } }
    }
}

private struct PhoneThread: View {
    let model: WindowModel
    /// Stays while the screen slides away, when nothing is open any more.
    @State private var thread: ThreadSummary?

    var body: some View {
        ZStack {
            if let thread { ThreadView(thread: thread, model: model).id(thread.id) } else { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.openThread, initial: true) { if let open = model.openThread { thread = open } }
        .task(id: thread?.id) {
            model.readSoon()
            await model.learnSender()
        }
        .overlay(alignment: .bottom) { ToastView() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Assistant", systemImage: MailAction.assistant.icon) { model.assistant.isOpen = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis") {
                    Section { UndoButton() }
                    ForEach([[MailAction.toggleRead, .toggleStar], [.label, .move, model.leaveOrReturn == .archive ? .moveToInbox : .archive, .spam],
                             [.mute, .unsubscribe, .autoArchive], [.find, .translate, .print]], id: \.self) { group in
                        Section { ForEach(group, id: \.self) { button($0) } }
                    }
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                button(model.leaveOrReturn)
                button(.trash)
                button(.snooze)
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Menu("Reply", systemImage: MailAction.reply.icon) {
                    ForEach([MailAction.forward, .replyAll, .reply], id: \.self) { button($0) }
                } primaryAction: { model.run(.reply) }
            }
        }
    }

    private func button(_ action: MailAction) -> some View {
        let title = model.title(of: action)
        return Button(title, systemImage: action.icon) {
            model.run(action, shown: title)
            // An unread conversation is one to come back to.
            if action == .toggleRead { model.selection = [] }
        }
    }
}
