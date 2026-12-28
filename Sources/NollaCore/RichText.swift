#if os(macOS)
import AppKit
public typealias PlatformFont = NSFont
public typealias PlatformColor = NSColor
public typealias PlatformImage = NSImage
#else
import UIKit
public typealias PlatformFont = UIFont
public typealias PlatformColor = UIColor
public typealias PlatformImage = UIImage
#endif

extension PlatformFont {
    #if os(macOS)
    public static let boldTrait = NSFontDescriptor.SymbolicTraits.bold, italicTrait = NSFontDescriptor.SymbolicTraits.italic
    #else
    public static let boldTrait = UIFontDescriptor.SymbolicTraits.traitBold, italicTrait = UIFontDescriptor.SymbolicTraits.traitItalic
    #endif
    /// The same font in bold, italic, both or neither.
    func with(bold: Bool, italic: Bool) -> PlatformFont {
        var traits = fontDescriptor.symbolicTraits.subtracting([Self.boldTrait, Self.italicTrait])
        if bold { traits.insert(Self.boldTrait) }
        if italic { traits.insert(Self.italicTrait) }
        #if os(macOS)
        return PlatformFont(descriptor: fontDescriptor.withSymbolicTraits(traits), size: pointSize) ?? self
        #else
        return fontDescriptor.withSymbolicTraits(traits).map { PlatformFont(descriptor: $0, size: pointSize) } ?? self
        #endif
    }
}

/// Converts between the editor's text and mail HTML: bold, italic, underline, strikethrough, links and images.
public enum RichText {
    /// Marks an image in the text with the content id of its file in the draft.
    public static let imageKey = NSAttributedString.Key("NollaContentID")

    /// An image as it stands in the text, no wider than the window usually is.
    public static func image(_ data: Data, contentId: String) -> NSAttributedString? {
        guard let image = PlatformImage(data: data), image.size.width > 0 else { return nil }
        let attachment = NSTextAttachment()
        #if os(macOS)
        let widest = 480.0
        #else
        let widest = 340.0
        #endif
        let scale = min(1, widest / image.size.width)
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale)
        let text = NSMutableAttributedString(attributedString: NSAttributedString(attachment: attachment))
        text.addAttributes(base.merging([imageKey: contentId]) { $1 }, range: NSRange(location: 0, length: text.length))
        return text
    }

    public static func contentIds(in text: NSAttributedString) -> [String] {
        var ids: [String] = []
        text.enumerateAttribute(imageKey, in: NSRange(location: 0, length: text.length)) { value, _, _ in if let id = value as? String { ids.append(id) } }
        return ids
    }
    #if os(macOS)
    public static var font: PlatformFont { .systemFont(ofSize: 14) }
    public static var color: PlatformColor { .textColor }
    #else
    public static var font: PlatformFont { .preferredFont(forTextStyle: .body) }
    public static var color: PlatformColor { .label }
    #endif

    public static func html(_ text: NSAttributedString) -> String {
        let string = text.string as NSString
        var result = "", location = 0
        while location < string.length {
            let line = string.lineRange(for: NSRange(location: location, length: 0))
            var inner = ""
            text.enumerateAttributes(in: line) { attributes, range, _ in
                let raw = string.substring(with: range).trimmingCharacters(in: .newlines)
                guard !raw.isEmpty else { return }
                if let id = attributes[imageKey] as? String, raw.contains("\u{FFFC}") {
                    inner += "<img src=\"cid:\(HTML.escape(id))\" alt=\"\" style=\"max-width:100%\">"
                    return
                }
                var part = HTML.escape(raw).replacingOccurrences(of: "  ", with: "&nbsp; ")
                let traits = (attributes[.font] as? PlatformFont)?.fontDescriptor.symbolicTraits ?? []
                if traits.contains(PlatformFont.boldTrait) { part = "<b>\(part)</b>" }
                if traits.contains(PlatformFont.italicTrait) { part = "<i>\(part)</i>" }
                if attributes[.underlineStyle] as? Int ?? 0 != 0, attributes[.link] == nil { part = "<u>\(part)</u>" }
                if attributes[.strikethroughStyle] as? Int ?? 0 != 0 { part = "<s>\(part)</s>" }
                if let link = (attributes[.link] as? URL)?.absoluteString ?? attributes[.link] as? String {
                    part = "<a href=\"\(HTML.escape(link))\">\(part)</a>"
                }
                inner += part
            }
            result += "<div>\(inner.isEmpty ? "<br>" : inner)</div>"
            location = NSMaxRange(line)
        }
        return result
    }

    /// `images` holds the files of images in the text by content id. Others are left out.
    public static func read(_ html: String, images: [String: Data] = [:]) -> NSAttributedString {
        // The importer only sees a marker for each image; the images go in afterwards.
        let ids = Array(images.keys)
        let safe = withoutRemote(html, images: ids)
        guard let text = try? NSMutableAttributedString(data: Data(safe.utf8), options: [
            .documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue,
        ], documentAttributes: nil) else { return plain(HTML.plainText(html)) }
        let result = NSMutableAttributedString(string: text.string, attributes: base)
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            let traits = (attributes[.font] as? PlatformFont)?.fontDescriptor.symbolicTraits ?? []
            let (bold, italic) = (traits.contains(PlatformFont.boldTrait), traits.contains(PlatformFont.italicTrait))
            if bold || italic { result.addAttribute(.font, value: font.with(bold: bold, italic: italic), range: range) }
            for key in [NSAttributedString.Key.link, .underlineStyle, .strikethroughStyle] {
                if let value = attributes[key] { result.addAttribute(key, value: value, range: range) }
            }
        }
        for (index, id) in ids.enumerated() {
            let range = (result.string as NSString).range(of: "\u{27E6}nolla-image-\(index)\u{27E7}")
            guard range.location != NSNotFound, let data = images[id] else { continue }
            result.replaceCharacters(in: range, with: image(data, contentId: id) ?? NSAttributedString())
        }
        while result.string.hasSuffix("\n") { result.deleteCharacters(in: NSRange(location: result.length - 1, length: 1)) }
        return result
    }

    /// The system importer would fetch images and styles, so nothing that can point at a server reaches it.
    static func withoutRemote(_ html: String, images ids: [String]) -> String {
        HTML.filter(html, tags: ["link", "meta", "base", "iframe", "object", "embed", "video", "audio", "source", "input", "svg", "image"], contents: ["script", "style"]) { tag in
            let id = tag.firstMatch(of: /(?i)\ssrc\s*=\s*["']?cid:([^"'\s>]+)/)?.1
            return id.flatMap { ids.firstIndex(of: String($0)) }.map { "\u{27E6}nolla-image-\($0)\u{27E7}" } ?? ""
        }.replacing(/(?i)[\s\/](style|background|src|srcset)\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)/, with: " ")
    }

    public static var base: [NSAttributedString.Key: Any] { [.font: font, .foregroundColor: color] }
    static func plain(_ text: String) -> NSAttributedString { NSAttributedString(string: text, attributes: base) }
}
