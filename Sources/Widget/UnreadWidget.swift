import SwiftUI
import WidgetKit

@main
struct UnreadWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "unread", provider: Provider()) { UnreadView(mail: $0.mail) }
            .configurationDisplayName("Unread Mail")
            .description("How much is unread in your inbox, and the newest of it.")
            .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

nonisolated private struct Entry: TimelineEntry { var date = Date.now, mail: WidgetMail }

/// The app says when there is something new, so there is never more than one entry.
nonisolated private struct Provider: TimelineProvider {
    private static let example = WidgetMail(isSignedIn: true, unread: 3, items: [
        .init(id: "1", account: "", sender: "Aino Virtanen", subject: "Lunch on Thursday", date: .now), .init(id: "2", account: "", sender: "Ville Niemi", subject: "Firewood", date: .now - 3600),
        .init(id: "3", account: "", sender: "Library", subject: "Your loan is due", date: .now - 7200)])
    func placeholder(in context: Context) -> Entry { Entry(mail: Self.example) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(Entry(mail: context.isPreview ? Self.example : .load())) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) { completion(Timeline(entries: [Entry(mail: .load())], policy: .never)) }
}

private struct UnreadView: View {
    let mail: WidgetMail
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var mode

    private var colors: Scheme.Colors? { mail.scheme.colors(mode) }
    private var accent: Color { colors?.accent ?? .accentColor }

    var body: some View {
        content
            .containerBackground(for: .widget) {
                if let colors {
                    LinearGradient(colors: [colors.high.opacity(0.35), .clear, colors.low.opacity(0.25)], startPoint: .topLeading, endPoint: .bottomTrailing).background(colors.ground)
                } else { Rectangle().fill(.background) }
            }
            .widgetURL(family == .systemMedium || mail.items.isEmpty ? WidgetMail.inbox : mail.items[0].link)
    }

    @ViewBuilder private var content: some View {
        switch family {
        case .accessoryInline: Label(mail.isSignedIn ? "\(mail.unread) unread" : "Nolla", systemImage: "envelope")
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: -2) {
                    Image(systemName: "envelope.fill").font(.caption2)
                    number.font(.system(.title2, design: .rounded, weight: .bold))
                }
            }.accessibilityElement(children: .ignore).accessibilityLabel(label)
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 0) {
                Text(label).font(.headline).widgetAccentable()
                if let first = mail.items.first {
                    Text(first.sender).lineLimit(1).privacySensitive()
                    Text(first.subject).lineLimit(1).foregroundStyle(.secondary).privacySensitive()
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        case .systemMedium:
            HStack(alignment: .top, spacing: 16) {
                count.frame(width: 84, alignment: .leading)
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(mail.items.prefix(3)) { item in Link(destination: item.link) { row(item) } }
                    Spacer(minLength: 0)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        default:
            VStack(alignment: .leading, spacing: 4) {
                count
                Spacer(minLength: 0)
                if let first = mail.items.first { row(first) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var number: some View { Text(mail.isSignedIn ? "\(mail.unread)" : "–").minimumScaleFactor(0.5).lineLimit(1).contentTransition(.numericText()) }
    private var label: String { !mail.isSignedIn ? "Sign in to Nolla" : mail.unread == 0 ? "Nothing unread" : "\(mail.unread) unread" }

    private var count: some View {
        VStack(alignment: .leading, spacing: 0) {
            number.font(.system(size: 44, weight: .heavy, design: .rounded)).foregroundStyle(accent).widgetAccentable()
            Text(!mail.isSignedIn ? "Sign in" : mail.unread == 0 ? "Nothing unread" : "Unread").font(.caption).foregroundStyle(.secondary)
        }.accessibilityElement(children: .ignore).accessibilityLabel(label)
    }

    private func row(_ item: WidgetMail.Item) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.sender).font(.subheadline.weight(.semibold)).lineLimit(1)
                if family == .systemMedium {
                    Spacer(minLength: 4)
                    Group { if Calendar.current.isDateInToday(item.date) { Text(item.date, style: .time) } else { Text(item.date, format: .dateTime.day().month(.defaultDigits)) } }
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Text(item.subject.isEmpty ? "(no subject)" : item.subject).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }.privacySensitive()
    }
}
