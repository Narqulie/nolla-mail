import NollaCore
import SwiftUI

struct SnoozePanel: View {
    let model: WindowModel
    @State private var choosing = false
    @State private var custom = Calendar.current.date(byAdding: .day, value: 1, to: .now)!

    static func choices(now: Date = .now, calendar: Calendar = .current) -> [(String, Date)] {
        func at(_ hour: Int, weekday: Int? = nil) -> Date {
            var parts = DateComponents(hour: hour)
            parts.weekday = weekday
            return calendar.nextDate(after: now, matching: parts, matchingPolicy: .nextTime)!
        }
        func tomorrow(_ hour: Int) -> Date {
            calendar.date(bySettingHour: hour, minute: 0, second: 0, of: calendar.date(byAdding: .day, value: 1, to: now)!)!
        }
        var result: [(String, Date)] = []
        if calendar.component(.hour, from: now) < 17 { result.append(("This Evening", at(18))) }
        result.append(("Tomorrow", tomorrow(8)))
        result.append(("Saturday", at(9, weekday: 7)))
        result.append(("Next Monday", at(8, weekday: 2)))
        // On a Sunday, tomorrow is next Monday.
        return result.enumerated().filter { index, choice in !result[..<index].contains { $0.1 == choice.1 } }.map(\.element)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Snooze until").font(.headline)
            ForEach(Array(Self.choices().enumerated()), id: \.offset) { index, choice in
                Button { pick(choice.1) } label: {
                    HStack {
                        #if os(macOS)
                        Text("\(index + 1)").foregroundStyle(.tertiary).monospacedDigit()
                        #endif
                        Text(choice.0)
                        Spacer(minLength: 24)
                        Text(choice.1, format: .dateTime.weekday().hour().minute()).foregroundStyle(.secondary).monospacedDigit()
                    }.pressable().contentShape(.rect)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [])
            }
            Divider()
            // Shown on request: an open date field would take the number keys.
            if choosing {
                HStack {
                    DatePicker("", selection: $custom, in: Date.now...).labelsHidden()
                    Button("Snooze") { pick(custom) }
                }
            } else { Button("Choose Time…") { choosing = true }.linkButton() }
        }
        .padding(14).panel(width: 290)
    }

    private func pick(_ date: Date) {
        model.panel = nil
        model.snooze(until: date)
    }
}

struct LabelPanel: View {
    let model: WindowModel
    @State private var filter = ""
    @FocusState private var focused: Bool

    private var names: [String] {
        let accounts = Set(model.selectedThreads.map(\.id.accountId))
        let all = Set(model.app.accounts.filter { accounts.contains($0.id) }.flatMap { $0.labels.filter(\.isUserLabel).map(\.name) })
        return all.filter { filter.isEmpty || $0.localizedStandardContains(filter) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var body: some View {
        VStack(spacing: 8) {
            TextField("Find a label", text: $filter).textFieldStyle(.roundedBorder).focused($focused)
                .onSubmit { if let first = names.first { model.toggleLabel(first); model.panel = nil } }
            if let new = model.newLabel(filter) {
                Button("Create “\(new)”", systemImage: "plus") {
                    model.panel = nil
                    model.createLabel(new, apply: true)
                }.linkButton().frame(maxWidth: .infinity, alignment: .leading)
            } else if names.isEmpty {
                Text(filter.isEmpty ? "This account has no labels." : "No label matches.").foregroundStyle(.secondary).padding(.vertical, 12)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(names, id: \.self) { name in
                        Button { model.toggleLabel(name) } label: {
                            HStack {
                                let state = model.hasLabel(name)
                                Image(systemName: state == true ? "checkmark" : "minus").opacity(state == false ? 0 : 1).frame(width: 16)
                                Text(name).lineLimit(1)
                                Spacer()
                            }.padding(.vertical, 5).pressable().contentShape(.rect)
                        }.buttonStyle(.plain)
                    }
                }
            }.frame(maxHeight: 280)
        }
        .padding(12).panel(width: 260)
        .onAppear { focused = Platform.takesCursor }
    }
}

/// Where to file the selection: labels in Gmail, folders in Outlook.
struct MovePanel: View {
    let model: WindowModel
    @State private var filter = ""
    @State private var folders: [Folder]?
    @FocusState private var focused: Bool

    private var account: MailDatabase.AccountState? {
        let ids = Set(model.selectedThreads.map(\.id.accountId))
        return ids.count == 1 ? model.app.accounts.first { $0.id == ids.first } : nil
    }
    private var usesFolders: Bool { account?.account.provider == "microsoft" }

    private var choices: [(name: String, run: () -> Void)] {
        let all: [(name: String, run: () -> Void)] = usesFolders
            ? (folders ?? []).map { folder in (folder.displayName, { model.move(to: folder, account: account!.id) }) }
            : model.labels.map { name in (name, { model.move(toLabel: name) }) }
        return all.filter { filter.isEmpty || $0.name.localizedStandardContains(filter) }
    }

    var body: some View {
        VStack(spacing: 8) {
            TextField("Move to", text: $filter).textFieldStyle(.roundedBorder).focused($focused)
                .onSubmit { if let first = choices.first { pick(first.run) } }
            if usesFolders, folders == nil { ProgressView().controlSize(.small) } else if choices.isEmpty {
                Text(filter.isEmpty ? "There is nowhere to move this mail." : "Nothing matches.").foregroundStyle(.secondary).padding(.vertical, 12)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(choices, id: \.name) { choice in
                        Button { pick(choice.run) } label: {
                            Label(choice.name, systemImage: usesFolders ? "folder" : "tag").lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5).pressable().contentShape(.rect)
                        }.buttonStyle(.plain)
                    }
                }
            }.frame(maxHeight: 280)
        }
        .padding(12).panel(width: 260)
        .onAppear { focused = Platform.takesCursor }
        .task {
            guard usesFolders, let id = account?.id else { return }
            do { folders = try await model.app.service?.folders(account: id) } catch { model.app.show(error); folders = [] }
        }
    }

    private func pick(_ run: () -> Void) {
        model.panel = nil
        run()
    }
}

struct ToastView: View {
    var errorsOnly = false
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let toast = app.toast, toast.isError || !errorsOnly {
                HStack(spacing: 14) {
                    if toast.isError { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Text(toast.text).lineLimit(3)
                    if let action = toast.action { Button(action.title, action: action.run).linkButton().fontWeight(.semibold) }
                }
                .font(.callout.weight(.medium))
                .padding(.horizontal, 18).padding(.vertical, 11)
                .pane(.capsule, glass: true)
                .padding(.bottom, 22)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                .id(toast.id)
            }
        }
        .animation(.smooth(duration: 0.25), value: app.toast?.id)
    }
}
