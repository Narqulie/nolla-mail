import NollaCore
import SwiftUI

/// A split inbox tab being made or changed.
struct TabDraft: Identifiable {
    struct Condition: Identifiable, Equatable { let id = UUID(); var kind = "LABEL"; var value = "" }

    let id = UUID()
    var splitId: String?
    var accountId: String?
    var name = ""
    var matchAll = false
    var conditions = [Condition()]

    init(accountId: String?) { self.accountId = accountId }

    init(split: Split, accountId: String) {
        (splitId, self.accountId, name, matchAll) = (split.id, accountId, split.name, split.matchAll)
        conditions = split.filters.map { Condition(kind: $0.kind, value: $0.value ?? "") }
    }
}

struct TabEditor: View {
    @State var draft: TabDraft
    let assistant: AssistantModel
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var presets: [SplitPreset] = []
    @State private var problem: String?
    @State private var wish = ""
    @State private var busy = false

    private static let kinds = [("LABEL", "Label"), ("FROM", "From"), ("TO", "To"), ("CATEGORY", "Category"),
                                ("UNREAD", "Unread"), ("STARRED", "Starred"), ("OLDER_THAN", "Older Than")]
    private static let categories = [("CATEGORY_PERSONAL", "Primary"), ("CATEGORY_UPDATES", "Updates"), ("CATEGORY_PROMOTIONS", "Promotions"),
                                     ("CATEGORY_SOCIAL", "Social"), ("CATEGORY_FORUMS", "Forums")]
    private static let ages = [("3d", "3 Days"), ("1w", "A Week"), ("1m", "A Month")]

    private var account: MailDatabase.AccountState? { app.accounts.first { $0.id == draft.accountId } ?? app.accounts.first }

    var body: some View {
        Form {
            if draft.splitId == nil {
                if app.accounts.count > 1 {
                    Picker("Account", selection: Binding { account?.id } set: { draft.accountId = $0 }) {
                        ForEach(app.accounts) { Text($0.account.email).tag(String?.some($0.id)) }
                    }
                }
                Section("Describe It") {
                    HStack {
                        TextField("Mail to show", text: $wish, prompt: Text("Receipts from the last month")).labelsHidden().onSubmit(describe)
                        Button("Make Tab", systemImage: "sparkles", action: describe).disabled(wish.trimmingCharacters(in: .whitespaces).isEmpty || assistant.busy)
                    }
                }
            }
            Section(draft.splitId == nil ? "Or Build It" : "") {
                TextField("Name", text: $draft.name)
            }
            Section {
                Picker("Show inbox mail that matches", selection: $draft.matchAll) {
                    Text("Any Condition").tag(false)
                    Text("Every Condition").tag(true)
                }
                ForEach($draft.conditions) { $condition in row($condition) }
                Button("Add Condition", systemImage: "plus") { draft.conditions.append(.init()) }.buttonStyle(.borderless)
            }
            if draft.splitId == nil, !presets.isEmpty {
                Section("Ready-Made Tabs") {
                    ForEach(presets) { preset in
                        LabeledContent {
                            Button("Add") { save { try await $0.addSplit(preset: preset.presetId, account: $1) } }.accessibilityLabel("Add \(preset.name)")
                        } label: {
                            Text(preset.name)
                            if let text = preset.description { Text(text) }
                        }
                    }
                }
            }
            if let problem { Text(problem).foregroundStyle(.red) }
        }
        .formStyle(.grouped).windowSize(width: 480, height: draft.splitId == nil ? 520 : 380)
        .disabled(busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button(draft.splitId == nil ? "Add Tab" : "Save", action: submit).disabled(busy).sheetTint() }
        }
        .task(id: account?.id) {
            guard draft.splitId == nil, let id = account?.id else { return }
            // Ready-made tabs that would switch on an AI rule on the server are left to the web app.
            presets = ((try? await app.service?.splitPresets(account: id)) ?? []).filter { !$0.added && $0.createsSystemType == nil }
        }
    }

    private func row(_ condition: Binding<TabDraft.Condition>) -> some View {
        HStack {
            Picker("Condition", selection: condition.kind) { ForEach(Self.kinds, id: \.0) { Text($0.1).tag($0.0) } }
                .labelsHidden().fixedSize()
                .onChange(of: condition.wrappedValue.kind) { condition.wrappedValue.value = "" }
            switch condition.wrappedValue.kind {
            case "LABEL": choice(condition.value, (account?.labels ?? []).filter(\.isUserLabel).map { ($0.id, $0.name) })
            case "CATEGORY": choice(condition.value, Self.categories)
            case "OLDER_THAN": choice(condition.value, Self.ages)
            case "FROM", "TO": TextField("Address", text: condition.value, prompt: Text("name@example.com or @example.com")).labelsHidden()
            default: Spacer()
            }
            Button("Remove Condition", systemImage: "minus.circle") { draft.conditions.removeAll { $0.id == condition.wrappedValue.id } }
                .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(draft.conditions.count == 1)
        }
    }

    private func choice(_ value: Binding<String>, _ options: [(String, String)]) -> some View {
        Picker("Value", selection: value) {
            Text("Choose").tag("")
            ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
            // A label this Mac has not heard of still has to survive an edit.
            if !value.wrappedValue.isEmpty, !options.contains(where: { $0.0 == value.wrappedValue }) { Text(value.wrappedValue).tag(value.wrappedValue) }
        }
        .labelsHidden()
    }

    /// The server only lets its assistant turn words into a tab.
    private func describe() {
        let wish = wish.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wish.isEmpty else { return }
        dismiss()
        assistant.ask("Make an inbox tab for this: \(wish)", only: account?.id)
    }

    private func submit() {
        let name = draft.name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { problem = "Give the tab a name."; return }
        let filters = draft.conditions.map {
            Split.Condition(kind: $0.kind, value: ["UNREAD", "STARRED"].contains($0.kind) ? nil : $0.value.trimmingCharacters(in: .whitespaces))
        }
        guard filters.allSatisfy({ $0.value != "" }) else { problem = "Fill in or remove the empty condition."; return }
        save { try await $0.saveSplit(id: draft.splitId, name: name, matchAll: draft.matchAll, filters: filters, account: $1) }
    }

    private func save(_ work: @escaping (MailService, String) async throws -> Void) {
        guard let service = app.service, let account = account?.id else { return }
        (busy, problem) = (true, nil)
        Task {
            defer { busy = false }
            do {
                try await work(service, account)
                dismiss()
            } catch { problem = error.localizedDescription }
        }
    }
}
