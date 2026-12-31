import AppIntents
import Foundation

/// Actions for Siri and Shortcuts. The Mac app has none: `swift build` does not write down what they are, and macOS reads that.
struct NewMessage: AppIntent {
    static let title: LocalizedStringResource = "New Message"
    static let description = IntentDescription("Opens a new message in Nolla. Nothing is sent until you press Send.")
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "To") var recipient: String?
    @Parameter(title: "Subject") var subject: String?
    @Parameter(title: "Text", inputOptions: String.IntentInputOptions(multiline: true)) var text: String?

    static var parameterSummary: some ParameterSummary { Summary("New message to \(\.$recipient)") { \.$subject; \.$text } }

    @MainActor func perform() async throws -> some IntentResult {
        guard AppModel.shared.signedIn else { throw SignedOut() }
        AppModel.shared.open(mailLink: Self.link(to: recipient, subject: subject, text: text))
        return .result()
    }

    /// The same way in as a mail link, which waits for a window and an account.
    static func link(to recipient: String?, subject: String?, text: String?) -> URL {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.queryItems = [("to", recipient), ("subject", subject), ("body", text)].compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
        return parts.url!
    }
}

struct SearchMail: AppIntent {
    static let title: LocalizedStringResource = "Search Mail"
    static let description = IntentDescription("Searches your mail in Nolla.")
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Text", requestValueDialog: "What do you want to find?") var text: String

    static var parameterSummary: some ParameterSummary { Summary("Search mail for \(\.$text)") }

    @MainActor func perform() async throws -> some IntentResult {
        guard AppModel.shared.signedIn else { throw SignedOut() }
        AppModel.shared.pendingSearch = text
        return .result()
    }
}

private struct SignedOut: Error, CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource { "Sign in to Nolla first." }
}

struct Shortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NewMessage(), phrases: ["New message in \(.applicationName)", "Write mail with \(.applicationName)", "Start a mail in \(.applicationName)"],
                    shortTitle: "New Message", systemImageName: "square.and.pencil")
        AppShortcut(intent: SearchMail(), phrases: ["Search mail in \(.applicationName)", "Find mail in \(.applicationName)", "Search \(.applicationName)"],
                    shortTitle: "Search Mail", systemImageName: "magnifyingglass")
    }
}
