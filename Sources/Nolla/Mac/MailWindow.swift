import NollaCore
import SwiftUI

struct MailWindow: View {
    @Environment(AppModel.self) private var app
    @State private var model = WindowModel(app: .shared)
    @SceneStorage("account") private var savedAccount = ""
    @FocusState private var searching: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationSplitView {
            Sidebar(model: model).navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 300)
        } content: {
            Group {
                if model.place == .scheduled, !model.isSearching { ScheduledList(model: model) } else { ThreadList(model: model) }
            }
            .navigationSplitViewColumnWidth(min: 320, ideal: 390, max: 560)
            .toolbar {
                // Over the list, apart from the actions on the open conversation.
                ToolbarItem {
                    Button(MailAction.compose.title, systemImage: MailAction.compose.icon) { model.run(.compose) }
                        .help("New Message (C)")
                }
            }
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) { ToastView() }
                .navigationSplitViewColumnWidth(min: 400, ideal: 630)
                .toolbar { MailToolbar(model: model) }
        }
        .inspector(isPresented: Bindable(model.assistant).isOpen) {
            AssistantView(window: model, model: model.assistant).inspectorColumnWidth(min: 280, ideal: 340, max: 480)
        }
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "Search mail")
        .searchFocused($searching)
        .modifier(SearchSuggestions(model: model))
        .onChange(of: model.searchFocused) { if model.searchFocused { model.searchFocused = false; searching = true } }
        .navigationTitle(model.title)
        .navigationSubtitle(subtitle)
        .background(WindowReader(model: model))
        .focusedSceneValue(model)
        .overlay(alignment: .top) {
            if model.paletteOpen {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.001).onTapGesture { model.paletteOpen = false }.accessibilityHidden(true)
                    Palette(model: model).padding(.top, 90)
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.15), value: model.paletteOpen)
        .modifier(MailDialogs(model: model))
        .onAppear {
            if !savedAccount.isEmpty { model.show(account: savedAccount) }
            model.observe()
            takePendingThread()
        }
        // Tabs and labels arrive after the first sync, and change in the web app.
        .onChange(of: app.accounts) { model.observe() }
        .onChange(of: model.accountId) { savedAccount = model.accountId ?? "" }
        .onChange(of: app.pendingThread) { takePendingThread() }
    }

    private var subtitle: String {
        model.accountId.flatMap { id in app.accounts.first { $0.id == id }?.account.email }
            ?? (app.accounts.count > 1 ? "All Accounts" : app.accounts.first?.account.email ?? "")
    }

    @ViewBuilder private var detail: some View {
        if let thread = model.openThread {
            ThreadView(thread: thread, model: model).id(thread.id)
        } else if let bundle = model.openBundle {
            ContentUnavailableView {
                Label(bundle.name, systemImage: "square.stack")
            } description: {
                Text("\(bundle.threads.count) conversations, \(bundle.unread) unread. Return opens the bundle, and E archives all of it.")
            } actions: {
                Button(model.openBundles.contains(bundle.id) ? "Close Bundle" : "Open Bundle") { model.toggleBundle(bundle.id) }
            }
        } else if model.selection.count > 1 {
            ContentUnavailableView("\(model.selection.count) Conversations Selected", systemImage: "checklist",
                                   description: Text("Archive with E, snooze with H, or move to trash with #."))
                .frame(maxWidth: .infinity, maxHeight: .infinity).washed()
        } else {
            // Beside an empty list there is nothing to select, so nothing is asked.
            ContentUnavailableView("No Conversation Selected", systemImage: "envelope.open").opacity(model.threads.isEmpty ? 0 : 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity).washed()
        }
    }

    private func takePendingThread() {
        guard let thread = app.pendingThread else { return }
        app.pendingThread = nil
        if model.accountId != nil, model.accountId != thread.accountId { model.show(account: thread.accountId) }
        model.searchText = ""
        model.place = .mailbox(.inbox)
        if let all = model.tabs.first { model.show(tab: all) }
        Task {
            // The list has to hold the conversation before it can be selected.
            for _ in 0..<20 where !model.threads.contains(where: { $0.id == thread }) { try? await Task.sleep(for: .milliseconds(100)) }
            model.selection = [thread]
        }
    }
}

struct MailToolbar: ToolbarContent {
    @Bindable var model: WindowModel

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            button([.mailbox(.trash), .mailbox(.spam), .mailbox(.archive), .mailbox(.snoozed)].contains(model.place) ? .moveToInbox : .archive)
            button(.trash)
            button(.snooze)
                .popover(isPresented: panel(.snooze), arrowEdge: .bottom) { SnoozePanel(model: model) }
            button(.label)
                .popover(isPresented: panel(.labels), arrowEdge: .bottom) { LabelPanel(model: model) }
            button(.move)
                .popover(isPresented: panel(.move), arrowEdge: .bottom) { MovePanel(model: model) }
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            button(.reply)
            button(.replyAll)
            button(.forward)
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
            Button("Assistant", systemImage: MailAction.assistant.icon) { model.assistant.isOpen.toggle() }.help("Assistant (⌘J)")
        }
    }

    private func button(_ action: MailAction) -> some View {
        Button(action.title, systemImage: action.icon) { model.run(action) }
            .help("\(action.title) (\(action.hint))")
            .disabled(model.selection.isEmpty)
    }

    private func panel(_ kind: Panel) -> Binding<Bool> {
        Binding { model.panel == kind } set: { if !$0, model.panel == kind { model.panel = nil } }
    }
}
