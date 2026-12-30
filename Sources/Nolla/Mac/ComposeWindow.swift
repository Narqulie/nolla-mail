import NollaCore
import SwiftUI

struct ComposeWindow: View {
    let request: ComposeRequest
    @State private var model: ComposeModel
    @State private var editor = Editor()
    @State private var choosing = false
    @State private var discarded = false
    @State private var asking = false
    @State private var choosingImage = false
    @State private var timing = false
    @State private var choosingSnippet = false
    @State private var picking: Delivery?

    private enum Delivery: String, Identifiable { case send, remind; var id: String { rawValue } }
    @Environment(\.dismiss) private var dismiss

    init(request: ComposeRequest) {
        self.request = request
        _model = State(initialValue: ComposeModel.undone[request.id] ?? ComposeModel())
    }

    var body: some View {
        VStack(spacing: 0) {
            ComposeFields(model: model)
            Divider()
            if model.ready {
                RichTextEditor(text: $model.text, editor: editor, addImage: { model.attachImage($0, name: $1, type: $2) }, focus: !model.to.isEmpty)
            } else if let problem = model.problem {
                ContentUnavailableView {
                    Label("The Message Did Not Open", systemImage: "exclamationmark.triangle")
                } description: { Text(problem) } actions: { Button("Try Again") { Task { await model.open(request) } } }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            ComposeExtras(model: model)
        }
        .navigationTitle(model.title)
        .navigationSubtitle(model.note)
        .toolbar {
            ToolbarItem {
                Button("Discard", systemImage: "trash") { if model.hasContent { asking = true } else { discard() } }.help("Discard this message")
                    .confirmationDialog("Discard this message?", isPresented: $asking) {
                        Button("Discard", role: .destructive, action: discard)
                    } message: { Text("You cannot undo this.") }
            }
            ToolbarSpacer(.fixed)
            ToolbarItem {
                Button("Attach Files", systemImage: "paperclip") { choosing = true }
                    .keyboardShortcut("a", modifiers: [.command, .shift]).help("Attach files (⇧⌘A)")
            }
            ToolbarItem {
                Button("Insert Image", systemImage: "photo") { choosingImage = true }.help("Put an image in the text (⇧⌘I)")
            }
            ToolbarItem {
                Button("Continue Writing", systemImage: "sparkles") { continueWriting() }
                    .disabled(model.suggesting).help("Suggest how the text goes on (⌥⌘↩)")
            }
            if !model.snippets.isEmpty { ToolbarItem { snippetButton } }
            ToolbarSpacer(.fixed)
            ToolbarItem { deliveryButton }
            ToolbarSpacer(.fixed)
            ToolbarItem {
                Button("Send", systemImage: "paperplane.fill") { send() }
                    .buttonStyle(.glassProminent).filledTint().keyboardShortcut(.return).help("Send (⌘↩)")
            }
        }
        .disabled(model.sending)
        .overlay(alignment: .bottom) { ToastView(errorsOnly: true) }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.item], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 { model.attach(urls) }
        }
        // A second importer on the same view would replace the first.
        .background {
            Color.clear.fileImporter(isPresented: $choosingImage, allowedContentTypes: [.image]) {
                if case .success(let url) = $0 { editor.view?.insert(imageAt: url) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .insertImage)) { note in
            if let window = note.object as? NSWindow, window === editor.view?.window { choosingImage = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .continueWriting)) { note in
            if let window = note.object as? NSWindow, window === editor.view?.window { continueWriting() }
        }
        .sheet(item: $picking) { kind in
            TimePicker(title: kind == .send ? "Send Later" : "Remind Me If Nobody Replies") { date in
                if kind == .send { model.sendAt = date } else { model.remindAt = date }
            }
        }
        .alert("Send Anyway?", isPresented: Binding { model.warning != nil } set: { if !$0 { model.warning = nil } }) {
            Button("Send Anyway") { send(despiteWarning: true) }
            Button("Cancel", role: .cancel) {}
        } message: { Text(model.warning ?? "") }
        .dropDestination(for: URL.self) { urls, _ in model.attach(urls.filter(\.isFileURL)) }
        .onAppear {
            AppModel.shared.composing.append(model)
            model.bringForward = { [editor] in editor.view?.window?.makeKeyAndOrderFront(nil) }
        }
        .task {
            ComposeModel.undone[request.id] = nil
            await model.open(request)
        }
        .onDisappear { model.close(saving: !discarded) }
    }

    private func discard() {
        discarded = true
        Task { await model.discard() }
        dismiss()
    }

    /// The suggestion goes in at the cursor and stays selected, so Delete takes it away.
    private func continueWriting() {
        guard let view = editor.view else { return }
        let place = view.selectedRange().location
        Task {
            guard let more = await model.continuation(of: (view.string as NSString).substring(to: place)) else { return }
            view.window?.makeFirstResponder(view)
            view.suggest(more, at: place)
        }
    }

    private var snippetButton: some View {
        Button("Insert Snippet", systemImage: "curlybraces") { choosingSnippet = true }
            .help("Insert a text saved in Inbox Zero")
            .popover(isPresented: $choosingSnippet, arrowEdge: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(model.snippets) { snippet in
                            Button { choosingSnippet = false; insert(snippet) } label: {
                                VStack(alignment: .leading) {
                                    Text(snippet.shortcut)
                                    Text(snippet.content).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                            }.buttonStyle(.plain)
                        }
                    }.padding(14)
                }
                .frame(width: 290).frame(maxHeight: 360).fixedSize(horizontal: false, vertical: true)
            }
    }

    private func insert(_ snippet: Snippet) {
        guard let view = editor.view else { return }
        view.window?.makeFirstResponder(view)
        view.suggest(snippet.text(for: model.to), at: NSMaxRange(view.selectedRange()))
        view.setSelectedRange(NSRange(location: NSMaxRange(view.selectedRange()), length: 0))
    }

    private var deliveryButton: some View {
        Button("Send Later or Remind", systemImage: "clock") { timing = true }
            .help("Send later, or be reminded when nobody replies")
            .popover(isPresented: $timing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Send Later").font(.headline)
                    ForEach(DeliveryTimes.send(), id: \.0) { title, date in time(title, date) { model.sendAt = date } }
                    Button("Choose Time…") { pick(.send) }.linkButton()
                    Divider()
                    Text("Remind Me If Nobody Replies").font(.headline)
                    ForEach(DeliveryTimes.remind(after: model.sendAt ?? .now), id: \.0) { title, date in time(title, date) { model.remindAt = date } }
                    Button("Choose Time…") { pick(.remind) }.linkButton()
                }
                .padding(14).frame(width: 290)
            }
    }

    private func time(_ title: String, _ date: Date, set: @escaping () -> Void) -> some View {
        Button { timing = false; set() } label: {
            HStack {
                Text(title)
                Spacer(minLength: 24)
                Text(date, format: .dateTime.weekday().hour().minute()).foregroundStyle(.secondary).monospacedDigit()
            }.contentShape(.rect)
        }.buttonStyle(.plain)
    }

    private func pick(_ kind: Delivery) { timing = false; picking = kind }

    private func send(despiteWarning: Bool = false) {
        Task {
            if await model.send(despiteWarning: despiteWarning) {
                discarded = true
                dismiss()
            }
        }
    }
}

/// Addresses separated by commas, completed from past mail.
struct RecipientField: View {
    let label: String
    @Binding var text: String
    @Environment(AppModel.self) private var app
    @State private var suggestions: [String] = []
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text).textFieldStyle(.plain).focused($focused).accessibilityLabel(label)
            .textInputSuggestions(suggestions, id: \.self) { person in
                Text(person).textInputCompletion(completed(with: person))
            }
            .task(id: text) {
                guard focused, let last = parts.last else { suggestions = []; return }
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                let found = (try? await app.service?.database.contacts(matching: last)) ?? []
                if !Task.isCancelled { suggestions = found.contains(last) ? [] : found }
            }
    }

    private var parts: [String] { text.hasSuffix(", ") ? [] : Address.list(text) }
    private func completed(with person: String) -> String { (parts.dropLast() + [person]).joined(separator: ", ") + ", " }
}
