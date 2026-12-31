import Foundation

/// What the widget shows. The app writes it down whenever unread mail changes, since the widget has no way to the mail itself.
nonisolated struct WidgetMail: Codable, Equatable {
    struct Item: Codable, Equatable, Identifiable {
        var id: String, account: String, sender: String, subject: String, date: Date
        /// Opens the conversation. Another app that uses such a link can only show the user their own mail.
        var link: URL {
            var parts = URLComponents(string: "nolla://thread")!
            parts.queryItems = [URLQueryItem(name: "account", value: account), URLQueryItem(name: "id", value: id)]
            return parts.url!
        }
    }

    static let inbox = URL(string: "nolla://inbox")!
    var isSignedIn = false
    /// Unread conversations in the inbox, and the newest of them.
    var unread = 0, items: [Item] = []
    var scheme = Scheme.standard

    private static var file: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.narqulie.nolla")?.appending(path: "widget.json")
    }
    static func load() -> WidgetMail { file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? WidgetMail() }
    func save() throws {
        guard let file = Self.file else { return }
        // Mail also comes while the iPhone is locked.
        try JSONEncoder().encode(self).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
