import AppKit
import AuthenticationServices
import NollaCore
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// What the Mac and the iPhone do differently. Phone/Platform.swift has the same members.
enum Platform {
    typealias Window = NSWindow

    static let device = "Mac"
    /// An iPhone does not know what another device sent from a card of the assistant, so mail goes through the editor there.
    static let sendsFromCards = true
    /// Whether a field may take the cursor by itself. On an iPhone that brings up the keyboard.
    static let takesCursor = true
    static var isActive: Bool { NSApp.isActive }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func open(_ url: URL) { NSWorkspace.shared.open(url) }
    /// Says that there is nothing to do.
    static func refuse() { NSSound.beep() }
    /// Tests have no app.
    static func setBadge(_ count: Int) { NSApp?.dockTile.badgeLabel = count == 0 ? nil : "\(count)" }

    /// Shows a mail window, where the conversation of a notification opens.
    static func bringForward() {
        NSApp.activate()
        KeyMonitor.windows.values.compactMap(\.window).first(where: \.isVisible)?.makeKeyAndOrderFront(nil)
    }

    /// Whether the server shows notifications of its own, for mail to reply to and for login codes.
    static let serverTells = false
    /// Work that goes on when the app is no longer in front.
    static func finish(_ work: () async -> Void) async { await work() }

    static func connected(_ service: MailService, folder: URL) {}
    static func leaving(_ service: MailService) async {}

    static var signInAnchor: ASPresentationAnchor { NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor() }

    static var appIcon: Image { Image(nsImage: NSApp.applicationIconImage) }
    static func icon(forFile name: String) -> Image {
        Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: (name as NSString).pathExtension) ?? .data))
    }

    /// Asks where to save files, then loads and writes them.
    static func save(_ names: [String], _ load: (Int) async throws -> Data) async throws {
        var urls: [URL] = []
        if names.count == 1 {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = names[0]
            panel.directoryURL = .downloadsDirectory
            guard await panel.begin() == .OK, let url = panel.url else { return }
            urls = [url]
        } else {
            let panel = NSOpenPanel()
            (panel.canChooseDirectories, panel.canChooseFiles, panel.canCreateDirectories, panel.prompt) = (true, false, true, "Save Here")
            panel.directoryURL = .downloadsDirectory
            guard await panel.begin() == .OK, let folder = panel.url else { return }
            urls = names.map { folder.appending(path: $0) }
        }
        var saved: [URL] = []
        defer { if !saved.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(saved) } }
        for (index, wanted) in urls.enumerated() {
            let data = try await load(index)
            // The user agreed to replace a file only when asked about that one.
            let url = names.count == 1 ? wanted : Preview.free(wanted.lastPathComponent, in: wanted.deletingLastPathComponent())
            try Preview.write(data, to: url)
            saved.append(url)
        }
    }

    static func print(_ view: WKWebView, title: String, from window: NSWindow?) async {
        guard let window else { return }
        let info = NSPrintInfo.shared
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        let operation = view.printOperation(with: info)
        operation.jobTitle = title
        operation.view?.frame = view.bounds
        let end = PrintEnd()
        await withCheckedContinuation { done in
            end.done = done
            operation.runModal(for: window, delegate: end, didRun: #selector(PrintEnd.finished), contextInfo: nil)
        }
    }

    private final class PrintEnd: NSObject {
        var done: CheckedContinuation<Void, Never>?
        @objc func finished(_ operation: NSPrintOperation, success: Bool, context: UnsafeMutableRawPointer?) { done?.resume(); done = nil }
    }
}

extension View {
    /// The size of a window or a dialog. An iPhone has none to choose.
    func windowSize(width: CGFloat, height: CGFloat? = nil) -> some View { frame(width: width, height: height) }
    /// A form with its own buttons. An iPhone needs a bar to show them in.
    func dialog() -> some View { self }
    /// A row to press. A finger needs more room than a pointer.
    func pressable() -> some View { self }
    /// What stands above a list and stays there.
    func topBar(@ViewBuilder _ bar: () -> some View) -> some View { modifier(TopBar(bar: bar())) }
    /// Keeps a conversation out from under the toolbar when that is clear.
    func belowToolbar() -> some View { modifier(BelowToolbar()) }
    /// The Mac's scroll views only move where there is something to scroll.
    func withoutBounce() -> some View { self }
    /// What a popover shows. An iPhone shows it as a sheet.
    func panel(width: CGFloat) -> some View { frame(width: width, alignment: .leading) }
}

/// The system's bar lays the window's background over what scrolls under it, which shows as a stripe on a scheme's glass.
/// There the list ends below the bar instead, and its rows fade out.
private struct TopBar<Bar: View>: ViewModifier {
    let bar: Bar
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        if theme.scheme == .standard { content.safeAreaBar(edge: .top) { bar } } else {
            VStack(spacing: 0) {
                bar
                content.modifier(FadedTop())
            }
        }
    }
}

/// What scrolls ends with a short fade at its top edge.
private struct FadedTop: ViewModifier {
    func body(content: Content) -> some View {
        content.mask { VStack(spacing: 0) { LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 10); Color.black } }
    }
}

/// Under a scheme the toolbar has no background of its own, so mail ends below it instead of showing between the buttons.
private struct BelowToolbar: ViewModifier {
    @Environment(\.theme) private var theme
    func body(content: Content) -> some View {
        // Without the point of space a scroll view would still reach under the toolbar.
        if theme.scheme == .standard { content } else { content.modifier(FadedTop()).padding(.top, 1) }
    }
}

extension WindowModel {
    /// Closing a panel would otherwise leave the cursor in the search field, and the next key would be typed there.
    func focusList() {
        func find(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, !(table is NSOutlineView) { return table }
            return view.subviews.lazy.compactMap(find).first
        }
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !paletteOpen, panel == nil, !finder.isOpen, let window, window.attachedSheet == nil else { return }
            window.makeFirstResponder(window.contentView.flatMap(find))
        }
    }
}
