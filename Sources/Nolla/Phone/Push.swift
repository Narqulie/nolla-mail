import NollaCore
import UIKit
import UserNotifications
import os

/// The server wakes the app when a mailbox changes. It needs an Apple push key for that; without one, new mail comes
/// when the app is opened.
enum Push {
    private static var token: String?
    private static weak var service: MailService?

    static func connected(_ new: MailService) {
        service = new
        UIApplication.shared.registerForRemoteNotifications()
        register()
    }

    static func received(_ data: Data) {
        token = data.map { String(format: "%02x", $0) }.joined()
        register()
    }

    /// Repeated at every start, since the server forgets a device that Apple no longer knows.
    private static func register() {
        guard let token, let service else { return }
        Task {
            do { try await service.registerDevice(token) } catch { Logger(subsystem: "com.narqulie.nolla", category: "push").error("Not registered: \(error)") }
        }
    }

    static func leaving(_ service: MailService) async {
        // Whatever the server hears of this, Apple stops delivering: its pushes can carry the text of mail.
        UIApplication.shared.unregisterForRemoteNotifications()
        if let token { try? await service.unregisterDevice(token) }
        token = nil
        self.service = nil
    }

    /// The conversation or the code a notification is about, whether this app made it or the server.
    static func act(on info: [String: String]) {
        if let code = info["code"], !code.isEmpty { return Platform.copy(code) }
        var account = info["account"] ?? info["emailAccountId"], thread = info["thread"] ?? info["threadId"]
        if let parts = info["url"].flatMap(URLComponents.init(string:)), parts.path.hasPrefix("/thread/") {
            thread = String(parts.path.dropFirst("/thread/".count))
            account = parts.queryItems?.first { $0.name == "accountId" }?.value
        }
        if let account, let thread { AppModel.shared.open(ThreadID(accountId: account, threadId: thread)) }
    }
}

final class PhoneDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Two names for one thing: the app's own, and the one the server uses.
        center.setNotificationCategories(Set([AppModel.codeCategory, "OTP_CODE"].map {
            UNNotificationCategory(identifier: $0, actions: [UNNotificationAction(identifier: "copy", title: "Copy Code", options: .foreground)], intentIdentifiers: [])
        } + [AppModel.mailActions]))
        Preview.removeOldFiles()
        // A launch in the background shows no window, and the mail still has to be fetched.
        _ = AppModel.shared
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) { Push.received(token) }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        Logger(subsystem: "com.narqulie.nolla", category: "push").error("No push: \(error)")
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification info: [AnyHashable: Any],
                     fetchCompletionHandler done: @escaping (UIBackgroundFetchResult) -> Void) {
        guard let service = AppModel.shared.service else { return done(.noData) }
        let end = Date.now + 27
        Task {
            await service.catchUp(within: 25)
            // The server tells of some mail a little after Nolla does.
            await AppModel.shared.tidyNotifications()
            // The app sleeps again once iOS hears that it is done, so its notifications go out first.
            try? await Task.sleep(for: .milliseconds(500))
            // iOS gives half a minute in all. What is not sorted by then, the system shows.
            await withTaskGroup { group in
                group.addTask { await AppModel.shared.finishNotifying() }
                group.addTask { try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow))) }
                await group.next()
                group.cancelAll()
            }
            done(.newData)
        }
    }

    // Not the async form: that one tells UIKit it is done from a background thread, and UIKit then stops the app.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let text = Dictionary(uniqueKeysWithValues: info.compactMap { key, value in (key as? String).flatMap { key in (value as? String).map { (key, $0) } } })
        let action = response.actionIdentifier
        nonisolated(unsafe) let done = done
        Task { @MainActor in
            if !AppModel.shared.answer(action, sender: text["sender"]) { Push.act(on: text) }
            done()
        }
    }
}
