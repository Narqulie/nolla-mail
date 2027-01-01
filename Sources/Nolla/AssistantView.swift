import NollaCore
import SwiftUI

struct AssistantView: View {
    let window: WindowModel
    @Bindable var model: AssistantModel
    @FocusState private var writing: Bool
    @State private var sent = Date.distantPast

    var body: some View {
        VStack(spacing: 0) {
            if !model.turns.isEmpty { conversation } else if model.busy { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) } else { welcome }
        }
        .washed()
        .safeAreaBar(edge: .top) { header }
        .safeAreaBar(edge: .bottom) { composer }
        .onChange(of: model.focusRequested, initial: true) { if model.focusRequested { model.focusRequested = false; writing = Platform.takesCursor } }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text("Assistant").font(Style.title(15))
                if window.app.accounts.count > 1 { scope.font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            Menu("Chats", systemImage: "clock.arrow.circlepath") {
                if model.history.isEmpty { Text("No Earlier Chats") }
                earlier(model.open)
                if !model.history.isEmpty {
                    Divider()
                    Menu("Delete Chat") { earlier(model.delete) }
                }
            }
            .menuIndicator(.hidden).fixedSize().help("Earlier chats")
            Button("New Chat", systemImage: "plus.bubble") { model.startNew() }.help("New chat").disabled(model.turns.isEmpty)
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless).padding(.horizontal, 14).padding(.vertical, 8)
        .task(id: "\(model.busy) \(window.accountId ?? "")") { await model.loadHistory() }
    }

    /// Which accounts the next question goes to.
    @ViewBuilder private var scope: some View {
        if let account = window.accountId { Text(model.email(of: account)) } else {
            Menu {
                Picker("Ask About", selection: $model.chosen) {
                    Text("All Accounts").tag(String?.none)
                    ForEach(window.app.accounts) { Text($0.account.email).tag(String?.some($0.id)) }
                }.pickerStyle(.inline)
            } label: { Text(model.chosen.map(model.email) ?? "All Accounts") }
                .labelStyle(.titleOnly).fixedSize().help("The accounts the assistant looks at")
        }
    }

    private func earlier(_ action: @escaping (AssistantModel.Earlier) -> Void) -> some View {
        ForEach(model.history.prefix(30)) { chat in
            Button { action(chat) } label: {
                Text(title(of: chat.newest))
                if window.app.accounts.count > 1 { Text(chat.chats.count > 1 ? "\(chat.chats.count) mailboxes" : model.email(of: chat.chats[0].account)) }
            }
        }
    }

    private func title(of chat: ChatSummary) -> String {
        chat.name ?? chat.date?.formatted(date: .abbreviated, time: .shortened) ?? "Chat"
    }

    private var suggestions: [String] {
        window.openThread == nil
            ? ["What needs my attention today?", "Which newsletters could I unsubscribe from?", "Archive read mail older than a month"]
            : ["Summarize this conversation", "Draft a reply to this", "Make a rule for mail like this"]
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "sparkles").font(.system(size: 34)).foregroundStyle(.tint).accessibilityHidden(true)
            Text("Ask about your mail, or say what to do with it.").foregroundStyle(.secondary).multilineTextAlignment(.center)
            VStack(spacing: 8) {
                ForEach(suggestions, id: \.self) { text in
                    Button { model.ask(text, only: window.openThread?.id.accountId) } label: { Text(text).frame(maxWidth: .infinity) }.buttonStyle(.bordered).controlSize(.large)
                }
            }
            Spacer()
        }
        .padding(20).frame(maxWidth: .infinity)
    }

    private var conversation: some View {
        let last = model.turns.last?.id
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(model.turns) { turn in
                    Text(turn.text).textSelection(.enabled).padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.tint.opacity(0.18), in: .rect(cornerRadius: 16))
                        .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 40)
                    Group {
                        if turn.isShared { SharedAnswer(turn: turn, model: model, working: turn.id == last && model.busy) } else if let ask = turn.asks.first { answer(ask, isLast: turn.id == last) }
                    }
                    .environment(\.openURL, OpenURLAction { url in open(url, from: turn.lead) })
                }
            }
            .padding(14)
        }
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.top, for: .alignment)
    }

    private func open(_ url: URL, from account: String) -> OpenURLAction.Result {
        switch url.scheme?.lowercased() {
        case "https", "http", "tel": return .systemAction
        case "mailto":
            window.app.openComposer(ComposeRequest(accountId: account, mailto: url))
            return .handled
        default: return .discarded
        }
    }

    /// The answer of one mailbox.
    private func answer(_ ask: AssistantModel.Turn.Ask, isLast: Bool) -> some View {
        // The words that send a question on to all mailboxes are not for the user.
        let undecided = ask.chat.questions.indices.contains(ask.number) && ask.chat.questions[ask.number].mark?.role == .first && SharedChat.isUndecided(ask.text)
        let replies = undecided && ask.replies.allSatisfy(\.tools.isEmpty) ? [] : ask.replies
        let mentioned = model.mentioned(in: ask.chat)
        return VStack(alignment: .leading, spacing: 10) {
            if window.app.accounts.count > 1 { MailboxName(email: model.email(of: ask.chat.accountId)) }
            ForEach(replies) { ChatRow(message: $0, mentioned: mentioned, model: ask.chat, chats: model.chats) }
            if isLast, model.busy, ask.problem == nil, !replies.contains(where: { $0.parts.contains(.thinking) }) { Waiting(text: "Working") }
            if !(isLast && model.busy), replies.allSatisfy(\.parts.isEmpty), ask.problem == nil, ask.chat.problem == nil { Text("Stopped before there was an answer.").foregroundStyle(.secondary) }
            if let problem = ask.problem ?? (isLast ? ask.chat.problem : nil) { Text(problem).font(.callout).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let problem = model.problem ?? (model.turns.isEmpty ? model.chats.values.first?.problem : nil) { Text(problem).font(.callout).foregroundStyle(.red).lineLimit(4) }
            HStack(spacing: 8) {
                TextField(model.scope.count > 1 ? "Ask about all accounts" : "Ask the assistant", text: $model.draft, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...8).focused($writing).onSubmit { model.ask(model.draft) }
                    // As tall as the button beside it.
                    #if os(iOS)
                    .padding(.horizontal, 16).padding(.vertical, 14)
                    #else
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    #endif
                    .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 25))
                // One button for both, so that it keeps its size and place.
                Button {
                    guard model.busy else {
                        sent = .now
                        return model.ask(model.draft)
                    }
                    // The second click of a double-click on Send.
                    if sent.timeIntervalSinceNow < -0.5 { model.stop() }
                } label: {
                    Label(model.busy ? "Stop" : "Send", systemImage: model.busy ? "stop.fill" : "arrow.up").frame(width: 20, height: 20)
                }
                .buttonStyle(.glassProminent).filledTint().controlSize(.large).help(model.busy ? "Stop" : "Send (Return)")
                .disabled(!model.busy && model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .labelStyle(.iconOnly).buttonBorderShape(.circle)
        }
        .padding(12)
    }
}

private struct ChatRow: View {
    let message: ChatMessage
    let mentioned: [String: MentionedMail]
    let model: AssistantChat
    let chats: [String: AssistantChat]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(message.parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .text(let text): ReplyText(text: text, mentioned: mentioned, model: model, chats: chats)
                case .tool(let call): ToolView(call: call, message: message, model: model)
                case .thinking: Waiting(text: "Thinking")
                case .image: EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What the assistant wrote, with cards for the mail it points at.
struct ReplyText: View {
    let text: String
    let mentioned: [String: MentionedMail]
    let model: AssistantChat
    /// By account, for mail in another mailbox.
    let chats: [String: AssistantChat]

    var body: some View {
        ForEach(Array(ChatText.pieces(text, mentioned: mentioned).enumerated()), id: \.offset) { _, piece in
            switch piece {
            case .markdown(let text): MarkdownView(text: text)
            case .mail(let mail): MailCard(mail: mail, model: mail.accountId.flatMap { chats[$0] } ?? model)
            }
        }
    }
}

/// Markdown from the assistant. Pictures are never loaded, since their address could carry mail content out.
struct MarkdownView: View {
    let text: String
    @Environment(\.openURL) private var openURL
    @State private var doubt: LinkDoubt?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(ChatText.blocks(text).enumerated()), id: \.offset) { _, block in view(block) }
        }
        .textSelection(.enabled)
        .modifier(LinkQuestion(doubt: $doubt))
    }

    /// An answer can repeat a link from mail, so a link whose text names another site is asked about here too.
    private func words(_ text: String) -> some View {
        let shown = Self.inline(text)
        return Text(shown).environment(\.openURL, OpenURLAction { url in
            doubt = Self.links(in: shown).lazy.filter { $0.url == url }.compactMap { LinkDoubt(url, text: $0.text) }.first
            if doubt == nil { openURL(url) }
            return .handled
        })
    }

    @ViewBuilder private func view(_ block: ChatText.Block) -> some View {
        switch block {
        case .heading(let text): words(text).font(Style.title(15)).padding(.top, 4).accessibilityAddTraits(.isHeader)
        case .paragraph(let text): words(text)
        case .item(let marker, let depth, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker).foregroundStyle(.secondary).monospacedDigit()
                words(text)
            }.padding(.leading, CGFloat(depth) * 14)
        case .quote(let text): words(text).foregroundStyle(.secondary).padding(.leading, 10).overlay(alignment: .leading) { Capsule().fill(.quaternary).frame(width: 3) }
        case .code(let text):
            ScrollView(.horizontal) { Text(text).font(.callout.monospaced()).padding(10) }.background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
        case .table(let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 5) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow { ForEach(Array(row.enumerated()), id: \.offset) { _, cell in words(cell).fontWeight(index == 0 ? .semibold : .regular) } }
                    }
                }
            }
        case .rule: Divider()
        }
    }

    /// Nothing else here shows the address of a link, so one whose text does not name its site gets the site after it.
    static func inline(_ text: String) -> AttributedString {
        guard let read = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return AttributedString(text) }
        var shown = AttributedString()
        for run in read.runs {
            shown.append(read[run.range])
            guard let site = run.link?.host(percentEncoded: false), !String(read[run.range].characters).localizedCaseInsensitiveContains(site) else { continue }
            var place = AttributedString(" (\(site))")
            place.foregroundColor = .secondary
            shown.append(place)
        }
        return shown
    }

    /// The links of a text, each with what it says.
    static func links(in text: AttributedString) -> [(url: URL, text: String)] {
        text.runs.compactMap { run in run.link.map { ($0, String(text[run.range].characters)) } }
    }
}

/// An email the assistant points at.
private struct MailCard: View {
    let mail: MentionedMail
    let model: AssistantChat

    var body: some View {
        let done = model.archived.contains(mail.threadId)
        HStack(spacing: 8) {
            Button { model.open(mail) } label: {
                VStack(alignment: .leading, spacing: 1) {
                    if let from = mail.from { Text(Address(from).display).font(.callout.weight(.semibold)).lineLimit(1) }
                    Text(mail.subject ?? "Open conversation").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            }.buttonStyle(.plain).help("Open this conversation")
            if done { Image(systemName: "checkmark").foregroundStyle(.secondary).accessibilityLabel("Archived") } else {
                Button("Archive", systemImage: "archivebox") { model.archive(mail) }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Archive")
            }
        }
        .padding(10).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12)).opacity(done ? 0.6 : 1)
    }
}

/// One step of the assistant's work: a quiet line, the mail it found, or something to approve.
struct ToolView: View {
    let call: ToolCall
    let message: ChatMessage
    let model: AssistantChat

    private static let names: [String: (String, String)] = [
        "searchInbox": ("Searching mail", "Searched mail"), "readEmail": ("Reading an email", "Read an email"), "readAttachment": ("Reading a file", "Read a file"),
        "manageInbox": ("Updating the mailbox", "Updated the mailbox"), "bulkManageInbox": ("Counting matching mail", "Counted matching mail"),
        "sendEmail": ("Preparing an email", "Prepared an email"), "replyEmail": ("Preparing a reply", "Prepared a reply"), "forwardEmail": ("Preparing a forward", "Prepared a forward"),
        "createRule": ("Making a rule", "Made the rule"), "updateRule": ("Changing a rule", "Changed the rule"), "deleteRule": ("Preparing to delete a rule", "Deleted the rule"),
        "updateLearnedPatterns": ("Teaching a rule", "Taught the rule"), "getUserRulesAndSettings": ("Reading your rules", "Read your rules"),
        "getRuleExecutionForMessage": ("Checking what the rules did", "Checked what the rules did"), "testRulesOnEmail": ("Testing the rules", "Tested the rules"),
        "manageSplitInbox": ("Updating tabs", "Updated tabs"), "controlMailScreen": ("Showing mail", "Showed mail in the window"),
        "saveMemory": ("Remembering", "Remembered"), "searchMemories": ("Looking at what it remembers", "Looked at what it remembers"),
        "getCalendarEvents": ("Reading your calendar", "Read your calendar"), "updateAssistantSettings": ("Changing settings", "Changed settings"),
        "updatePersonalInstructions": ("Changing your instructions", "Changed your instructions"), "getAccountOverview": ("Looking at the account", "Looked at the account"),
    ]

    var body: some View {
        if call.isHidden { EmptyView() } else if let problem = call.problem {
            line(problem, "exclamationmark.triangle")
        } else if !call.running, let action = call.pendingAction {
            PendingCard(call: call, action: action, message: message, model: model)
        } else if call.name == "searchInbox", !call.output["messages"].array.isEmpty {
            DisclosureGroup {
                VStack(spacing: 6) {
                    ForEach(Array(call.output["messages"].array.enumerated()), id: \.offset) { _, found in
                        if let id = found["threadId"].string {
                            MailCard(mail: MentionedMail(threadId: id, from: found["from"].string, subject: found["subject"].string, date: found["date"].string), model: model)
                        }
                    }
                }.padding(.top, 6)
            } label: { line(title, "magnifyingglass") }
        } else { line(title, call.running ? "ellipsis" : "checkmark") }
    }

    private var title: String {
        let name = Self.names[call.name] ?? ("Working", "Done: " + call.name.replacing(/([a-z])([A-Z])/) { "\($0.1) \($0.2)" }.lowercased())
        let text = call.running ? name.0 : name.1
        let subject: String? = switch call.name {
        case "searchInbox": call.output["queryUsed"].string ?? call.input["query"].string
        case "createRule": call.input["name"].string
        case "updateRule", "deleteRule", "updateLearnedPatterns": call.input["ruleName"].string
        case "manageSplitInbox": call.output["split"]["name"].string ?? call.input["name"].string
        case "readEmail": call.output["subject"].string
        case "manageInbox": Self.changes[call.input["action"].string ?? ""].map { change in
            let count = call.output["successCount"].int ?? call.output["sendersCount"].int ?? call.input["threadIds"].array.count
            return "\(change), \(count)"
        }
        default: nil
        }
        return subject.map { "\(text): \($0)" } ?? text
    }

    static let changes = ["archive_threads": "archived", "trash_threads": "moved to trash", "label_threads": "labelled", "remove_label_threads": "label removed",
                          "mark_read_threads": "marked as read", "bulk_archive_senders": "senders archived", "unsubscribe_senders": "senders unsubscribed"]

    private func line(_ text: String, _ icon: String) -> some View {
        Label(text, systemImage: icon).font(.callout).foregroundStyle(.secondary).lineLimit(3)
    }
}

/// Something the assistant prepared. Nothing happens before the user says so, and the card shows all of what would.
private struct PendingCard: View {
    let call: ToolCall
    let action: String
    let message: ChatMessage
    let model: AssistantChat
    @State private var text = ""
    @State private var job: CleanupJob?

    private var output: JSON { call.output }
    private var plan: JSON { output["pendingAction"] }
    private var result: JSON? { model.confirmed[call.id] ?? (call.isConfirmed ? output : nil) }
    private var isMail: Bool { ToolCall.isMail(action) }
    private var original: String { plan["content"].string ?? plan["messageHtml"].string.map(HTML.plainText) ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.headline)
            ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                let (name, value) = fact
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(name).foregroundStyle(.secondary)
                    Text(value).textSelection(.enabled)
                }.font(.callout)
            }
            if isMail {
                if result == nil, !model.dismissed.contains(call.id) {
                    // The hidden copy sets the height, so no line of a message is out of sight when it is sent.
                    Text(text + "\n").font(.body).padding(.horizontal, 5).frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading).hidden()
                        .overlay { TextEditor(text: $text).font(.body).scrollContentBackground(.hidden).scrollDisabled(true) }.padding(6)
                        .background(.background.opacity(0.6), in: .rect(cornerRadius: 10)).accessibilityLabel("Message")
                } else { Text(text).textSelection(.enabled) }
            }
            footer
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 14))
        .onAppear { if text.isEmpty { text = original } }
        .task { if action == "reply_email", result == nil { await model.findReplyRecipient(for: call) } }
        .task(id: jobId) {
            guard let jobId else { return }
            while !Task.isCancelled {
                if let found = await model.cleanup(jobId) { job = found }
                if let job, job.status != "RUNNING" { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var jobId: String? { result?["confirmationResult"]["jobId"].string }

    @ViewBuilder private var footer: some View {
        if model.edited.contains(call.id) {
            Text("Continued in its own window.").font(.callout).foregroundStyle(.secondary)
        } else if model.dismissed.contains(call.id) || call.isCancelled {
            Text("Cancelled. Nothing was changed.").font(.callout).foregroundStyle(.secondary)
        } else if result != nil {
            if let job {
                HStack {
                    if job.status == "RUNNING" { ProgressView().controlSize(.small) }
                    Text("\(job.actedCount) done" + (job.failedCount > 0 ? ", \(job.failedCount) failed" : "") + (job.error.map { ". \($0)" } ?? "")).foregroundStyle(.secondary)
                }.font(.callout)
            } else if jobId != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Waiting for word from the server").foregroundStyle(.secondary)
                }.font(.callout)
            } else { Label(isMail ? "Sent" : "Done", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary) }
        } else {
            HStack {
                if Platform.sendsFromCards || !isMail || !call.dynamic {
                    Button(verb) { model.confirm(call, in: message, text: text, changed: isMail && text != original) }
                        .buttonStyle(.borderedProminent).filledTint(isDestructive ? Color(red: 0.78, green: 0.16, blue: 0.16) : nil)
                        // The server saves the reply when it ends, and only then takes a confirmation.
                        .disabled(model.busy || model.confirming.contains(call.id) || (isMail && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && action != "forward_email")
                                  || (action == "reply_email" && model.replyRecipients[call.id] == nil))
                }
                if isMail { Button("Open in Editor") { Task { await model.edit(call, text: text) } }.disabled(model.confirming.contains(call.id)) }
                Button("Cancel") { model.dismiss(call) }.disabled(model.confirming.contains(call.id))
                if model.confirming.contains(call.id) { ProgressView().controlSize(.small) }
            }
        }
    }

    private var isDestructive: Bool { ["trash_threads", "delete_drafts", "delete_rule", "delete_split"].contains(action) || plan["action"].string == "trash_threads" }

    private var title: String {
        let count = plan["threadIds"].array.count
        return switch action {
        case "send_email": "New message"
        case "reply_email": "Reply"
        case "forward_email": "Forward"
        case "trash_threads": "Move \(count) \(count == 1 ? "conversation" : "conversations") to the trash?"
        case "delete_drafts": "Delete \(count) \(count == 1 ? "draft" : "drafts")?"
        case "create_rule": "Make the rule “\(call.input["name"].string ?? "")”?"
        case "delete_rule": "Delete the rule “\(output["ruleName"].string ?? "")”?"
        case "delete_split": "Delete the tab “\(output["pendingDelete"]["name"].string ?? "")”?"
        case "save_memory": "Remember this?"
        case "bulk_inbox_action": cleanupTitle
        default: "The assistant asks for your approval"
        }
    }

    private var cleanupTitle: String {
        let estimate = output["estimate"], count = estimate["threadCount"].int
        let about = estimate["isLowerBound"].isTrue ? "at least " : estimate["isApproximate"].isTrue ? "about " : ""
        let amount = count.map { "\(about)\($0) conversations" } ?? "all matching mail"
        return switch plan["action"].string {
        case "archive_threads": "Archive \(amount)?"
        case "trash_threads": "Move \(amount) to the trash?"
        case "mark_read_threads": "Mark \(amount) as read?"
        case "label_threads": "Label \(amount) as \(plan["labelName"].string ?? "")?"
        default: "Change \(amount)?"
        }
    }

    private var verb: String {
        switch action {
        case "send_email", "reply_email", "forward_email": "Send"
        case "trash_threads": "Move to Trash"
        case "delete_drafts", "delete_rule", "delete_split": "Delete"
        case "create_rule": "Make Rule"
        case "save_memory": "Remember"
        case "bulk_inbox_action": ["archive_threads": "Archive", "trash_threads": "Move to Trash", "mark_read_threads": "Mark as Read", "label_threads": "Label"][plan["action"].string ?? ""] ?? "Go Ahead"
        default: "Go Ahead"
        }
    }

    /// Everything the action would use, so nothing is agreed to unseen.
    private var facts: [(String, String)] {
        var all: [(String, String?)] = []
        switch action {
        case "send_email", "forward_email": all = [("From", plan["from"].string), ("To", plan["to"].string), ("Cc", plan["cc"].string), ("Bcc", plan["bcc"].string), ("Subject", plan["subject"].string ?? output["reference"]["subject"].string)]
        case "reply_email":
            let sender = output["reference"]["from"].string, to = model.replyRecipients[call.id]
            all = [("To", to ?? (model.lookupsFailed.contains(call.id) ? "The address could not be looked up. Open the reply in the editor to check it." : "Looking up the address")), ("Subject", output["reference"]["subject"].string)]
            if let to, let sender, !Address.list(to).contains(where: { Address($0).email.lowercased() == Address(sender).email.lowercased() }) {
                all.insert(("Note", "This does not go to the sender, \(sender)."), at: 1)
            }
        case "trash_threads", "delete_drafts":
            let known = model.mentioned
            all = plan["threadIds"].strings.prefix(8).enumerated().map { ("\($0 + 1).", known[$1]?.subject ?? "A conversation not shown here") }
            if plan["threadIds"].array.count > 8 { all.append(("and", "\(plan["threadIds"].array.count - 8) more")) }
        case "create_rule":
            let when = call.input["condition"]
            all = [("When", when["aiInstructions"].string), ("From", when["static"]["from"].string), ("To", when["static"]["to"].string), ("Subject", when["static"]["subject"].string),
                   ("Then", call.input["actions"].array.map(describe).joined(separator: "; "))]
            all += output["riskMessages"].strings.map { ("Note", $0) }
        case "save_memory": all = [("", output["content"].string), ("Why", output["reason"].string)]
        case "bulk_inbox_action":
            let search = plan["search"]
            all = [("Search", search["query"].string), ("From", search["fromEmail"].string), ("Folder", search["folderName"].string), ("Only if", plan["instruction"].string)]
            all += output["samples"].array.prefix(4).map { ("Such as", [$0["from"].string.map { Address($0).display }, $0["subject"].string].compactMap { $0 }.joined(separator: ": ")) }
        default: break
        }
        return all.compactMap { name, value in value.map { (name, $0) } }
    }

    private func describe(_ action: JSON) -> String {
        let fields = action["fields"], kind = (action["type"].string ?? "").lowercased().replacingOccurrences(of: "_", with: " ")
        let details = ["label", "to", "cc", "bcc", "subject", "content", "webhookUrl", "folderName"].compactMap { fields[$0].string ?? fields[$0]["name"].string }
        return details.isEmpty ? kind : "\(kind): \(details.joined(separator: ", "))"
    }
}
