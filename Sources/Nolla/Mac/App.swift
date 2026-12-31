import AppKit
import NollaCore
import SwiftUI
import UserNotifications

@main
struct NollaApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup(id: "mail") {
            Group {
                if model.signedIn { MailWindow() } else { SignInView() }
            }
            .modifier(Themed())
            .environment(model)
            .onAppear { model.showComposer = { openWindow(value: $0) } }
            // A mail link goes to the window that is there. Without this, SwiftUI opens another one for it.
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .defaultSize(width: 1240, height: 800)
        .windowResizability(.contentMinSize)
        .commands { MailCommands(model: model) }

        WindowGroup("New Message", id: "compose", for: ComposeRequest.self) { $request in
            if let request { ComposeWindow(request: request).modifier(Themed()).environment(model).onAppear { model.showComposer = { openWindow(value: $0) } } }
        }
        .defaultSize(width: 680, height: 620)
        .handlesExternalEvents(matching: [])
        .restorationBehavior(.disabled)

        Window("Keyboard Shortcuts", id: "shortcuts") { ShortcutsView() }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)
            .commandsRemoved()

        Settings { SettingsView().modifier(Themed()).environment(model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Notifications need an app bundle; `swift run` has none.
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
            UNUserNotificationCenter.current().setNotificationCategories([
                UNNotificationCategory(identifier: AppModel.codeCategory, actions: [UNNotificationAction(identifier: "copy", title: "Copy Code")],
                                       intentIdentifiers: []),
                AppModel.mailActions,
            ])
        }
        Preview.removeOldFiles()
        KeyMonitor.install()
        #if DEBUG
        if ProcessInfo.processInfo.environment["NOLLA_DARK"] != nil { NSApp.appearance = NSAppearance(named: .darkAqua) }
        #endif
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await AppModel.shared.service?.checkForMail() }
        AppModel.shared.refreshSettings()
    }

    /// A mail link in another app, when Nolla is the default mail app.
    func application(_ application: NSApplication, open urls: [URL]) { urls.forEach(AppModel.shared.open(mailLink:)) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        for message in AppModel.shared.composing { message.keep() }
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo, sender = info["sender"] as? String
        if await AppModel.shared.answer(response.actionIdentifier, sender: sender) { return }
        // A click on a code copies it, which is what it is wanted for.
        if let code = info["code"] as? String, !code.isEmpty { return await MainActor.run { Platform.copy(code) } }
        guard let account = info["account"] as? String, let thread = info["thread"] as? String else { return }
        await MainActor.run { AppModel.shared.open(ThreadID(accountId: account, threadId: thread)) }
    }
}

struct MailCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(WindowModel.self) private var window

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Message", systemImage: MailAction.compose.icon) { model.openComposer(ComposeRequest(accountId: window?.accountId)) }
                .keyboardShortcut("n").disabled(!model.signedIn)
            Button("New Window", systemImage: "macwindow.badge.plus") { openWindow(id: "mail") }.keyboardShortcut("n", modifiers: [.command, .option])
        }
        CommandGroup(replacing: .undoRedo) {
            // Text fields keep their own undo; this one takes back the last change to mail.
            Button(window == nil ? "Undo" : model.undoTitle ?? "Undo", systemImage: "arrow.uturn.backward") {
                // Asks for a text field by name: every key window answers undo:, also with nothing to undo.
                if NSApp.keyWindow?.firstResponder is NSText { NSApp.sendAction(Selector(("undo:")), to: nil, from: nil) } else { model.undo() }
            }.keyboardShortcut("z")
            Button("Redo", systemImage: "arrow.uturn.forward") { NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) }
                .keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandGroup(after: .textEditing) {
            Button("Search Mail", systemImage: MailAction.search.icon) { window?.run(.search) }
                .keyboardShortcut("f").disabled(window == nil)
            Button("Search Options…", systemImage: "slider.horizontal.3") { window?.searchOptionsOpen = true }
                .keyboardShortcut("f", modifiers: [.command, .option]).disabled(window == nil)
            Button(window?.finder.isOpen == true ? "Find Next" : MailAction.find.title, systemImage: MailAction.find.icon) {
                if let window, window.finder.isOpen, window.finder.total > 0 { window.finder.go(by: 1) } else { window?.run(.find) }
            }.keyboardShortcut("g").disabled(window?.openThread == nil)
            Button("Find Previous", systemImage: "chevron.up") { window?.finder.go(by: -1) }
                .keyboardShortcut("g", modifiers: [.command, .shift]).disabled(window?.finder.isOpen != true)
        }
        SidebarCommands()
        CommandGroup(replacing: .printItem) {
            Button(MailAction.print.title, systemImage: MailAction.print.icon) { window?.run(.print) }
                .keyboardShortcut("p").disabled(window?.openThread == nil)
        }
        CommandGroup(after: .sidebar) {
            Button("Assistant", systemImage: MailAction.assistant.icon) { window?.assistant.isOpen.toggle() }.keyboardShortcut("j").disabled(window == nil)
            Button("Command Palette", systemImage: "command") { if window?.window?.attachedSheet == nil { window?.paletteOpen.toggle() } }.keyboardShortcut("k").disabled(window == nil)
            Divider()
            if let window {
                Toggle("Bundle Low-Priority Mail", isOn: Binding { window.bundlesTabs } set: { window.setBundling($0, key: AppModel.bundleKey) })
                Toggle("Group by Sender", isOn: Binding { window.groupsSenders } set: { window.setBundling($0, key: AppModel.groupKey) })
                Button("New Tab…") { window.editingTab = TabDraft(accountId: window.accountId) }
                Divider()
            }
            Button("All Accounts") { window?.show(account: nil) }.keyboardShortcut("0")
            ForEach(Array(model.accounts.prefix(9).enumerated()), id: \.element.id) { index, state in
                Button(state.account.email) { window?.show(account: state.id) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            }
            Divider()
        }
        // Only what a sent message can carry; the system's Format menu also offers fonts, colours and kerning.
        CommandMenu("Format") {
            Group {
                Button("Bold", systemImage: "bold") { NSTextView.composing?.toggle(.bold) }.keyboardShortcut("b")
                Button("Italic", systemImage: "italic") { NSTextView.composing?.toggle(.italic) }.keyboardShortcut("i")
                Button("Underline", systemImage: "underline") { NSTextView.composing?.toggleUnderline() }.keyboardShortcut("u")
            }
            .disabled(window != nil)
            Divider()
            Button("Continue Writing", systemImage: "sparkles") { NotificationCenter.default.post(name: .continueWriting, object: NSApp.keyWindow) }
                .keyboardShortcut(.return, modifiers: [.command, .option]).disabled(window != nil)
            Button("Insert Image…", systemImage: "photo") { NotificationCenter.default.post(name: .insertImage, object: NSApp.keyWindow) }
                .keyboardShortcut("i", modifiers: [.command, .shift]).disabled(window != nil)
        }
        CommandMenu("Message") {
            Button("Check for New Mail", systemImage: "arrow.clockwise") { Task { await model.service?.checkForMail() } }
                .keyboardShortcut("n", modifiers: [.command, .shift]).disabled(!model.signedIn)
            ForEach(MailAction.menuGroups, id: \.self) { group in
                Divider()
                ForEach(group, id: \.self) { action in
                    let title = window?.title(of: action) ?? action.title
                    Button(title, systemImage: action.icon) { window?.run(action, shown: title) }
                        .keyboardShortcut(action.shortcut)
                        .disabled(window?.selection.isEmpty != false)
                }
            }
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { openWindow(id: "shortcuts") }
        }
    }
}
