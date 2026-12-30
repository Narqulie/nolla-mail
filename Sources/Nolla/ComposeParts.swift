import NollaCore
import SwiftUI

/// Who a message goes to, what it is about and when it leaves.
struct ComposeFields: View {
    @Bindable var model: ComposeModel
    #if os(macOS)
    private static let label: CGFloat = 52
    #else
    private static let label: CGFloat = 62
    #endif

    var body: some View {
        VStack(spacing: 0) {
            if model.senders.count > 1 {
                row("From") {
                    Picker("From", selection: $model.sender) { ForEach(model.senders, id: \.self) { Text($0.email).tag($0) } }
                        .labelsHidden().buttonStyle(.borderless).fixedSize()
                    Spacer()
                }
            }
            row("To") {
                #if os(macOS)
                RecipientField(label: "To", text: $model.to)
                #else
                RecipientField(label: "To", text: $model.to, wantsCursor: model.ready && model.to.isEmpty)
                #endif
                if !model.showCopies { Button("Cc Bcc") { model.showCopies = true }.linkButton() }
            }
            if model.showCopies {
                row("Cc") { RecipientField(label: "Cc", text: $model.cc) }
                row("Bcc") { RecipientField(label: "Bcc", text: $model.bcc) }
            }
            row("Subject") { TextField("", text: $model.subject).textFieldStyle(.plain).accessibilityLabel("Subject") }
            if model.sendAt != nil || model.remindAt != nil {
                Divider().padding(.leading, Self.label + 22)
                HStack(spacing: 8) {
                    if let date = model.sendAt { chosen("Sends", date, "clock") { model.sendAt = nil } }
                    if let date = model.remindAt { chosen("Reminds", date, "bell") { model.remindAt = nil } }
                    Spacer()
                }.padding(.leading, Self.label + 22).padding(.vertical, 8)
            }
        }
    }

    private func chosen(_ verb: String, _ date: Date, _ icon: String, clear: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Label("\(verb) \(date.formatted(.dateTime.weekday().day().month().hour().minute()))", systemImage: icon)
            Button("Clear", systemImage: "xmark.circle.fill", action: clear).labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .font(.callout).padding(.horizontal, 10).padding(.vertical, 4).background(.quaternary, in: .capsule)
    }

    private func row(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label).foregroundStyle(.secondary).frame(width: Self.label, alignment: .trailing)
                content()
            }.padding(.horizontal, 14).padding(.vertical, 8)
            Divider().padding(.leading, Self.label + 22).opacity(label == "Subject" ? 0 : 1)
        }
    }
}

/// What stands under the text: files, the signature and the quoted message.
struct ComposeExtras: View {
    @Bindable var model: ComposeModel
    @State private var showBelow = false
    @State private var belowHeight: CGFloat = 60
    @State private var doubt: LinkDoubt?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !model.attached.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(model.attached) { file in
                        HStack(spacing: 6) {
                            if let trouble = file.trouble {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(trouble).accessibilityLabel("Not attached yet: \(trouble)")
                            } else if file.state == .stored { Image(systemName: "paperclip") } else { ProgressView().controlSize(.mini) }
                            Text(file.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220)
                            Text(Int64(file.size), format: .byteCount(style: .file)).foregroundStyle(.secondary).font(.caption)
                            Button("Remove \(file.name)", systemImage: "xmark.circle.fill") { model.remove(file) }
                                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("Remove \(file.name)")
                                .contentShape(.rect.inset(by: -12))
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5).background(.quaternary, in: .capsule)
                    }
                }
            }
            if !(model.signature + model.quote).isEmpty || model.signatures.count > 1 {
                HStack {
                    Button(showBelow ? "Hide Signature and Quote" : "Show Signature and Quote", systemImage: "ellipsis") { showBelow.toggle() }
                        .labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.capsule)
                        .help("Signature and quoted message")
                    signatureMenu
                }.controlSize(.small)
                if showBelow {
                    ScrollView {
                        MailWebView(html: HTML.document(html: model.signature + model.quote, text: nil, remoteContent: false, showQuote: true),
                                    height: $belowHeight, inline: { _ in nil }, open: follow).frame(height: belowHeight)
                            .modifier(LinkQuestion(doubt: $doubt))
                    }.frame(maxHeight: 200)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.bottom, 14)
    }

    private func follow(_ url: URL, text: String?) {
        guard url.scheme?.lowercased() != "mailto" else { return }
        doubt = LinkDoubt(url, text: text)
        if doubt == nil { Platform.open(url) }
    }

    @ViewBuilder private var signatureMenu: some View {
        if model.signatures.count > 1 {
            Picker("Signature", selection: $model.signature) {
                Text("No Signature").tag("")
                ForEach(model.signatures) { Text($0.name).tag($0.signatureHtml) }
                if !model.signature.isEmpty, !model.signatures.contains(where: { $0.signatureHtml == model.signature }) { Text("Standard").tag(model.signature) }
            }.fixedSize()
        }
    }
}

struct TimePicker: View {
    let title: String
    let pick: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var date = Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: .now + 86_400)!

    var body: some View {
        Form { DatePicker(title, selection: $date, in: Date.now...) }
            .formStyle(.grouped).windowSize(width: 420, height: 110)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Set Time") { pick(date); dismiss() }.sheetTint() }
            }
    }
}
