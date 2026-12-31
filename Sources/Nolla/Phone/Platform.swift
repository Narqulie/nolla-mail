import AuthenticationServices
import NollaCore
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
import WebKit
import WidgetKit

/// What the Mac and the iPhone do differently. Mac/Platform.swift has the same members.
enum Platform {
    typealias Window = UIWindow

    static let device = "iPhone"
    /// An iPhone does not know what another device sent from a card of the assistant, so mail goes through the editor here.
    static let sendsFromCards = false
    /// Whether a field may take the cursor by itself. On an iPhone that brings up the keyboard.
    static let takesCursor = false
    static var isActive: Bool { UIApplication.shared.applicationState == .active }

    static func copy(_ text: String) { UIPasteboard.general.string = text }
    static func open(_ url: URL) { UIApplication.shared.open(url) }
    /// Says that there is nothing to do.
    static func refuse() { AppModel.shared.show(Toast(text: "This works on mail from one sender.", isError: true)) }
    static func setBadge(_ count: Int) {
        UNUserNotificationCenter.current().setBadgeCount(count)
        widget.unread = count
        updateWidget()
    }

    /// `written` is read from the file at the first write, when `widget` has changed already.
    private static var widget = WidgetMail.load(), written = WidgetMail.load(), writing: Task<Void, Never>?
    static func showUnread(_ threads: [ThreadSummary]) {
        widget.items = threads.map { .init(id: $0.id.threadId, account: $0.id.accountId, sender: Address($0.newest.sender).display, subject: $0.subject, date: $0.date) }
        updateWidget()
    }
    /// The number and the list come one after the other, and the system counts how often a widget is drawn.
    static func updateWidget() {
        writing?.cancel()
        writing = Task {
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { writeWidget() }
        }
    }
    private static func writeWidget() {
        widget.scheme = UserDefaults.standard.string(forKey: "themeScheme").flatMap(Scheme.init) ?? .standard
        guard widget != written, (try? widget.save()) != nil else { return }
        written = widget
        WidgetCenter.shared.reloadAllTimelines()
    }
    static func bringForward() {}
    /// Whether a sheet or a question is in front of the app.
    static var showsSheet: Bool { window?.rootViewController?.presentedViewController != nil }

    /// Whether the server shows notifications of its own, for mail to reply to and for login codes.
    static let serverTells = true
    /// Work that goes on when the app is no longer in front. iOS gives it up to half a minute before the app sleeps.
    static func finish(_ work: () async -> Void) async {
        var id = UIBackgroundTaskIdentifier.invalid
        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
        id = UIApplication.shared.beginBackgroundTask { end() }
        await work()
        end()
    }

    static func connected(_ service: MailService, folder: URL) {
        // The server has the mail, so it need not go into a backup of the iPhone.
        var folder = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        Push.connected(service)
        widget.isSignedIn = true
    }

    static func leaving(_ service: MailService) async {
        // At once: the app can end right after signing out, and the home screen would go on showing mail.
        writing?.cancel()
        widget = WidgetMail()
        writeWidget()
        await Push.leaving(service)
    }

    private static var window: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    }
    /// Sign-in starts from a button, so there is a window.
    static var signInAnchor: ASPresentationAnchor { window! }

    static var appIcon: Image { Image("Icon") }
    static func icon(forFile name: String) -> Image {
        let type = UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
        let known: [(UTType, String)] = [(.image, "photo"), (.pdf, "text.document"), (.movie, "film"), (.audio, "waveform"), (.archive, "archivebox"),
                                         (.spreadsheet, "tablecells"), (.presentation, "play.rectangle"), (.calendarEvent, "calendar"), (.text, "text.document")]
        return Image(systemName: known.first { type.conforms(to: $0.0) }?.1 ?? "document")
    }

    /// Loads files, then asks where to put copies of them.
    static func save(_ names: [String], _ load: (Int) async throws -> Data) async throws {
        var urls: [URL] = []
        for (index, name) in names.enumerated() { urls.append(try Preview.file(try await load(index), name: name)) }
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        top?.present(UIDocumentPickerViewController(forExporting: urls, asCopy: true), animated: true)
    }

    static func print(_ view: WKWebView, title: String, from window: UIWindow?) async {
        let printer = UIPrintInteractionController.shared, info = UIPrintInfo.printInfo()
        info.jobName = title
        printer.printInfo = info
        printer.printFormatter = view.viewPrintFormatter()
        await withCheckedContinuation { done in
            if !printer.present(animated: true, completionHandler: { _, _, _ in done.resume() }) { done.resume() }
        }
    }
}

extension View {
    /// The size of a window or a dialog. An iPhone has none to choose.
    func windowSize(width: CGFloat, height: CGFloat? = nil) -> some View { self }
    /// A form with its own buttons. An iPhone needs a bar to show them in.
    func dialog() -> some View { NavigationStack { navigationBarTitleDisplayMode(.inline) } }
    /// A row to press. A finger needs more room than a pointer.
    func pressable() -> some View { frame(minHeight: 44) }
    /// What stands above a list and stays there. The list ends below it and its rows fade out at that edge. Under the bar
    /// they would get the system's blur, which can stay stretched far over the list (iOS 27.2), and the sign of a refresh
    /// would turn on top of the tabs.
    /// Each has a point of space above it. A scroll view that touches the title is given the title's height as an inset
    /// while the screen slides in. The tabs kept it, and their names were out of sight below their own edge.
    func topBar(@ViewBuilder _ bar: () -> some View) -> some View {
        VStack(spacing: 0) {
            // A workaround for iOS 27.2, to take out when a list below a title refreshes well without it: the title takes the first
            // scroll view it finds and shows its refresh sign itself, where it blinks and pushes the bar down. This one has nothing
            // to refresh, so the list keeps its own sign.
            ScrollView(.horizontal) {}.frame(height: 1).padding(.top, 1).accessibilityHidden(true)
            bar()
            // Only the list. The tabs are a scroll view too, and would be pulled down with a refresh sign of their own.
            refreshable { await AppModel.shared.service?.catchUp(within: 15) }
                .mask { VStack(spacing: 0) { LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 10); Color.black }.ignoresSafeArea(edges: .bottom) }
                .padding(.top, 1)
        }
        // The tabs are a scroll view under the title and have a blur of their own.
        .scrollEdgeEffectHidden(true, for: .top)
    }
    /// Goes on what a scroll view scrolls: it stops at its ends and moves in no other direction.
    func withoutBounce() -> some View { background(BounceStopper()) }
    /// What a popover shows. An iPhone shows it as a sheet.
    func panel(width: CGFloat) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(.top, 12).padding(.horizontal, 8)
            .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
}

extension PrimitiveButtonStyle where Self == BorderlessButtonStyle {
    /// The Mac's link style, which an iPhone draws like any other button without a border.
    static var link: BorderlessButtonStyle { .borderless }
}

extension WindowModel {
    /// A panel is gone, and so is its reason to have conversations selected behind the list.
    func focusList() {
        Task { if opened == nil, panel == nil { selection = [] } }
    }
}

/// SwiftUI can only take the bounce from a scroll view that has nothing to scroll.
private struct BounceStopper: UIViewRepresentable {
    final class Finder: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            var view = superview
            while let parent = view, !(parent is UIScrollView) { view = parent.superview }
            (view as? UIScrollView)?.bounces = false
        }
    }
    func makeUIView(context: Context) -> Finder {
        let finder = Finder()
        finder.isUserInteractionEnabled = false
        return finder
    }
    func updateUIView(_ view: Finder, context: Context) {}
}
