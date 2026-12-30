import NollaCore
import SwiftUI
import UniformTypeIdentifiers

/// Reaches the text view from the buttons around it.
final class Editor { weak var view: ComposeTextView? }

struct RichTextEditor: UIViewRepresentable {
    @Binding var text: NSAttributedString
    let editor: Editor
    /// Takes an image into the message and returns its content id.
    let addImage: (Data, _ name: String, _ type: String) -> String?
    /// Puts the cursor in the text when the message opens.
    let focus: Bool
    /// What VoiceOver calls the text.
    var label = "Message"

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ComposeTextView {
        let view = ComposeTextView()
        view.addImage = addImage
        view.delegate = context.coordinator
        // Bold, italic and underline, in the menu over selected text.
        view.allowsEditingTextAttributes = true
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view.typingAttributes = RichText.base
        view.attributedText = text
        view.selectedRange = NSRange(location: 0, length: 0)
        view.accessibilityLabel = label
        editor.view = view
        if focus {
            Task {
                // The sheet is still coming up.
                try? await Task.sleep(for: .milliseconds(500))
                view.becomeFirstResponder()
            }
        }
        return view
    }

    // The editor owns the text after it opens; the model only listens.
    func updateUIView(_ view: ComposeTextView, context: Context) {}

    final class Coordinator: NSObject, UITextViewDelegate {
        let parent: RichTextEditor
        init(_ parent: RichTextEditor) { self.parent = parent }

        func textViewDidChange(_ view: UITextView) {
            // Pasted text keeps its emphasis and links, not colours that may vanish in dark mode.
            let all = NSRange(location: 0, length: view.textStorage.length)
            view.textStorage.addAttribute(.foregroundColor, value: RichText.color, range: all)
            view.textStorage.removeAttribute(.backgroundColor, range: all)
            parent.text = NSAttributedString(attributedString: view.attributedText)
        }
    }
}

final class ComposeTextView: UITextView {
    var addImage: ((Data, String, String) -> String?)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), UIPasteboard.general.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    /// A copied image goes into the text. Copied text that also comes as a picture stays text.
    override func paste(_ sender: Any?) {
        let board = UIPasteboard.general
        guard !board.hasStrings, board.hasImages else { return super.paste(sender) }
        if let png = board.data(forPasteboardType: UTType.png.identifier) {
            insert(png, name: "image.png", type: "image/png")
        } else if let jpeg = board.image?.jpegData(compressionQuality: 0.85) { insert(jpeg, name: "image.jpg", type: "image/jpeg") }
    }

    func suggest(_ text: String, at place: Int) {
        let now = self.text as NSString, place = min(place, now.length)
        let before = place > 0 ? now.substring(with: NSRange(location: place - 1, length: 1)) : ""
        let gap = before.isEmpty || before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.first?.isPunctuation == true ? "" : " "
        replace(NSRange(location: place, length: 0), with: NSAttributedString(string: gap + text, attributes: RichText.base))
        selectedRange = NSRange(location: place + (gap as NSString).length, length: (text as NSString).length)
    }

    func insert(_ data: Data, name: String, type: String) {
        let range = selectedRange
        guard let id = addImage?(data, name, type), let image = RichText.image(data, contentId: id) else { return }
        replace(range, with: image)
        selectedRange = NSRange(location: range.location + image.length, length: 0)
        typingAttributes = RichText.base
    }

    private func replace(_ range: NSRange, with new: NSAttributedString) {
        textStorage.replaceCharacters(in: range, with: new)
        delegate?.textViewDidChange?(self)
    }
}
