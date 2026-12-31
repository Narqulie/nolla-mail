import GRDB
import NollaCore
import SwiftUI

extension MailFile.Kind {
    var title: String {
        switch self {
        case .pdf: "PDFs"
        case .image: "Images"
        case .document: "Documents"
        case .other: "Other"
        }
    }
}

/// The files of all mail in one list.
struct FileList: View {
    let model: WindowModel
    @Environment(AppModel.self) private var app
    /// Nil until they are read.
    @State private var files: [MailFile]?
    @State private var kind: MailFile.Kind?
    @State private var text = ""
    @State private var opener = FileOpener()

    var body: some View {
        let shown = (files ?? []).filter { (kind == nil || $0.kind == kind) && $0.matches(text) }
        List(shown) { row($0).washedRow() }
            .listStyle(.inset)
            .overlay {
                if files == nil { ProgressView() } else if files?.isEmpty == true {
                    ContentUnavailableView("No Attachments", systemImage: "paperclip", description: Text("Files from your mail show here."))
                } else if shown.isEmpty { ContentUnavailableView.search }
            }
            .topBar {
                HStack(spacing: 10) {
                    TextField("Name, sender or subject", text: $text).textFieldStyle(.plain).autocorrectionDisabled()
                        .padding(.horizontal, 12).padding(.vertical, 8).background(.quaternary.opacity(0.6), in: .capsule)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    Picker("Kind", selection: $kind) {
                        Text("All Files").tag(MailFile.Kind?.none)
                        ForEach(MailFile.Kind.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }.pickerStyle(.menu).labelsHidden().fixedSize()
                }.padding(.horizontal, 16).padding(.vertical, 8)
            }
            .quickLookPreview($opener.shown)
            .task(id: model.accounts.map(\.id)) {
                guard let database = app.service?.database else { return }
                do { for try await found in database.files(accounts: model.accounts.map(\.id)).values(in: database.pool) { files = found } } catch is CancellationError {} catch { app.show(error) }
            }
    }

    private func row(_ item: MailFile) -> some View {
        let name = Preview.safeName(item.file.filename), message = item.message
        return HStack(spacing: 12) {
            Button { Task { await opener.open(item.file, of: message) } } label: {
                HStack(spacing: 12) {
                    ZStack {
                        if opener.isBusy(item.file, message) { ProgressView().controlSize(.small) } else { Platform.icon(forFile: name).resizable().scaledToFit() }
                    }.frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(message.date, format: .dateTime.day().month().year()).font(.caption).foregroundStyle(.secondary).layoutPriority(1)
                        }
                        Text("\(Address(message.sender).display) · \(message.subject.isEmpty ? "(no subject)" : message.subject)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        Text(Int64(item.file.size), format: .byteCount(style: .file)).font(.caption).foregroundStyle(.secondary)
                    }
                }.contentShape(.rect)
            }.disabled(opener.isBusy(item.file, message))
            Button("Show Conversation", systemImage: "envelope") { model.show(threadOf: message) }
                .labelStyle(.iconOnly).foregroundStyle(.tint).padding(12).contentShape(.rect).padding(-12).help("Show the conversation")
        }
        .buttonStyle(.plain).padding(.vertical, 4)
        .contextMenu {
            FileMenu(file: item.file, message: message, opener: opener)
            Button("Show Conversation", systemImage: "envelope") { model.show(threadOf: message) }
        }
    }
}
