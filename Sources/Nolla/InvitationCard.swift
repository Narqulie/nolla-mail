import NollaCore
import SwiftUI

/// A meeting invitation with its answers.
struct InvitationCard: View {
    let message: Message
    let file: Attachment
    @Environment(AppModel.self) private var app
    @State private var invitation: Invitation?
    @State private var answer: String?
    @State private var busy = false

    private static let key = "invitationAnswers"

    var body: some View {
        // Not a Group: with nothing in it, that would never start the task that fills it.
        VStack(spacing: 0) {
            if let invitation {
                VStack(alignment: .leading, spacing: 8) {
                    Label(invitation.title, systemImage: "calendar").font(.headline)
                    if let when = when(invitation) { Text(when) }
                    if let place = invitation.location, !place.isEmpty { Text(place).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled) }
                    if let link = invitation.conferenceUrl.flatMap(URL.init(string:)), ["https", "http"].contains(link.scheme) {
                        Link("Join: \(link.host() ?? "")", destination: link)
                    }
                    HStack {
                        ForEach([(Invitation.Response.accepted, "Yes"), (.tentative, "Maybe"), (.declined, "No")], id: \.0) { response, title in
                            Button(title, systemImage: answer == response.rawValue ? "checkmark" : "") { send(response, invitation) }
                                .labelStyle(answer == response.rawValue ? AnyLabelStyle(.titleAndIcon) : AnyLabelStyle(.titleOnly))
                        }
                        if busy { ProgressView().controlSize(.small) }
                        Text(answer == nil ? "Your answer is mailed to \(invitation.organizer)." : "Answered. You can change it.")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    .disabled(busy)
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
            }
        }
        .task {
            answer = (UserDefaults.standard.dictionary(forKey: Self.key) as? [String: String])?[message.id]
            invitation = try? await app.service?.invitation(in: message)
            if answer == nil { answer = invitation?.response }
        }
    }

    private func when(_ invitation: Invitation) -> String? {
        guard let start = Invitation.date(invitation.start) else { return nil }
        let repeats = invitation.recurring ? ", repeats" : ""
        if invitation.allDay { return start.formatted(date: .complete, time: .omitted) + repeats }
        guard let end = Invitation.date(invitation.end), end > start else { return start.formatted(date: .complete, time: .shortened) + repeats }
        let sameDay = Calendar.current.isDate(start, inSameDayAs: end)
        return start.formatted(date: .complete, time: .shortened) + " – " + end.formatted(date: sameDay ? .omitted : .complete, time: .shortened) + repeats
    }

    private func send(_ response: Invitation.Response, _ invitation: Invitation) {
        guard let service = app.service, let email = app.accounts.first(where: { $0.id == message.accountId })?.account.email else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await service.answer(response, to: invitation, file: file, in: message, as: email)
                answer = response.rawValue
                var all = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: String] ?? [:]
                all[message.id] = response.rawValue
                UserDefaults.standard.set(all, forKey: Self.key)
                app.show(Toast(text: "Answer sent to \(invitation.organizer)"))
            } catch { app.show(error) }
        }
    }
}

private struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView
    init(_ style: some LabelStyle) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}
