import NollaCore
import SwiftUI

@main
struct NollaPhoneApp: App {
    @UIApplicationDelegateAdaptor private var delegate: PhoneDelegate
    @State private var model = AppModel.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if model.signedIn { PhoneRoot() } else { SignInView() }
            }
            .modifier(Themed())
            .environment(model)
        }
        .onChange(of: phase) {
            switch phase {
            case .active:
                Task { await model.service?.checkForMail() }
                Task { await model.tidyNotifications() }
                model.refreshSettings()
            case .background:
                finish()
                // The colours can have changed.
                Platform.updateWidget()
            default: break
            }
        }
    }

    /// iOS stops the app soon after it leaves the screen, and may end it without a word. Text is written down at once,
    /// and what was sent or changed gets the time that is left.
    private func finish() {
        for message in model.composing { message.keep() }
        let messages = model.composing, service = model.service
        var task = UIBackgroundTaskIdentifier.invalid
        func end() {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask { end() }
        Task {
            for message in messages { try? await message.save() }
            await service?.catchUp(within: 20)
            end()
        }
    }
}
