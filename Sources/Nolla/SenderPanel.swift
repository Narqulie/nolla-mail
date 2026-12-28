import NollaCore
import SwiftUI

/// Who a message is from: what this Mac knows, and what the server finds on the web when asked.
struct SenderPanel: View {
    let message: Message
    let model: WindowModel
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var count = 0
    @State private var latest: [Message] = []
    @State private var profile: SenderProfile?
    @State private var looking = false

    private var sender: Address { Address(message.sender) }

    private static let reasons = [
        "personal_email": "Inbox Zero does not look up personal addresses.",
        "search_unavailable": "Your server's AI cannot search the web. Profiles need an OpenAI, Google or OpenRouter key in Inbox Zero.",
        "not_found": "No public profile was found with confidence.", "research_in_progress": "The profile is being looked up. Try again in a moment.",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Avatar(address: sender)
                VStack(alignment: .leading) {
                    Text(sender.display).font(.headline)
                    Text(sender.email).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            if let context = profile?.context { found(context) } else if let profile {
                Text(Self.reasons[profile.reason ?? ""] ?? "The lookup did not work. Try again later.").font(.callout).foregroundStyle(.secondary)
            } else {
                Button(looking ? "Looking on the Web" : "Look Up on the Web", systemImage: "globe") { Task { await lookUp() } }.disabled(looking)
                    .help("Your server's AI searches public pages for this name and address")
            }
            Divider()
            Text(count == 1 ? "1 conversation" : "\(count) conversations").font(.callout.weight(.semibold))
            ForEach(latest) { mail in
                Button { dismiss(); model.reveal([ThreadID(accountId: mail.accountId, threadId: mail.threadId)]) } label: {
                    HStack {
                        Text(mail.subject.isEmpty ? "(no subject)" : mail.subject).lineLimit(1)
                        Spacer(minLength: 12)
                        Text(mail.date, format: .dateTime.day().month()).foregroundStyle(.secondary)
                    }.font(.callout).contentShape(.rect)
                }.buttonStyle(.plain)
            }
            Button("Show All Their Mail") { dismiss(); model.searchText = "from:\(sender.email)" }.linkButton()
        }
        .fixedSize(horizontal: false, vertical: true).padding(16).panel(width: 330)
        .task {
            guard let history = try? await app.service?.database.history(with: sender.email, account: message.accountId) else { return }
            (count, latest) = history
        }
    }

    private func found(_ context: SenderProfile.Context) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let role = context.role { Text(role).fontWeight(.medium) }
            if let company = context.company {
                Text(company.name).fontWeight(.medium)
                if let text = company.description { Text(text).font(.callout).foregroundStyle(.secondary) }
                Text([company.industry, company.employeeCount.map { "\($0) employees" }, company.funding].compactMap { $0 }.joined(separator: " · "))
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Text(context.confidence == "low" ? "Uncertain match." : "Sources:").foregroundStyle(.secondary)
                ForEach(context.sources.compactMap(URL.init(string:)).filter { ["https", "http"].contains($0.scheme) }, id: \.self) { Link($0.host() ?? "Page", destination: $0) }
            }.font(.caption).lineLimit(1)
        }
    }

    private func lookUp() async {
        looking = true
        defer { looking = false }
        do { profile = try await app.service?.profile(of: message) } catch { app.show(error) }
    }
}

/// Why Inbox Zero's rules acted on a message.
struct RulePanel: View {
    let runs: [RuleRun]
    let ask: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(runs) { run in
                VStack(alignment: .leading, spacing: 6) {
                    Text(run.rule?.name ?? "").font(.headline)
                    if let reason = run.reason, !reason.isEmpty { Text(reason).textSelection(.enabled) }
                    let actions = run.actionItems.map { action in
                        action.type.lowercased().replacingOccurrences(of: "_", with: " ") + (action.label.map { ": \($0)" } ?? "")
                    }
                    if !actions.isEmpty {
                        Text((run.status == "APPLIED" ? "Did: " : "Would do: ") + actions.joined(separator: ", ")).font(.callout).foregroundStyle(.secondary)
                    }
                    Button("Change This with the Assistant", systemImage: "sparkles") {
                        ask("The rule “\(run.rule?.name ?? "")” handled the selected email. Explain why, and help me change it.")
                    }.linkButton()
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true).padding(16).panel(width: 330)
    }
}
