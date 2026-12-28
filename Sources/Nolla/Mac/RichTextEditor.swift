import AppKit
import NollaCore
import SwiftUI
import UniformTypeIdentifiers


extension Notification.Name {
    static let insertImage = Notification.Name("NollaInsertImage")
    static let continueWriting = Notification.Name("NollaContinueWriting")
}

struct RichTextEditor: NSViewRepresentable {
    @Binding var text: NSAttributedString
    /// Takes an image into the message and returns its content id.
    let addImage: (Data, _ name: String, _ type: String) -> String?
    /// Puts the cursor in the text when the window opens.
    let focus: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ComposeTextView.scrollableTextView()
        let view = scroll.documentView as! ComposeTextView
        view.addImage = addImage
        view.delegate = context.coordinator
        view.isRichText = true
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticLinkDetectionEnabled = true
        view.isContinuousSpellCheckingEnabled = true
        view.textContainerInset = NSSize(width: 14, height: 14)
        view.drawsBackground = false
        scroll.drawsBackground = false
        view.typingAttributes = RichText.base
        view.textStorage?.setAttributedString(text)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.setAccessibilityLabel("Message")
        if focus {
            Task {
                // The window picks its first field as it appears, so this has to come after that.
                try? await Task.sleep(for: .milliseconds(80))
                view.window?.makeFirstResponder(view)
            }
        }
        return scroll
    }

    // The editor owns the text after it opens; the model only listens.
    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    final class Coordinator: NSObject, NSTextViewDelegate {
        let parent: RichTextEditor
        init(_ parent: RichTextEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, let storage = view.textStorage else { return }
            // Pasted text keeps its emphasis and links, not colours that may vanish in dark mode.
            let all = NSRange(location: 0, length: storage.length)
            storage.addAttribute(.foregroundColor, value: NSColor.textColor, range: all)
            storage.removeAttribute(.backgroundColor, range: all)
            parent.text = NSAttributedString(attributedString: view.attributedString())
        }
    }
}

final class ComposeTextView: NSTextView {
    var addImage: ((Data, String, String) -> String?)?

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { super.readablePasteboardTypes + [.png, .tiff] }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), NSPasteboard.general.canReadItem(withDataConformingToTypes: [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.tiff.rawValue]) { return true }
        return super.validateUserInterfaceItem(item)
    }

    /// A copied image goes into the text. Copied text that also comes as a picture stays text.
    override func paste(_ sender: Any?) {
        let board = NSPasteboard.general
        guard board.string(forType: .string) == nil || board.string(forType: .fileURL) != nil else { return super.paste(sender) }
        if let url = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first {
            insert(imageAt: url)
        } else if let data = board.data(forType: .png) {
            insert(data, name: "image.png", type: "image/png")
        } else if let tiff = board.data(forType: .tiff), let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            insert(png, name: "image.png", type: "image/png")
        } else { super.paste(sender) }
    }

    func suggest(_ text: String, at place: Int) {
        let place = min(place, (string as NSString).length), before = place > 0 ? (string as NSString).substring(with: NSRange(location: place - 1, length: 1)) : ""
        let gap = before.isEmpty || before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.first?.isPunctuation == true ? "" : " "
        let new = NSAttributedString(string: gap + text, attributes: RichText.base), range = NSRange(location: place, length: 0)
        guard shouldChangeText(in: range, replacementString: new.string) else { return }
        textStorage?.replaceCharacters(in: range, with: new)
        didChangeText()
        setSelectedRange(NSRange(location: place + (gap as NSString).length, length: (text as NSString).length))
    }

    func insert(imageAt url: URL) {
        guard let type = UTType(filenameExtension: url.pathExtension), let data = try? Data(contentsOf: url) else { return NSSound.beep() }
        // The formats every mail app shows. Others, such as HEIC from a phone, become JPEG.
        if [UTType.png, .jpeg, .gif].contains(where: { type.conforms(to: $0) }), let mime = type.preferredMIMEType {
            insert(data, name: url.lastPathComponent, type: mime)
        } else if let jpeg = NSImage(data: data)?.tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0) })?.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
            insert(jpeg, name: url.deletingPathExtension().lastPathComponent + ".jpg", type: "image/jpeg")
        } else { NSSound.beep() }
    }

    private func insert(_ data: Data, name: String, type: String) {
        let range = selectedRange()
        guard let id = addImage?(data, name, type), let image = RichText.image(data, contentId: id),
              shouldChangeText(in: range, replacementString: image.string) else { return }
        textStorage?.replaceCharacters(in: range, with: image)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + image.length, length: 0))
        typingAttributes = RichText.base
    }
}

extension NSTextView {
    /// The message being written, when the cursor is in it.
    static var composing: NSTextView? {
        (NSApp.keyWindow?.firstResponder as? NSTextView).flatMap { $0.isRichText && !$0.isFieldEditor ? $0 : nil }
    }

    static func composer(in window: NSWindow?) -> ComposeTextView? {
        func find(_ view: NSView) -> ComposeTextView? { view as? ComposeTextView ?? view.subviews.lazy.compactMap(find).first }
        return window?.contentView.flatMap(find)
    }

    /// Turns bold or italic on or off for the selection, or for what is typed next.
    func toggle(_ trait: NSFontDescriptor.SymbolicTraits) {
        let on = (current(.font) as? NSFont)?.fontDescriptor.symbolicTraits.contains(trait) != true
        restyle(.font) { value in
            let font = value as? NSFont ?? RichText.font
            var traits = font.fontDescriptor.symbolicTraits
            if on { traits.insert(trait) } else { traits.remove(trait) }
            return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) ?? font
        }
    }

    func toggleUnderline() {
        let on = current(.underlineStyle) as? Int ?? 0 == 0
        restyle(.underlineStyle) { _ in on ? NSUnderlineStyle.single.rawValue : 0 }
    }

    private func current(_ key: NSAttributedString.Key) -> Any? {
        let range = selectedRange()
        return range.length > 0 ? textStorage?.attribute(key, at: range.location, effectiveRange: nil) : typingAttributes[key]
    }

    private func restyle(_ key: NSAttributedString.Key, _ change: (Any?) -> Any) {
        let range = selectedRange()
        if range.length == 0 {
            typingAttributes[key] = change(typingAttributes[key])
        } else if let storage = textStorage, shouldChangeText(in: range, replacementString: nil) {
            storage.enumerateAttribute(key, in: range) { value, part, _ in storage.addAttribute(key, value: change(value), range: part) }
            didChangeText()
        }
    }
}
