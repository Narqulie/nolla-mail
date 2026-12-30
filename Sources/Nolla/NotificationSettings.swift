import NollaCore
import SwiftUI

extension NotifyLevel {
    var title: String {
        switch self {
        case .off: "Off"
        case .quiet: "Quiet"
        case .notify: "Notify"
        }
    }
}

/// The row in Settings that leads to the levels.
struct NotificationSettings: View {
    let service: MailService
    @State private var editing = false

    var body: some View {
        #if os(macOS)
        LabeledContent("Which mail") {
            Button("Choose…") { editing = true }.accessibilityLabel("Choose which mail notifies")
        }
        .sheet(isPresented: $editing) { NotificationLevels(service: service) }
        #else
        NavigationLink("Which Mail") { NotificationLevels(service: service) }
        #endif
    }
}

private struct NotificationLevels: View {
    let service: MailService
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    /// Nil until the server has answered.
    @State private var rules: [RuleRun.Rule]?
    @State private var problem: String?

    var body: some View {
        @Bindable var app = app
        Form {
            Section {
                if let rules {
                    ForEach(rules, id: \.name) { rule in
                        LevelPicker(title: rule.name, level: Binding { app.notifyChoices.level(of: rule) } set: { app.notifyChoices.rules[rule.name] = $0 })
                    }
                } else if let problem { Text(problem).foregroundStyle(.secondary) } else { ProgressView() }
            } header: { Text("Rules") } footer: {
                Text("Inbox Zero sorts new mail by these rules. When several fit, the loudest counts. Quiet mail makes no sound. Login codes always notify.\(Self.server)")
            }
            Section("Mail No Rule Fits") {
                ForEach(app.accounts) { account in
                    LevelPicker(title: account.account.email, level: Binding { app.notifyChoices.unsorted[account.id] ?? .notify } set: { app.notifyChoices.unsorted[account.id] = $0 })
                }
            }
            Section {
                ForEach(app.notifyChoices.senders.keys.sorted(), id: \.self) { sender in
                    HStack {
                        LevelPicker(title: sender, level: Binding { app.notifyChoices.senders[sender] ?? .notify } set: { app.notifyChoices.senders[sender] = $0 })
                        Button("Remove \(sender)", systemImage: "minus.circle") { app.notifyChoices.senders[sender] = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
            } header: { Text("Senders") } footer: {
                Text("A sender comes before the rules. Choose one in the menu of a message, or in a notification.")
            }
            Section {
                Button("Use Suggested Levels") { app.notifyChoices.rules = [:] }.disabled(app.notifyChoices.rules.isEmpty)
            } footer: { Text("These choices stay on this \(Platform.device).") }
        }
        .formStyle(.grouped).navigationTitle("Which Mail")
        #if os(macOS)
        .safeAreaBar(edge: .bottom) {
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).sheetTint()
            }.padding(14)
        }
        .frame(width: 460, height: 620)
        #endif
        .task {
            do {
                var found: [RuleRun.Rule] = []
                for account in app.accounts {
                    for rule in try await service.rules(account: account.id) where !found.contains(where: { $0.name == rule.name }) { found.append(rule) }
                }
                rules = found
            } catch is CancellationError {} catch { problem = error.localizedDescription }
        }
    }

    #if os(iOS)
    private static let server = " Your server tells this iPhone of mail to reply to and of login codes by itself, whatever is chosen here."
    #else
    private static let server = ""
    #endif
}

private struct LevelPicker: View {
    let title: String
    @Binding var level: NotifyLevel

    var body: some View {
        Picker(selection: $level) {
            ForEach(NotifyLevel.allCases.reversed(), id: \.self) { Text($0.title).tag($0) }
        } label: { Text(title).lineLimit(1).truncationMode(.middle) }
    }
}
