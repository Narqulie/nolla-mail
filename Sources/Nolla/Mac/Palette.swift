import NollaCore
import SwiftUI

/// Everything Nolla can do, found by typing. Opened with Command-K.
struct Palette: View {
    let model: WindowModel
    @Environment(\.openWindow) private var openWindow
    @State private var text = ""
    @State private var picked = 0
    @FocusState private var focused: Bool

    struct Command: Identifiable {
        var title: String
        var icon: String
        var hint = ""
        var run: () -> Void
        var id: String { title + icon }
    }

    private var commands: [Command] {
        var all: [Command] = []
        for action in MailAction.allCases where !(action.needsSelection && model.selection.isEmpty) {
            let title = model.title(of: action)
            all.append(Command(title: title, icon: action.icon, hint: action.hint) { model.run(action, shown: title) })
        }
        for box in Mailbox.allCases { all.append(Command(title: "Go to \(box.title)", icon: box.icon) { go(.mailbox(box)) }) }
        all.append(Command(title: "Go to Send Later", icon: Symbol.sendLater) { go(.scheduled) })
        all.append(Command(title: "Go to Attachments", icon: "paperclip") { go(.attachments) })
        for (index, state) in model.app.accounts.enumerated() where model.app.accounts.count > 1 {
            all.append(Command(title: "Switch to \(state.account.email)", icon: "person.crop.circle", hint: "⌘\(index + 1)") { model.show(account: state.id) })
        }
        for name in model.inboxTabs {
            all.append(Command(title: "Open Tab \(name)", icon: "rectangle.topthird.inset.filled") { go(.mailbox(.inbox)); model.show(tab: name) })
        }
        for name in model.labels { all.append(Command(title: "Go to Label \(name)", icon: "tag") { go(.label(name)) }) }
        if !model.selection.isEmpty {
            for (title, date) in SnoozePanel.choices() { all.append(Command(title: "Snooze until \(title)", icon: "clock") { model.snooze(until: date) }) }
            for name in model.labelsToMoveTo { all.append(Command(title: "Move to \(name)", icon: "folder") { model.move(toLabel: name) }) }
        }
        all.append(Command(title: "Search Options", icon: "slider.horizontal.3", hint: "⌥⌘F") { model.searchOptionsOpen = true })
        all.append(Command(title: "New Tab", icon: "plus.rectangle.on.rectangle") { model.editingTab = TabDraft(accountId: model.accountId) })
        all.append(Command(title: "Check for New Mail", icon: "arrow.clockwise", hint: "⇧⌘N") { Task { await model.app.service?.checkForMail() } })
        all.append(Command(title: "Keyboard Shortcuts", icon: "keyboard", hint: "?") { openWindow(id: "shortcuts") })
        return all
    }

    /// Titles that have every typed word, those starting with the text first.
    private var found: [Command] {
        let words = text.split(separator: " ")
        let matching = commands.filter { command in words.allSatisfy { command.title.localizedStandardContains($0) } }
        let start = matching.filter { $0.title.lowercased().hasPrefix(text.lowercased()) }.map(\.id)
        return matching.filter { start.contains($0.id) } + matching.filter { !start.contains($0.id) }
    }

    var body: some View {
        let found = found
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Type a command", text: $text).textFieldStyle(.plain).focused($focused)
                    .onSubmit { run(found) }
                    .onKeyPress(.downArrow) { picked = min(picked + 1, found.count - 1); return .handled }
                    .onKeyPress(.upArrow) { picked = max(picked - 1, 0); return .handled }
            }
            .font(.title3).padding(16)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(found.enumerated()), id: \.element.id) { index, command in
                            Button { picked = index; run(found) } label: {
                                HStack(spacing: 10) {
                                    Symbol(name: command.icon).frame(width: 20).foregroundStyle(index == picked ? .white : .secondary)
                                    Text(command.title).lineLimit(1)
                                    Spacer()
                                    Text(command.hint).foregroundStyle(index == picked ? .white : .secondary)
                                }
                                .foregroundStyle(index == picked ? .white : .primary)
                                .padding(.horizontal, 10).padding(.vertical, 7)
                                .background(index == picked ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 10))
                                .filledTint()
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(index == picked ? .isSelected : [])
                        }
                        if found.isEmpty { Text("No command matches.").foregroundStyle(.secondary).padding(24) }
                    }.padding(8)
                }
                .frame(height: 340)
                .onChange(of: picked) { if found.indices.contains(picked) { proxy.scrollTo(found[picked].id) } }
            }
        }
        .frame(width: 540)
        .pane(.rect(cornerRadius: Style.cardRadius), glass: true)
        .onChange(of: text) { picked = 0 }
        .onExitCommand { model.paletteOpen = false }
        .task {
            focused = true
            // The window can still be handing the cursor to another view as this opens.
            try? await Task.sleep(for: .milliseconds(150))
            focused = true
        }
    }

    private func go(_ place: Place) {
        model.searchText = ""
        model.place = place
    }

    private func run(_ found: [Command]) {
        guard found.indices.contains(picked) else { return }
        let command = found[picked]
        model.paletteOpen = false
        // The palette has to be gone before a command that opens a panel of its own.
        Task { command.run() }
    }
}
