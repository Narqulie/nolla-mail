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
    /// A message to open once the sheet in front of it is gone.
    @State private var next: ComposeRequest?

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
        .sheet(item: $composing) { PhoneComposer(request: $0).environment(app) }
        .onAppear {
            app.openComposer = { request in
                guard model.panel != nil || model.assistant.isOpen else { return composing = request }
                next = request
                model.panel = nil
                model.assistant.isOpen = false
            }
            if !savedAccount.isEmpty { model.show(account: savedAccount) }
            model.observe()
            takePendingThread()
        }
        .onChange(of: app.accounts) { model.observe() }
        .onChange(of: model.accountId) { savedAccount = model.accountId ?? "" }
        .onChange(of: app.pendingThread) { takePendingThread() }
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
        composing = next ?? composing
        next = nil
    }

    private func takePendingThread() {
        guard let thread = app.pendingThread else { return }
        app.pendingThread = nil
        composing = nil
        if model.accountId != nil, model.accountId != thread.accountId { model.show(account: thread.accountId) }
        model.reveal([thread])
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
                    if box == .sent { row("Scheduled", "calendar.badge.clock", .scheduled) }
                }
            }
            if !model.labels.isEmpty {
                Section("Labels") { ForEach(model.labels, id: \.self) { row($0, "tag", .label($0)) } }
            }
        }
        .washed()
        .navigationTitle("Mailboxes")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Settings", systemImage: "gearshape") { showsSettings = true } } }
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
                Label { Text(title) } icon: { Image(systemName: icon).foregroundStyle(.tint) }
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
            if model.place == .scheduled, !model.isSearching { ScheduledList(model: model) } else { ThreadList(model: model) }
        }
        .environment(\.editMode, .constant(model.selecting ? .active : .inactive))
        .refreshable {
            await app.service?.catchUp(within: 15)
            // A refresh that ends under a finger leaves the blur of the navigation bar stretched over the list (iOS 27.2).
            while scrolling, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        }
        .onScrollPhaseChange { _, phase in scrolling = phase != .idle }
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
                        ForEach([MailAction.label, .move, .toggleStar, .moveToInbox, .spam], id: \.self) { action in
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

    @State private var scrolling = false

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

private struct PhoneThread: View {
    let model: WindowModel
    /// Stays while the screen slides away, when nothing is open any more.
    @State private var thread: ThreadSummary?

    private var leavesInbox: MailAction {
        [.mailbox(.trash), .mailbox(.spam), .mailbox(.archive), .mailbox(.snoozed)].contains(model.place) ? .moveToInbox : .archive
    }

    var body: some View {
        ZStack {
            if let thread { ThreadView(thread: thread, model: model).id(thread.id) } else { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.openThread, initial: true) { if let open = model.openThread { thread = open } }
        .task(id: thread?.id) { model.readSoon() }
        .overlay(alignment: .bottom) { ToastView() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Assistant", systemImage: MailAction.assistant.icon) { model.assistant.isOpen = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis") {
                    ForEach([[MailAction.toggleRead, .toggleStar], [.label, .move, leavesInbox == .archive ? .moveToInbox : .archive, .spam],
                             [.unsubscribe, .autoArchive], [.translate, .print]], id: \.self) { group in
                        Section { ForEach(group, id: \.self) { button($0) } }
                    }
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                button(leavesInbox)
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
        Button(model.title(of: action), systemImage: action.icon) {
            model.run(action)
            // An unread conversation is one to come back to.
            if action == .toggleRead { model.selection = [] }
        }
    }
}
