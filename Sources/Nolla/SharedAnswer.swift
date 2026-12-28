import NollaCore
import SwiftUI

/// The one answer to a question that went to several mailboxes, with what each of them did.
struct SharedAnswer: View {
    let turn: AssistantModel.Turn
    let model: AssistantModel
    let working: Bool

    private struct Step: Identifiable {
        let chat: AssistantChat, message: ChatMessage, call: ToolCall
        var id: String { "\(chat.accountId) \(call.id)" }
    }

    /// Tools that only look. Everything else is told, with the mailbox it happened in.
    private static let looks: Set = ["searchInbox", "readEmail", "readAttachment", "getUserRulesAndSettings", "getRuleExecutionForMessage", "testRulesOnEmail",
                                     "searchMemories", "getCalendarEvents", "getAccountOverview", "controlMailScreen"]

    var body: some View {
        let steps = steps, cards = steps.filter { $0.call.pendingAction != nil }
        VStack(alignment: .leading, spacing: 10) {
            if working, turn.answer == nil { progress }
            text
            // Which cards repeat each other is known before the answer is written, and nothing can be sent sooner.
            if !working || turn.merge != nil {
                ForEach(steps.filter { $0.call.pendingAction == nil && !Self.looks.contains($0.call.name) && !$0.call.isHidden }) { row($0) }
                ForEach(cards.filter { !turn.repeats.contains($0.id) }) { row($0) }
                ForEach(turn.asks.filter { ask in cards.contains { $0.chat === ask.chat && turn.repeats.contains($0.id) } }) { ask in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(cards.filter { $0.chat === ask.chat && turn.repeats.contains($0.id) }) { row($0) }
                        }.padding(.top, 6)
                    } label: { Text("Also prepared in \(model.email(of: ask.chat.accountId))").font(.callout).foregroundStyle(.secondary) }
                }
            }
            if !working {
                ForEach(turn.asks) { ask in
                    if let problem = ask.trouble { Text("No answer from \(model.email(of: ask.chat.accountId)). \(problem)").font(.callout).foregroundStyle(.red) }
                }
                let looked = steps.filter { Self.looks.contains($0.call.name) && !$0.call.isHidden }
                if !looked.isEmpty {
                    DisclosureGroup { VStack(alignment: .leading, spacing: 10) { ForEach(looked) { row($0) } }.padding(.top, 6) }
                        label: { Text("Where it looked").font(.callout).foregroundStyle(.secondary) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var steps: [Step] {
        (turn.asks + [turn.merge].compactMap(\.self)).flatMap { ask in
            ask.replies.flatMap { message in message.tools.map { Step(chat: ask.chat, message: message, call: $0) } }
        }
    }

    @ViewBuilder private var progress: some View {
        if turn.merge != nil { Waiting(text: "Putting the answers together") } else {
            ForEach(turn.asks) { ask in
                let email = model.email(of: ask.chat.accountId)
                if ask.problem != nil { Label("No answer from \(email)", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary) } else if ask.chat.busy {
                    Waiting(text: "Looking in \(email)")
                } else { Label("Looked in \(email)", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary) }
            }
        }
    }

    @ViewBuilder private var text: some View {
        if let answer = turn.answer { reply(answer) } else if !working {
            let having = turn.asks.filter { $0.trouble == nil && SharedChat.verdict($0.text) == .answer }
            if turn.merge != nil {
                Text("The answers could not be put together, so here they are one by one.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(having) { ask in
                MailboxName(email: model.email(of: ask.chat.accountId))
                reply(ask)
            }
            if !turn.asks.contains(where: { $0.counts || $0.trouble != nil }) {
                Text(turn.asks.contains(where: \.text.isEmpty) ? "Stopped before there was an answer." : "None of your mailboxes has anything about this.").foregroundStyle(.secondary)
            }
        }
    }

    private func reply(_ ask: AssistantModel.Turn.Ask) -> some View {
        ReplyText(text: ask.text, mentioned: model.mentioned(in: ask.chat), model: ask.chat, chats: model.chats)
    }

    private func row(_ step: Step) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            MailboxName(email: model.email(of: step.chat.accountId))
            ToolView(call: step.call, message: step.message, model: step.chat)
        }
    }
}

struct MailboxName: View {
    let email: String
    var body: some View { Text(email).font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader) }
}

struct Waiting: View {
    let text: String
    var body: some View { HStack(spacing: 8) { ProgressView().controlSize(.small); Text(text).foregroundStyle(.secondary) } }
}
