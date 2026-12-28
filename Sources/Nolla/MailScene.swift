import NollaCore
import SwiftUI

/// The questions and forms that belong to a list of mail, wherever they are asked from.
struct MailDialogs: ViewModifier {
    @Bindable var model: WindowModel
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content
        .sheet(item: $model.editingTab) { TabEditor(draft: $0, assistant: model.assistant).dialog() }
        .sheet(isPresented: $model.searchOptionsOpen) { SearchOptions(model: model).dialog() }
        .confirmationDialog(senderTitle, isPresented: Binding { model.sender != nil } set: { if !$0 { model.sender = nil } }, presenting: model.sender) { prompt in
            if prompt.page != nil {
                Button("Unsubscribe") { model.unsubscribe(prompt, archive: false) }
                Button("Unsubscribe and Archive Their Mail") { model.unsubscribe(prompt, archive: true) }
            } else if let address = prompt.mailto {
                Button("Write to Unsubscribe") {
                    let parts = URLComponents(url: address, resolvingAgainstBaseURL: false)
                    var request = ComposeRequest(accountId: prompt.message.accountId, to: parts?.path ?? "")
                    request.subject = parts?.queryItems?.first { $0.name.lowercased() == "subject" }?.value ?? "unsubscribe"
                    app.openComposer(request)
                }
            }
            Button("Block") { model.block(prompt, archive: false) }
            Button("Block and Archive Their Mail") { model.block(prompt, archive: true) }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text((prompt.options.links.isEmpty ? "This sender offers no way to unsubscribe. " : prompt.page == nil ? "This sender takes requests by mail only. " : "")
                 + "Blocked senders can still write to you, but their mail skips the inbox.")
        }
        .confirmationDialog(model.discarding.count == 1 ? "Discard this draft?" : "Discard \(model.discarding.count) drafts?",
                            isPresented: Binding { !model.discarding.isEmpty } set: { if !$0 { model.discarding = [] } }) {
            Button("Discard", role: .destructive) { app.perform(.discardDraft, on: model.discarding) }
        } message: { Text("You cannot undo this.") }
    }

    private var senderTitle: String {
        guard let prompt = model.sender else { return "" }
        return prompt.options.links.isEmpty ? "Block \(prompt.address.display)?" : "Unsubscribe from \(prompt.address.display)?"
    }
}

/// Suggests what the search understands: filters first, then people as you type.
struct SearchSuggestions: ViewModifier {
    let model: WindowModel
    @Environment(AppModel.self) private var app
    @State private var people: [String] = []

    func body(content: Content) -> some View {
        content.searchSuggestions { found }
            .task(id: model.searchText) { people = (try? await app.service?.database.contacts(matching: lastWord, limit: 4)) ?? [] }
    }

    private var lastWord: String { model.searchText.split(separator: " ", omittingEmptySubsequences: false).last.map(String.init) ?? "" }

    @ViewBuilder private var found: some View {
        if model.searchText.isEmpty {
            ForEach([("Unread", "is:unread", "envelope.badge"), ("Starred", "is:starred", "star"),
                     ("With Attachments", "has:attachment", "paperclip"), ("Last 7 Days", "newer_than:7d", "calendar"),
                     ("Larger Than 5 MB", "larger:5M", "externaldrive")], id: \.1) { title, query, icon in
                Label(title, systemImage: icon).searchCompletion(query)
            }
        } else {
            ForEach(people, id: \.self) { person in
                Label("From \(Address(person).display)", systemImage: "person.crop.circle")
                    .searchCompletion(model.searchText.dropLast(lastWord.count) + "from:\(Address(person).email)")
            }
        }
    }
}
