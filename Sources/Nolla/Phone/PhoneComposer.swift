import ImageIO
import NollaCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PhoneComposer: View {
    let request: ComposeRequest
    @State private var model: ComposeModel
    @State private var editor = Editor()
    @State private var discarded = false
    @State private var asking = false
    @State private var choosingFiles = false
    @State private var choosingPhotos = false
    @State private var photosInText = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var picking: Delivery?
    @Environment(\.dismiss) private var dismiss

    private enum Delivery: String, Identifiable { case send, remind; var id: String { rawValue } }

    init(request: ComposeRequest) {
        self.request = request
        _model = State(initialValue: ComposeModel.undone[request.id] ?? ComposeModel())
    }

    var body: some View {
        NavigationStack {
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
            .safeAreaBar(edge: .bottom) { if model.ready { tools } }
            .overlay(alignment: .bottom) { ToastView(errorsOnly: true) }
            .navigationTitle(model.title)
            .navigationSubtitle(model.note)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { if model.hasContent, model.ready { asking = true } else { dismiss() } }
                        .confirmationDialog("Keep this message?", isPresented: $asking) {
                            Button("Save Draft") { dismiss() }
                            Button("Delete Draft", role: .destructive) {
                                discarded = true
                                Task { await model.discard() }
                                dismiss()
                            }
                        }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send", systemImage: "paperplane.fill") { send() }.disabled(!model.ready).filledTint()
                }
            }
            .disabled(model.sending)
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 { model.attach(urls) }
        }
        .photosPicker(isPresented: $choosingPhotos, selection: $photos, matching: .images, preferredItemEncoding: .compatible)
        .onChange(of: photos) { if !photos.isEmpty { take(photos) } }
        .sheet(item: $picking) { kind in
            TimePicker(title: kind == .send ? "Send Later" : "Remind Me") { date in
                if kind == .send { model.sendAt = date } else { model.remindAt = date }
            }.dialog().presentationDetents([.medium])
        }
        .alert("Send Anyway?", isPresented: Binding { model.warning != nil } set: { if !$0 { model.warning = nil } }) {
            Button("Send Anyway") { send(despiteWarning: true) }
            Button("Cancel", role: .cancel) {}
        } message: { Text(model.warning ?? "") }
        .onAppear { AppModel.shared.composing.append(model) }
        .task {
            ComposeModel.undone[request.id] = nil
            await model.open(request)
        }
        .onDisappear { model.close(saving: !discarded) }
    }

    /// Above the keyboard, where a thumb reaches it.
    private var tools: some View {
        HStack(spacing: 4) {
            Menu("Attach", systemImage: "paperclip") {
                Button("Files", systemImage: "folder") { choosingFiles = true }
                Button("Photos", systemImage: "photo.on.rectangle") { (photosInText, choosingPhotos) = (false, true) }
                Button("Photo in the Text", systemImage: "photo") { (photosInText, choosingPhotos) = (true, true) }
            }
            Menu("Send Later or Remind", systemImage: "clock") {
                Section("Send Later") {
                    ForEach(DeliveryTimes.send(), id: \.0) { title, date in time(title, date) { model.sendAt = date } }
                    Button("Choose Time…") { picking = .send }
                }
                Section("Remind Me If Nobody Replies") {
                    ForEach(DeliveryTimes.remind(after: model.sendAt ?? .now), id: \.0) { title, date in time(title, date) { model.remindAt = date } }
                    Button("Choose Time…") { picking = .remind }
                }
            }
            Button("Continue Writing", systemImage: "sparkles") { continueWriting() }.disabled(model.suggesting)
            if !model.snippets.isEmpty {
                Menu("Insert Snippet", systemImage: "curlybraces") { ForEach(model.snippets) { snippet in Button(snippet.shortcut) { insert(snippet) } } }
            }
            Spacer()
            Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        }
        .labelStyle(.iconOnly).buttonStyle(.glass).controlSize(.large)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func time(_ title: String, _ date: Date, set: @escaping () -> Void) -> some View {
        Button(action: set) {
            Text(title)
            Text(date, format: .dateTime.weekday().hour().minute())
        }
    }

    /// The suggestion goes in at the cursor and stays selected, so Delete takes it away.
    private func continueWriting() {
        guard let view = editor.view else { return }
        let place = view.selectedRange.location
        Task {
            guard let more = await model.continuation(of: (view.text as NSString).substring(to: place)) else { return }
            view.becomeFirstResponder()
            view.suggest(more, at: place)
        }
    }

    private func insert(_ snippet: Snippet) {
        guard let view = editor.view else { return }
        view.becomeFirstResponder()
        view.suggest(snippet.text(for: model.to), at: NSMaxRange(view.selectedRange))
        view.selectedRange = NSRange(location: NSMaxRange(view.selectedRange), length: 0)
    }

    private func take(_ items: [PhotosPickerItem]) {
        photos = []
        let inText = photosInText
        Task {
            for (index, item) in items.enumerated() {
                do {
                    guard var data = try await item.loadTransferable(type: Data.self), let source = CGImageSourceCreateWithData(data as CFData, nil),
                          var type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }) else { throw MailError.server("The photo could not be read.") }
                    // The server takes only these in the text. The picker is asked for JPEG, but a raw photo, for one, has none.
                    if inText, ![UTType.jpeg, .png, .gif, .webP].contains(type) {
                        guard let jpeg = Photo.jpeg(data) else { throw MailError.server("The photo could not be read.") }
                        (data, type) = (jpeg, .jpeg)
                    }
                    let mime = type.preferredMIMEType ?? "application/octet-stream", name = "Photo \(index + 1).\(type.preferredFilenameExtension ?? "jpg")"
                    if inText { editor.view?.insert(data, name: name, type: mime) } else { model.attachPhoto(data, name: name, type: mime) }
                } catch { AppModel.shared.show(error) }
            }
        }
    }

    private func send(despiteWarning: Bool = false) {
        Task {
            if await model.send(despiteWarning: despiteWarning) {
                discarded = true
                dismiss()
            }
        }
    }
}

/// Addresses separated by commas, completed from past mail in rows below the field.
struct RecipientField: View {
    let label: String
    @Binding var text: String
    var wantsCursor = false
    @Environment(AppModel.self) private var app
    @State private var suggestions: [String] = []
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("", text: $text, axis: .vertical).lineLimit(1...3).focused($focused).accessibilityLabel(label)
                .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
            if focused {
                ForEach(suggestions.prefix(4), id: \.self) { person in
                    Button { text = (parts.dropLast() + [person]).joined(separator: ", ") + ", " } label: {
                        VStack(alignment: .leading) {
                            Text(Address(person).display).lineLimit(1)
                            if !Address(person).name.isEmpty { Text(Address(person).email).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                        }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(.rect)
                    }.buttonStyle(.plain)
                }
            }
        }
        .task(id: text) {
            guard focused, let last = parts.last else { suggestions = []; return }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let found = (try? await app.service?.database.contacts(matching: last)) ?? []
            if !Task.isCancelled { suggestions = found.contains(last) ? [] : found }
        }
        .onChange(of: wantsCursor, initial: true) { if wantsCursor { focused = true } }
    }

    private var parts: [String] { text.hasSuffix(", ") ? [] : Address.list(text) }
}
