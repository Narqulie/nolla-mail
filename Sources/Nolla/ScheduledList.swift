import NollaCore
import SwiftUI

/// Messages waiting on the server for their time.
struct ScheduledList: View {
    let model: WindowModel
    @Environment(AppModel.self) private var app
    @State private var items: [Item]?
    @State private var problem: String?

    private struct Item: Identifiable { var account: String; var mail: ScheduledMail; var id: String { mail.id } }

    var body: some View {
        List(items ?? []) { item in row(item).washedRow() }
            .listStyle(.inset)
            .overlay {
                if let problem, items == nil {
                    ContentUnavailableView("Send Later Is Not Available", systemImage: "wifi.slash", description: Text(problem))
                } else if items == nil { ProgressView() } else if items?.isEmpty == true {
                    ContentUnavailableView {
                        Label { Text("Nothing to Send Later") } icon: { Symbol(name: Symbol.sendLater) }
                    } description: { Text("Choose a time from the clock in a new message.") }
                }
            }
            .task(id: model.accountId) {
                while !Task.isCancelled {
                    await load()
                    try? await Task.sleep(for: .seconds(30))
                }
            }
    }

    private func row(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(item.mail.to ?? "No recipient").fontWeight(.semibold).lineLimit(1)
                Spacer()
                if let date = item.mail.date { Text(date, format: .dateTime.weekday().day().month().hour().minute()).font(.caption).foregroundStyle(.secondary) }
            }
            Text(item.mail.subject.flatMap { $0.isEmpty ? nil : $0 } ?? "(no subject)").lineLimit(1)
            if let error = item.mail.error { Text(error).font(.callout).foregroundStyle(item.mail.failed ? .red : .secondary).lineLimit(3) }
            HStack {
                if item.mail.canRetry { Button("Send Now") { act(item) { try await $0.retryScheduled(item.id, account: item.account) } } }
                if item.mail.canCancel {
                    Button("Edit") {
                        act(item) { service in
                            try await service.cancelScheduled(item.id, account: item.account)
                            guard let draft = try await service.database.message(anyOf: item.mail.draftMessageIds ?? [], account: item.account) else {
                                throw MailError.server("Sending is cancelled. The message is in Drafts.")
                            }
                            var request = ComposeRequest(kind: .draft, message: draft)
                            request.sendAt = item.mail.date
                            app.openComposer(request)
                            app.show(Toast(text: "Sending is stopped while you edit. Press Send to set the time again."), seconds: 12)
                        }
                    }
                    Button("Cancel Sending") { act(item) { try await $0.cancelScheduled(item.id, account: item.account) } }
                        .help("The message stays in Drafts")
                }
            }
            // Without a style of their own, one tap anywhere in the row presses all of them on an iPhone.
            .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.vertical, 5)
    }

    private func act(_ item: Item, _ work: @escaping (MailService) async throws -> Void) {
        guard let service = app.service else { return }
        Task {
            do { try await work(service) } catch { app.show(error) }
            await load()
        }
    }

    private func load() async {
        guard let service = app.service else { return }
        do {
            var all: [Item] = []
            for state in model.accounts { all += try await service.scheduledMail(account: state.id).map { Item(account: state.id, mail: $0) } }
            guard !Task.isCancelled else { return }
            items = all.sorted { $0.mail.sendAt < $1.mail.sendAt }
        } catch is CancellationError {} catch { problem = error.localizedDescription }
    }
}
