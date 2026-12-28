import AppKit
import SwiftUI

/// Single-key commands for mail windows. Menus only take keys with Command, and a focused list or web view would
/// swallow the rest, so these are read before the window sees them.
enum KeyMonitor {
    struct Entry {
        weak var window: NSWindow?
        weak var model: WindowModel?
        var openWindow: OpenWindowAction
    }

    static var windows: [ObjectIdentifier: Entry] = [:]
    private static var monitor: Any?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event) ? nil : event
        }
    }

    private static func handle(_ event: NSEvent) -> Bool {
        guard let window = event.window, window.attachedSheet == nil, let entry = windows[ObjectIdentifier(window)],
              let model = entry.model, !(window.firstResponder is NSText),
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              !model.paletteOpen, let typed = event.characters else { return false }
        // An open popover comes first: Escape closes it, and other keys must not act on mail behind it.
        if let popover = window.childWindows?.first(where: { $0.isVisible && $0.className.contains("Popover") }) {
            if typed == "\u{1B}" { popover.contentView?.window?.performClose(nil) }
            return typed == "\u{1B}"
        }
        let shift = event.modifierFlags.contains(.shift)
        // Caps Lock alone must not turn E into Shift-E.
        let key = shift ? typed : typed.lowercased()
        switch key {
        case "j", "J": model.move(by: 1, extend: shift)
        case "k", "K": model.move(by: -1, extend: shift)
        case "?": entry.openWindow(id: "shortcuts")
        case "\r":
            guard let bundle = model.openBundle else { return false }
            model.toggleBundle(bundle.id)
        case "\t": model.moveTab(by: 1)
        case "\u{19}": model.moveTab(by: -1)
        case "\u{1B}":
            if model.isSearching { model.searchText = "" } else if !model.selection.isEmpty { model.selection = [] } else { return false }
        default:
            guard let action = MailAction.allCases.first(where: { $0.keys.contains(key) }) else { return false }
            model.run(action)
        }
        return true
    }
}

/// Tells the key monitor which window a mail view sits in.
struct WindowReader: NSViewRepresentable {
    let model: WindowModel
    @Environment(\.openWindow) private var openWindow

    final class View: NSView {
        var onWindow: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() { onWindow?(window) }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        view.onWindow = { window in
            KeyMonitor.windows = KeyMonitor.windows.filter { $0.value.window != nil && $0.value.model !== model }
            guard let window else { return }
            model.window = window
            KeyMonitor.windows[ObjectIdentifier(window)] = .init(window: window, model: model, openWindow: openWindow)
        }
        return view
    }

    func updateNSView(_ view: View, context: Context) {}
}
