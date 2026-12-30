import NollaCore
import SwiftUI

/// What each mailbox signs with.
struct SignatureSettings: View {
    let database: MailDatabase
    @Environment(AppModel.self) private var app

    var body: some View {
        Section("Signatures") {
            ForEach(app.accounts) { SignatureRow(database: database, account: $0.id, email: $0.account.email) }
        }
    }
}

private struct SignatureRow: View {
    let database: MailDatabase
    let account, email: String
    /// Nil until it is read.
    @State private var choice: SignatureChoice?
    @State private var identity: Identity?
    @State private var editing = false

    var body: some View {
        row.task {
            do {
                identity = try await database.identity(account: account)
                choice = try await database.signatureChoice(account: account)
            } catch { AppModel.shared.show(error) }
        }
    }

    @ViewBuilder private var row: some View {
        #if os(macOS)
        LabeledContent(email) {
            HStack {
                Text(used)
                Button("Edit…") { editing = true }.disabled(choice == nil).accessibilityLabel("Edit the signature of \(email)")
            }
        }
        .sheet(isPresented: $editing) { editor }
        #else
        NavigationLink { editor } label: {
            VStack(alignment: .leading) {
                Text(email).lineLimit(1).truncationMode(.middle)
                Text(used).font(.callout).foregroundStyle(.secondary)
            }
        }.disabled(choice == nil)
        #endif
    }

    private var used: String {
        guard let choice else { return "" }
        return switch choice.source {
        case .server: "From Inbox Zero"
        case .own where !choice.own.isEmpty: "Written on this \(Platform.device)"
        case .own, .none: "No signature"
        }
    }

    @ViewBuilder private var editor: some View {
        if let choice {
            SignatureEditor(database: database, account: account, email: email, server: identity?.signature, choice: choice) { self.choice = $0 }
        }
    }
}

private struct SignatureEditor: View {
    let database: MailDatabase
    let account, email: String
    /// Nil when the server has not been asked yet.
    let server: String?
    let saved: (SignatureChoice) -> Void
    @State private var choice: SignatureChoice
    @State private var text = NSAttributedString()
    @State private var loaded = false
    @State private var editor = Editor()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    init(database: MailDatabase, account: String, email: String, server: String?, choice: SignatureChoice, saved: @escaping (SignatureChoice) -> Void) {
        (self.database, self.account, self.email, self.server, self.saved) = (database, account, email, server, saved)
        _choice = State(initialValue: choice)
    }

    var body: some View {
        Form {
            Section(email) {
                Picker("Signature", selection: $choice.source) {
                    Text("From Inbox Zero").tag(SignatureChoice.Source.server)
                    Text("Written on this \(Platform.device)").tag(SignatureChoice.Source.own)
                    Text("None").tag(SignatureChoice.Source.none)
                }
                switch choice.source {
                case .server:
                    if let server, !server.isEmpty { MailFragment(html: server, maxHeight: 160) } else {
                        Text(server == nil ? "The signature has not been read from the server yet." : "No signature is set in Inbox Zero.").foregroundStyle(.secondary)
                    }
                case .own:
                    if loaded {
                        RichTextEditor(text: Binding { text } set: { write($0) }, editor: editor, addImage: { _, _, _ in nil }, focus: false, label: "Signature text")
                            .frame(height: 160)
                    }
                case .none: EmptyView()
                }
                Toggle("Add to replies and forwards", isOn: $choice.onReplies)
                Text("Stored on this \(Platform.device) only.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped).windowSize(width: 460, height: 420)
        #if os(macOS)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.sheetTint() } }
        #else
        .navigationTitle("Signature")
        #endif
        // Reading HTML runs the run loop, which must not happen while the view is being made.
        .task {
            guard !loaded else { return }
            text = RichText.read(choice.own)
            loaded = true
        }
        // Quitting a Mac app closes nothing either, so it is saved while it is written.
        .task(id: choice) {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { save() }
        }
        .onDisappear(perform: save)
        // An iPhone may end an app in the background without closing anything.
        .onChange(of: phase) { if phase != .active { save() } }
    }

    private func write(_ new: NSAttributedString) {
        text = new
        // Only what the user typed changes the stored HTML, so that drafts signed with it are still recognised.
        choice.own = new.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : RichText.html(new)
    }

    private func save() {
        let choice = choice
        saved(choice)
        Task { do { try await database.setSignatureChoice(choice, account: account) } catch { AppModel.shared.show(error) } }
    }
}
