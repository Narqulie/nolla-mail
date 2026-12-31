import GRDB
import NollaCore
import QuickLook
import SwiftUI

struct ThreadView: View {
    let thread: ThreadSummary
    let model: WindowModel
    @Environment(AppModel.self) private var app
    @State private var expanded: Set<String> = []
    /// The one that finding opened. It closes again when finding goes on to another.
    @State private var openedToFind: String?
    @State private var rules: [String: [RuleRun]] = [:]
    @Environment(\.theme) private var theme

    private struct FindStep: Equatable { var message: String?, count: Int }
    private struct Reading: Equatable { var isOpen: Bool, messages: [String], translation: [String: String]? }

    /// Lets the finder know what each message says, from the top.
    private func read(_ translation: [String: String]?) async {
        guard let service = app.service else { return }
        let reader = PageReader()
        for message in thread.messages where model.finder.texts[message.id] == nil {
            var body = try? await service.database.storedBody(message)
            if body == nil {
                try? await service.loadBody(message)
                body = try? await service.database.storedBody(message)
            }
            guard !Task.isCancelled else { return }
            let translated = translation?[message.id]
            // The first message shows what it quotes, or a forwarded mail would seem empty.
            let says = body == nil ? nil : await reader.text(of: HTML.document(html: translated == nil ? body?.html : nil, text: translated ?? body?.text, remoteContent: false, showQuote: message.id == thread.messages.first?.id))
            guard !Task.isCancelled else { return }
            model.finder.read(says, in: message.id)
        }
    }

    var body: some View {
        let translation = model.translations[thread.id], finder = model.finder
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(translation?.subject.isEmpty == false ? translation!.subject : thread.subject.isEmpty ? "(no subject)" : thread.subject)
                            .font(Style.title(22)).textSelection(.enabled)
                        if model.accountId == nil { AccountTag(accountId: thread.id.accountId) }
                        if let translation {
                            HStack(spacing: 8) {
                                let name = Locale.current.localizedString(forLanguageCode: translation.language) ?? translation.language
                                if translation.texts.isEmpty { ProgressView().controlSize(.small); Text("Translating to \(name)") } else {
                                    Label("Translated to \(name)", systemImage: "translate")
                                }
                                Button("Show Original") { model.translate() }.linkButton()
                            }.font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 4).padding(.top, 14).padding(.bottom, 4)
                    ForEach(thread.messages) { message in
                        MessageView(message: message, expanded: expanded.contains(message.id), isFirst: message.id == thread.messages.first?.id,
                                    model: model, rules: rules[message.id] ?? [], translation: translation?.texts[message.id],
                                    toggle: { expanded.formSymmetricDifference([message.id]) }, discard: { model.discarding = [message] },
                                    show: { proxy.scrollTo(MessageView.page(of: message.id), anchor: UnitPoint(x: 0.5, y: $0)) })
                        .id(message.id)
                    }
                }
                .padding(.horizontal, Style.gutter).padding(.bottom, 80) // room for the toast
                .frame(maxWidth: 940).frame(maxWidth: .infinity)
            }
            // Colour from the content, which the toolbar's glass picks up. A scheme brings its own.
            .background(LinearGradient(colors: [Style.colors(for: Address(thread.newest.sender).email)[0].opacity(theme.scheme == .standard ? 0.15 : 0), .clear],
                                       startPoint: .top, endPoint: .center).ignoresSafeArea())
            .washed()
            .overlay(alignment: .bottomLeading) {
                if !model.hoveredLink.isEmpty {
                    Text(model.hoveredLink).font(.callout).lineLimit(1).truncationMode(.middle).padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.regularMaterial, in: .capsule).padding(10).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .onDisappear {
                model.hoveredLink = ""
                finder.close()
            }
            // With the steps, since the user can have closed the message that the next hit is in.
            .onChange(of: FindStep(message: finder.current?.message, count: finder.steps)) { _, step in
                guard finder.isOpen else { return openedToFind = nil }
                if let old = openedToFind, old != step.message {
                    expanded.remove(old)
                    openedToFind = nil
                }
                if let message = step.message, expanded.insert(message).inserted { openedToFind = message }
            }
            .onChange(of: translation?.texts) { finder.forget() }
            .onChange(of: thread.messages.map(\.id), initial: true) { finder.messages = thread.messages.map(\.id) }
            #if os(macOS)
            .safeAreaBar(edge: .top) { if finder.isOpen { FindBar(finder: finder).frame(maxWidth: 520) } }
            #else
            .safeAreaBar(edge: .bottom) { if finder.isOpen { FindBar(finder: finder) } }
            #endif
            .onAppear {
                // The unread messages open, or the last one when all are read.
                let unread = thread.messages.filter { !$0.read }
                expanded = Set((unread.isEmpty ? thread.messages.suffix(1) : unread[...]).map(\.id))
                if thread.messages.count > 1, let first = thread.messages.first(where: { expanded.contains($0.id) }) {
                    DispatchQueue.main.async { proxy.scrollTo(first.id, anchor: .top) }
                }
            }
            .onChange(of: thread.messages.map(\.id)) { old, new in expanded.formUnion(Set(new).subtracting(old).intersection(Set(new.suffix(1)))) }
        }
        .task {
            // Costs Gmail units, so not for a conversation that is only passed over with the arrow keys.
            do {
                try await Task.sleep(for: .milliseconds(600))
                try await app.service?.completeThread(thread.id, unasked: true)
            } catch {}
        }
        .task(id: Reading(isOpen: finder.isOpen, messages: thread.messages.map(\.id), translation: translation?.texts)) { if finder.isOpen { await read(translation?.texts) } }
        .task(id: thread.messages.map(\.id)) { rules = (try? await app.service?.ruleRuns(for: thread.messages.filter { !$0.sent && !$0.draft })) ?? rules }
    }
}

struct MessageView: View {
    let message: Message
    let expanded: Bool
    let isFirst: Bool
    let model: WindowModel
    let rules: [RuleRun]
    let translation: String?
    let toggle: () -> Void
    let discard: () -> Void
    /// Brings a place in the page into view, from 0 at its top to 1.
    let show: (Double) -> Void
    static func page(of id: String) -> String { "page-\(id)" }

    @Environment(AppModel.self) private var app
    @State private var content: NollaCore.Body?
    @State private var problem: String?
    @State private var height: CGFloat = 60
    @State private var showImages = false
    @State private var showQuote = false
    @State private var showDetails = false
    @State private var showSender = false
    @State private var showRules = false
    @State private var doubt: LinkDoubt?

    @State private var pages = Pages()

    /// What a message looks like. Large mail takes long to go through, and a view is drawn many times.
    private final class Pages {
        struct Key: Equatable { var content: NollaCore.Body, translation: String?, images, quote: Bool }
        struct Page { var html: String, isRemote, hasQuote: Bool }
        private var last: (key: Key, page: Page)?

        func page(_ key: Key) -> Page {
            if let last, last.key == key { return last.page }
            let html = key.content.html ?? "", translation = key.translation
            let page = Page(html: HTML.document(html: translation == nil ? html : nil, text: translation ?? key.content.text, remoteContent: key.images, showQuote: key.quote),
                            isRemote: HTML.hasRemoteContent(html), hasQuote: HTML.hasQuote(html))
            last = (key, page)
            return page
        }
    }

    private var sender: Address { Address(message.sender) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header.contentShape(.rect).onTapGesture(perform: toggle)
                .accessibilityElement(children: .contain).accessibilityAction(named: expanded ? "Collapse" : "Expand", toggle)
            if expanded { bodyView }
        }
        .card()
        .task(id: expanded) { if expanded { await load() } }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Button { showSender = true } label: { Avatar(address: sender) }.buttonStyle(.plain)
                .help("About \(sender.display)").accessibilityLabel("About \(sender.display)")
                .popover(isPresented: $showSender, arrowEdge: .leading) { SenderPanel(message: message, model: model) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(sender.display).fontWeight(.semibold).lineLimit(1)
                    #if os(macOS)
                    // The address decides who wrote it; a name can claim anything.
                    if !sender.name.isEmpty { Text(sender.email).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                    #endif
                    if message.draft { Text("Draft").font(.callout).foregroundStyle(.red) }
                    Spacer()
                    #if os(macOS)
                    ruleButton
                    #endif
                    if message.starred { Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption) }
                    Text(message.date, format: Self.dateFormat).font(.callout).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
                    if expanded, !message.draft { answerMenu }
                }
                #if os(iOS)
                if expanded, !sender.name.isEmpty { Text(sender.email).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                #endif
                if expanded {
                    Button { showDetails.toggle() } label: {
                        Text(showDetails ? details : recipients)
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading).lineLimit(showDetails ? nil : 1)
                    }.buttonStyle(.plain).help(showDetails ? "Hide addresses" : "Show addresses")
                } else {
                    Text(HTML.plainText(message.preview)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                #if os(iOS)
                if expanded { ruleButton }
                #endif
            }
        }
    }

    #if os(macOS)
    private static let dateFormat = Date.FormatStyle.dateTime.day().month().year().hour().minute()
    #else
    private static let dateFormat = Date.FormatStyle.dateTime.day().month(.defaultDigits).hour().minute()
    #endif

    /// The toolbar answers the newest message. This one answers the message it stands on.
    private var answerMenu: some View {
        Menu("Answer This Message", systemImage: MailAction.reply.icon) {
            ForEach([MailAction.reply, .replyAll, .forward], id: \.self) { action in
                Button(action.title, systemImage: action.icon) { model.answer(message, action) }
            }
            if !message.sent {
                Picker("Notifications From \(sender.display)", systemImage: "bell", selection: Binding {
                    app.notifyChoices.senders[NotifyChoices.key(for: message.sender)]
                } set: { app.notifyChoices.senders[NotifyChoices.key(for: message.sender)] = $0 }) {
                    Text("By Rule").tag(NotifyLevel?.none)
                    ForEach(NotifyLevel.allCases.reversed(), id: \.self) { Text($0.title).tag(Optional($0)) }
                }.pickerStyle(.menu)
            }
        }
        .labelStyle(.iconOnly).menuIndicator(.hidden).buttonStyle(.borderless).fixedSize().contentShape(.rect.inset(by: -12)).help("Answer this message")
    }

    @ViewBuilder private var ruleButton: some View {
        if !rules.isEmpty {
            Button(rules.count == 1 ? rules[0].rule?.name ?? "" : "\(rules.count) rules", systemImage: "wand.and.sparkles") { showRules = true }
                .buttonStyle(.borderless).font(.callout).lineLimit(1).help("Why Inbox Zero's rules acted on this")
                .popover(isPresented: $showRules, arrowEdge: .bottom) {
                    RulePanel(runs: rules) { showRules = false; model.assistant.ask($0, only: message.accountId) }
                }
        }
    }

    private var recipients: String {
        let all = (message.recipients + message.cc).map { Address($0).short }
        return all.isEmpty ? "No recipients" : "To " + all.joined(separator: ", ")
    }

    private var details: String {
        [("To", message.recipients), ("Cc", message.cc), ("Bcc", message.bcc)].filter { !$0.1.isEmpty }
            .map { "\($0.0): \($0.1.joined(separator: ", "))" }.joined(separator: "\n")
    }

    @ViewBuilder private var bodyView: some View {
        if let content {
            let html = content.html ?? ""
            if let file = content.attachments.first(where: { $0.mimeType.lowercased().hasSuffix("/calendar") || $0.mimeType.lowercased() == "application/ics" || $0.filename.lowercased().hasSuffix(".ics") }), !message.sent {
                InvitationCard(message: message, file: file)
            }
            if !message.sent, let code = LoginCode.find(subject: message.subject, preview: HTML.plainText(message.preview)) {
                Button("Copy \(code)", systemImage: "doc.on.doc") {
                    Platform.copy(code)
                    app.show(Toast(text: "Copied \(code)"))
                }
            }
            let images = showImages || app.allowsImages(from: message.sender)
            let page = pages.page(.init(content: content, translation: translation, images: images, quote: showQuote || isFirst))
            if translation == nil, !images, page.isRemote {
                HStack {
                    Label("Remote images are not loaded.", systemImage: "eye.slash").foregroundStyle(.secondary)
                    Spacer()
                    Button("Load Images") { showImages = true }
                    Button("Always from \(sender.short)") { app.alwaysAllowImages(from: message.sender); showImages = true }
                }
                .font(.callout).controlSize(.small)
            }
            let finder = model.finder, hit = finder.current?.message == message.id ? finder.current?.index : nil
            MailWebView(html: page.html, height: $height, inline: { await inline($0, in: content) }, search: .init(text: finder.text, current: hit), found: { count, place, search in
                finder.found(count, in: message.id, for: search.text)
                if let place { show(place) }
            }, hover: { model.hoveredLink = $0 }, open: follow)
            .frame(height: height).id(Self.page(of: message.id))
            .clipShape(.rect(cornerRadius: 10))
            .modifier(LinkQuestion(doubt: $doubt))
            if translation == nil, !isFirst, page.hasQuote {
                Button(showQuote ? "Hide Quoted Text" : "Show Quoted Text", systemImage: "ellipsis") { showQuote.toggle() }
                    .labelStyle(.iconOnly).buttonStyle(.bordered).controlSize(.small).buttonBorderShape(.capsule)
                    .help(showQuote ? "Hide quoted text" : "Show quoted text")
            }
            let files = content.attachments.filter { !$0.inline || $0.contentId == nil || !html.contains("cid:\($0.contentId!)") }
            if !files.isEmpty { AttachmentList(files: files, message: message) }
            if message.draft {
                HStack {
                    Button("Edit Draft") { app.openComposer(ComposeRequest(kind: .draft, message: message)) }
                    Button("Discard…", action: discard)
                }
            }
        } else if let problem {
            HStack {
                Text(problem).foregroundStyle(.secondary)
                Button("Try Again") { Task { await fetch() } }
            }
        } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 60) }
    }

    private func follow(_ url: URL, text: String?) {
        if url.scheme?.lowercased() == "mailto" { return app.openComposer(ComposeRequest(accountId: message.accountId, mailto: url)) }
        doubt = LinkDoubt(url, text: text)
        if doubt == nil { Platform.open(url) }
    }

    private func load() async {
        guard let database = app.service?.database else { return }
        do {
            for try await body in database.body(message).values(in: database.pool) {
                if let body { content = body } else { await fetch() }
            }
        } catch is CancellationError {} catch { problem = error.localizedDescription }
    }

    private func fetch() async {
        problem = nil
        do { try await app.service?.loadBody(message) } catch is CancellationError {} catch { problem = error.localizedDescription }
    }

    private func inline(_ contentId: String, in body: NollaCore.Body) async -> (Data, String)? {
        guard let file = body.attachments.first(where: { $0.contentId == contentId }),
              let data = try? await app.service?.attachment(file, of: message) else { return nil }
        return (data, file.mimeType)
    }
}

/// A link whose text names another site than the one it goes to, or whose text could not be read.
struct LinkDoubt {
    let url: URL, named: String?
    init?(_ url: URL, text: String?) {
        self.url = url
        named = text.flatMap { HTML.otherSite(namedIn: $0, than: url) }
        if text != nil, named == nil { return nil }
    }
    var target: String { url.host(percentEncoded: false) ?? url.absoluteString }
}

/// Asks before such a link is opened.
struct LinkQuestion: ViewModifier {
    @Binding var doubt: LinkDoubt?

    func body(content: Content) -> some View {
        content.alert(doubt?.named == nil ? "Open This Link?" : "This Link Goes Elsewhere", isPresented: Binding { doubt != nil } set: { if !$0 { doubt = nil } }, presenting: doubt) { doubt in
            Button("Open \(doubt.target)") { Platform.open(doubt.url) }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(Platform.device == "Mac" ? .defaultAction : .cancelAction)
        } message: { doubt in
            Text(doubt.named.map { "The text says \($0), but the link goes to \(doubt.target)." } ?? "The link goes to \(doubt.target). Nolla could not read its text.")
        }
    }
}

/// Fetches files to look at or to save.
@Observable
final class FileOpener {
    var shown: URL?
    /// The file asked for last. A slower one before it does not take its place.
    private var wanted: String?
    /// Files on their way, by message and file.
    private(set) var busy: Set<String> = []

    func isBusy(_ file: Attachment, _ message: Message) -> Bool { busy.contains(message.id + file.id) }

    private func load(_ file: Attachment, of message: Message) async throws -> Data {
        guard let service = AppModel.shared.service else { throw MailError.signedOut }
        busy.insert(message.id + file.id)
        defer { busy.remove(message.id + file.id) }
        return try await service.attachment(file, of: message)
    }

    /// What cannot be shown is offered to save.
    func open(_ file: Attachment, of message: Message) async {
        let name = Preview.safeName(file.filename)
        guard Preview.canShow(name) else { return await save([file], of: message) }
        wanted = message.id + file.id
        do {
            let data = try await load(file, of: message)
            if wanted == message.id + file.id { shown = try Preview.file(data, name: name) }
        } catch { AppModel.shared.show(error) }
    }

    func save(_ files: [Attachment], of message: Message) async {
        do { try await Platform.save(files.map { Preview.safeName($0.filename) }) { try await load(files[$0], of: message) } } catch { AppModel.shared.show(error) }
    }
}

struct AttachmentList: View {
    let files: [Attachment]
    let message: Message
    @State private var opener = FileOpener()

    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(files) { file in chip(file) }
            if files.count > 1 { Button("Save All…") { Task { await opener.save(files, of: message) } }.disabled(!opener.busy.isEmpty) }
        }
        .quickLookPreview($opener.shown)
    }

    private func chip(_ file: Attachment) -> some View {
        let name = Preview.safeName(file.filename), canShow = Preview.canShow(name)
        return Button { Task { await opener.open(file, of: message) } } label: {
            HStack(spacing: 7) {
                if opener.isBusy(file, message) { ProgressView().controlSize(.mini) } else {
                    Platform.icon(forFile: name).resizable().scaledToFit().frame(width: 18, height: 18)
                }
                Text(name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220)
                Text(Int64(file.size), format: .byteCount(style: .file)).foregroundStyle(.secondary).font(.caption)
            }.padding(.vertical, 2)
        }
        .buttonStyle(.bordered).disabled(opener.isBusy(file, message))
        .help(canShow ? "Preview \(name). Control-click to save." : "Save \(name)")
        .contextMenu { FileMenu(file: file, message: message, opener: opener) }
    }
}

struct FileMenu: View {
    let file: Attachment
    let message: Message
    let opener: FileOpener

    var body: some View {
        if Preview.canShow(Preview.safeName(file.filename)) { Button("Preview", systemImage: "eye") { Task { await opener.open(file, of: message) } } }
        Button("Save As…", systemImage: "square.and.arrow.down") { Task { await opener.save([file], of: message) } }
    }
}

/// Lays views out in rows, as many as fit in each.
struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let points = arrange(subviews, width: width)
        let bottom = zip(points, subviews).map { $0.y + $1.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: width.isFinite ? width : 0, height: bottom)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (point, view) in zip(arrange(subviews, width: bounds.width), subviews) {
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [CGPoint] {
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { (x, y, row) = (0, y + row + spacing, 0) }
            defer { x += size.width + spacing; row = max(row, size.height) }
            return CGPoint(x: x, y: y)
        }
    }
}
