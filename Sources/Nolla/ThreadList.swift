import NollaCore
import SwiftUI

struct ThreadList: View {
    @Bindable var model: WindowModel
    @Environment(AppModel.self) private var app

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: selection) {
                ForEach(model.rows) { row in
                    switch row {
                    case .bundle(let group, let open): BundleRow(group: group, open: open, model: model).tag(row.id).washedRow()
                    case .thread(let thread, let inBundle):
                        ThreadRow(thread: thread, model: model)
                        .padding(.leading, inBundle ? 14 : 0)
                        .tag(thread.id)
                        .washedRow()
                        .swipeActions(edge: .trailing) {
                            swipe(.archive, thread).tint(.green)
                            swipe(.trash, thread).tint(.red)
                        }
                        .swipeActions(edge: .leading) {
                            swipe(.toggleRead, thread).tint(.blue)
                            if !model.opensSelection { swipe(.snooze, thread).tint(.orange) }
                        }
                    }
                }
                // Reaching this means the end of the list is on screen.
                Text(model.endNote ?? "").font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 1).listRowSeparator(.hidden).washedRow().selectionDisabled().id(model.threads.count).onAppear { model.loadMore() }
            }
            .listStyle(.inset)
            .contextMenu(forSelectionType: ThreadID.self) { ids in
                if !ids.isEmpty {
                    ContextMenu(model: model, ids: ids)
                }
            } primaryAction: { ids in
                if let bundle = ids.first(where: \.accountId.isEmpty) { return model.toggleBundle(bundle.threadId) }
                // Double-click or Return on a draft goes on writing it.
                // On an iPhone this is a tap, which opens the conversation unless it is only a draft.
                guard let thread = model.threads.first(where: { ids.contains($0.id) }) else { return }
                if !model.opensSelection, thread.messages.contains(where: { !$0.draft }) { return model.open(thread.id) }
                guard let draft = thread.messages.last(where: \.draft) else { return }
                app.openComposer(ComposeRequest(kind: .draft, message: draft))
            }
            .onChange(of: model.selection) { if model.selection.count == 1, let id = model.selection.first { proxy.scrollTo(id) } }
        }
        .overlay { if model.threads.isEmpty { empty } }
        .topBar {
            VStack(spacing: 0) {
                ForEach(model.accounts) { state in
                    if case .problem(let text) = app.status[state.id] { problem(text, account: state.account.email) }
                }
                ForEach(app.leftBehind.prefix(3)) { unsent($0) }
                if !model.tabs.isEmpty { TabStrip(model: model) }
                if model.isSearching {
                    HStack {
                        Text(model.searchingServer ? "Searching the whole mailbox" : model.threads.count == 1 ? "1 conversation" : "\(model.threads.count) conversations").foregroundStyle(.secondary)
                        Spacer()
                        Button("Options…") { model.searchOptionsOpen = true }.linkButton().help("Search Options (⌥⌘F)")
                    }.font(.callout).padding(.horizontal, 16).padding(.vertical, 6)
                }
                if model.searchFellShort {
                    Label("The server did not search for this. Only mail on this \(Platform.device) is shown.", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 6)
                }
            }
        }
    }

    /// An iPhone's list clears the selection after every tap, which would close what the tap opened.
    private var selection: Binding<Set<ThreadID>> {
        let listens = model.opensSelection || model.selecting
        return listens ? $model.selection : .constant([])
    }

    private func swipe(_ action: MailAction, _ thread: ThreadSummary) -> some View {
        Button(action == .toggleRead && !thread.unread ? "Mark as Unread" : action.title, systemImage: action.icon) {
            model.run(action, on: [thread.id])
        }
    }

    private func unsent(_ message: KeptMessage) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "square.and.pencil").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(message.subject.isEmpty ? "Message without a subject" : message.subject).fontWeight(.semibold).lineLimit(1)
                Text(message.maybeSent ? "Perhaps sent. Look in Sent before you send it again." : "Not sent, and only on this \(Platform.device).").foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Button("Open") { app.openComposer(ComposeRequest(kept: message)) }
        }
        .font(.callout).card().padding(.horizontal, 10).padding(.vertical, 6)
    }

    private func problem(_ text: String, account: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(account).fontWeight(.semibold)
                // No fixedSize: the split view measures columns at almost no width, and the window would grow to fit.
                Text(text).foregroundStyle(.secondary).lineLimit(5)
                if let server = app.serverURL { Link("Open Web App", destination: server) }
            }
        }
        .font(.callout).card().padding(.horizontal, 10).padding(.vertical, 6)
    }

    @ViewBuilder private var empty: some View {
        if model.searchingServer || !model.loaded {
            ProgressView()
        } else if model.isSearching {
            ContentUnavailableView.search(text: model.searchText)
        } else if model.place == .mailbox(.inbox), model.accounts.allSatisfy({ app.status[$0.id] == .ready }), !model.accounts.isEmpty {
            // The one flourish: the number the app is named after.
            VStack(spacing: 0) {
                Text("0").font(Style.title(132)).foregroundStyle(.tint)
                Text(model.openTab.map { $0 == model.tabs.first ? "Nothing left" : "Nothing in \($0)" } ?? "Nothing left")
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else if app.accounts.isEmpty, let problem = app.startProblem {
            ContentUnavailableView("Your Mail Is Not Here Yet", systemImage: "wifi.exclamationmark", description: Text("\(problem) Nolla keeps trying."))
        } else if model.accounts.contains(where: { app.status[$0.id] == .syncing }) || app.accounts.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("Getting your mail").foregroundStyle(.secondary)
            }
        } else {
            Text("No mail in \(model.place.title)").foregroundStyle(.secondary)
        }
    }
}

/// Conversations of one tab or sender, folded into a row that opens in place.
struct BundleRow: View {
    let group: ListRow.Group
    let open: Bool
    let model: WindowModel

    private var senders: String {
        var names: [String] = []
        for thread in group.threads {
            let name = Address(thread.newest.sender).display
            if !names.contains(name) { names.append(name) }
        }
        return group.id.hasPrefix("tab:") ? names.joined(separator: ", ") : group.threads.map(\.subject).joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(open ? "Close Bundle" : "Open Bundle", systemImage: "chevron.right") { model.toggleBundle(group.id) }
                .labelStyle(.iconOnly).buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 7).contentShape(.rect.inset(by: -10))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(group.name).fontWeight(group.unread > 0 ? .semibold : .regular).lineLimit(1)
                    Text("\(group.threads.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    Spacer(minLength: 4)
                    if group.unread > 0 { Text("\(group.unread) unread").font(.caption).foregroundStyle(.secondary) }
                }
                Text(senders).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing) {
            Button("Archive All", systemImage: "archivebox") {
                model.app.perform(.archive, on: group.threads.flatMap(\.messages).filter(\.inbox), title: "Archived \(group.threads.count) conversations")
            }.tint(.green)
        }
    }
}

/// The split inbox. Tab and Shift-Tab step through it.
struct TabStrip: View {
    let model: WindowModel
    @Namespace private var glass
    @State private var deleting: String?
    /// How many points of the strip are out of sight on either side.
    @State private var hidden = Hidden()
    @State private var overflows = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `over` is by how much the strip is too wide, below zero when there is room left.
    private struct Hidden: Equatable { var before = 0.0, after = 0.0, over = 0.0 }
    /// What ends the strip: the plus after its gap, or the button for all tabs.
    private static let gap = 6.0, plus = 44.0, arrow = 40.0

    var body: some View {
        HStack(spacing: 0) {
            strip(showsNew: !overflows)
            if overflows { more }
        }
    }

    /// Every tab by name, for a strip that does not show them all.
    private var more: some View {
        Menu("All Tabs", systemImage: "chevron.down") {
            ForEach(model.tabs, id: \.self) { name in
                let count = model.unread[name] ?? 0
                Toggle(count > 0 ? "\(name) (\(count))" : name, isOn: Binding { name == model.openTab } set: { _ in model.show(tab: name) })
            }
            Divider()
            Button("New Tab…", systemImage: "plus") { model.editingTab = TabDraft(accountId: model.accountId) }
        }
        .labelStyle(.iconOnly).menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).foregroundStyle(.secondary)
        .frame(width: Self.arrow, height: 44).contentShape(.rect).help("All Tabs")
    }

    private func strip(showsNew: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: Self.gap) {
                    ForEach(model.tabs, id: \.self) { name in
                        let open = name == model.openTab
                        let count = model.unread[name] ?? 0
                        Button { model.show(tab: name) } label: {
                            HStack(spacing: 5) {
                                Text(name).fontWeight(open ? .semibold : .regular)
                                if count > 0 { Text("\(count)").foregroundStyle(.secondary).monospacedDigit() }
                            }
                            .font(.callout)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            // One piece of glass for the whole strip. It slides to the open tab.
                            // The others are faint, and one that is cut off at the edge shows that there are more.
                            .background { if !open { Capsule().fill(.quaternary.opacity(0.45)) } }
                            .background { if open { Capsule().fill(.tint.opacity(0.18)).pane(.capsule, glass: true).matchedGeometryEffect(id: "open", in: glass) } }
                            // The strip takes a tap over its whole height.
                            .padding(.vertical, 7).contentShape(.rect)
                        }
                        .buttonStyle(.plain).id(name)
                        .accessibilityAddTraits(open ? .isSelected : [])
                        .contextMenu { menu(name) }
                    }
                    if showsNew { Button("New Tab", systemImage: "plus") { model.editingTab = TabDraft(accountId: model.accountId) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).frame(width: Self.plus, height: 44).contentShape(.rect).help("New Tab") }
                }
                .padding(.horizontal, 10)
                .withoutBounce()
                .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: model.openTab)
            }
            .scrollIndicators(.never)
            .onScrollGeometryChange(for: Hidden.self) { place in
                let over = place.contentSize.width - place.containerSize.width
                return Hidden(before: max(0, place.contentOffset.x), after: max(0, over - place.contentOffset.x), over: over)
            } action: { _, new in
                hidden = new
                // The question is always whether the tabs fit with the plus. While the button shows, the strip is measured without
                // the plus and beside the button, so the difference is added. Otherwise the two states disagree and the strip flickers.
                overflows = new.over + (overflows ? Self.gap + Self.plus - Self.arrow : 0) > 1
            }
            // Fades where there is more. The chip at the edge stays visible, so that it shows.
            .mask {
                HStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(hidden.before > 1 ? 0 : 1), .black], startPoint: .leading, endPoint: .trailing).frame(width: 22)
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(hidden.after > 1 ? 0 : 1)], startPoint: .leading, endPoint: .trailing).frame(width: 22)
                }
            }
            .confirmationDialog("Delete the tab \(deleting ?? "")?", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } }, presenting: deleting) { name in
                Button("Delete", role: .destructive) { model.deleteTab(name) }
            } message: { _ in Text("The mail in it stays where it is. The tab also goes away in Inbox Zero.") }
            .onChange(of: model.openTab) { if let name = model.openTab { withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { proxy.scrollTo(name) } } }
        }
    }
}

extension TabStrip {
    @ViewBuilder private func menu(_ name: String) -> some View {
        // The tab without conditions is the inbox itself.
        let targets = model.splits(named: name).filter { !$0.split.filters.isEmpty }
        ForEach(targets, id: \.account.id) { state, split in
            Button(targets.count == 1 ? "Edit Tab…" : "Edit in \(state.account.email)…") { model.editingTab = TabDraft(split: split, accountId: state.id) }
        }
        Button("Move Left") { model.shiftTab(name, by: -1) }.disabled(name == model.tabs.first)
        Button("Move Right") { model.shiftTab(name, by: 1) }.disabled(name == model.tabs.last)
        if !targets.isEmpty {
            Divider()
            Button("Delete Tab", role: .destructive) { deleting = name }
        }
    }
}

struct ThreadRow: View {
    let thread: ThreadSummary
    let model: WindowModel

    private var people: String {
        let sentOnly = thread.messages.allSatisfy { $0.sent || $0.draft }
        if sentOnly { return "To: " + (thread.newest.recipients.map { Address($0).display }.joined(separator: ", ")) }
        var names: [String] = []
        for message in thread.messages where !message.draft {
            let name = message.sent ? "Me" : Address(message.sender).display
            if !names.contains(name) { names.append(name) }
        }
        return names.count == 1 ? names[0] : names.map { $0 == "Me" ? $0 : String($0.split(separator: " ").first ?? "") }.joined(separator: ", ")
    }

    private var labels: [MailLabel] {
        let known = model.app.accounts.first { $0.id == thread.id.accountId }?.labels ?? []
        return known.filter { $0.isUserLabel && !$0.isHidden && thread.labelIds.contains($0.id) && $0.name != model.openTab }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(.tint).frame(width: 7, height: 7).opacity(thread.unread ? 1 : 0)
                .accessibilityLabel(thread.unread ? "Unread" : "")
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(people).fontWeight(thread.unread ? .semibold : .regular).lineLimit(1)
                    if thread.messages.count > 1 { Text("\(thread.messages.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                    if thread.hasDraft { Text("Draft").font(.caption).foregroundStyle(.red) }
                    Spacer(minLength: 4)
                    if thread.hasAttachments { Image(systemName: "paperclip").font(.caption).foregroundStyle(.secondary) }
                    if thread.starred { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow) }
                    Text(shortDate).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Text(thread.subject.isEmpty ? "(no subject)" : thread.subject).lineLimit(1)
                HStack(spacing: 5) {
                    if model.accountId == nil { AccountTag(accountId: thread.id.accountId) }
                    ForEach(labels.prefix(2)) { label in
                        Text(label.name).font(.caption2).lineLimit(1).padding(.horizontal, 6).padding(.vertical, 1)
                            .background((Color(hex: label.color?.backgroundColor) ?? .secondary).opacity(0.22), in: .capsule)
                            .fixedSize()
                    }
                    Text(HTML.plainText(thread.newest.preview)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var shortDate: String {
        if let snoozed = thread.newest.snoozedUntil, model.place == .mailbox(.snoozed) {
            return Date(timeIntervalSince1970: Double(snoozed) / 1000).formatted(.dateTime.day().month().hour().minute())
        }
        let calendar = Calendar.current
        if calendar.isDateInToday(thread.date) { return thread.date.formatted(.dateTime.hour().minute()) }
        if let days = calendar.dateComponents([.day], from: thread.date, to: .now).day, days < 6 { return thread.date.formatted(.dateTime.weekday(.abbreviated)) }
        if calendar.isDate(thread.date, equalTo: .now, toGranularity: .year) { return thread.date.formatted(.dateTime.day().month(.abbreviated)) }
        return thread.date.formatted(.dateTime.day().month(.defaultDigits).year())
    }
}

extension Color {
    init?(hex: String?) {
        guard let hex, hex.hasPrefix("#"), hex.count == 7, let value = Int(hex.dropFirst(), radix: 16) else { return nil }
        self.init(red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }
}

/// A view of its own, so that a name can change while the menu is open.
private struct ContextMenu: View {
    let model: WindowModel
    let ids: Set<ThreadID>

    var body: some View {
        ForEach(MailAction.contextGroups, id: \.self) { group in
            ForEach(group, id: \.self) { action in
                let title = model.title(of: action, for: ids)
                Button(title, systemImage: action.icon) { model.run(action, on: ids, shown: title) }
            }
            Divider()
        }
        .labelStyle(.titleAndIcon)
        .task { model.learnSender(of: ids) }
    }
}
