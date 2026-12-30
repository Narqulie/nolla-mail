import Foundation

/// One walk through HTML from tag to tag. The work grows with the length of the text, whatever a sender puts in it.
///
/// A browser ends a tag at the first ">" outside quotes; this ends it at the first ">" of any kind. It can take a piece of an
/// attribute for a tag, but never the other way round, so a tag that is removed here is one the browser does not see.
struct TagWalk {
    enum Piece {
        case text(Range<Int>)
        case tag(name: String, closing: Bool, Range<Int>)
        /// A comment, a doctype or something else that shows nothing.
        case note(Range<Int>)
        /// Starts like a tag and never ends.
        case rest(Range<Int>)
    }

    let bytes: [UInt8]
    private var position = 0
    /// What a search did not find ahead. Looking again from further on would find nothing either.
    private var missing: Set<String> = []

    init(_ html: String) { bytes = Array(html.utf8) }

    mutating func next() -> Piece? {
        let start = position
        while position < bytes.count, !isTagStart(position) { position += 1 }
        if position > start { return .text(start..<position) }
        guard start < bytes.count else { return nil }
        // "<!-->" is a whole comment, so its end may overlap its start.
        if matches(Array("<!--".utf8), at: start), let end = find("-->", from: start + 2) {
            position = end + 3
            return .note(start..<position)
        }
        guard let end = bytes[start...].firstIndex(of: UInt8(ascii: ">")) else {
            position = bytes.count
            return .rest(start..<position)
        }
        position = end + 1
        let closing = bytes[start + 1] == UInt8(ascii: "/"), first = start + (closing ? 2 : 1)
        guard Self.isLetter(bytes[first]) else { return .note(start..<position) }
        let name = bytes[first..<end].prefix { $0 > 32 && $0 != UInt8(ascii: "/") }
        return .tag(name: String(decoding: name, as: UTF8.self).lowercased(), closing: closing, start..<position)
    }

    /// Goes to the closing tag of an element that was just opened, and returns what stands before it. Nil when it is never closed.
    mutating func contents(of name: String) -> Range<Int>? {
        var from = position
        while let end = find("</\(name)", from: from) {
            let after = end + name.utf8.count + 2
            if after == bytes.count || !Self.isLetter(bytes[after]) {
                defer { position = end }
                return position..<end
            }
            from = after
        }
        return nil
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 32) }

    private func isTagStart(_ index: Int) -> Bool {
        guard bytes[index] == UInt8(ascii: "<"), index + 1 < bytes.count else { return false }
        let next = bytes[index + 1]
        return Self.isLetter(next) || next == UInt8(ascii: "/") || next == UInt8(ascii: "!") || next == UInt8(ascii: "?")
    }

    /// `text` is in lower case; the HTML may not be.
    private func matches(_ text: [UInt8], at index: Int) -> Bool {
        guard index + text.count <= bytes.count else { return false }
        for offset in text.indices {
            let byte = bytes[index + offset]
            guard byte == text[offset] || ((UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) && byte | 32 == text[offset]) else { return false }
        }
        return true
    }

    private mutating func find(_ text: String, from start: Int) -> Int? {
        guard !missing.contains(text) else { return nil }
        let wanted = Array(text.utf8)
        var index = start
        while index + wanted.count <= bytes.count {
            if bytes[index] == wanted[0], matches(wanted, at: index) { return index }
            index += 1
        }
        missing.insert(text)
        return nil
    }
}

extension HTML {
    /// Leaves out tags by name, and elements in `contents` with all that is in them. Comments always go. `image` can put
    /// something else in the place of an image.
    /// A space marks each gap, so what stood around it cannot join up to a new tag.
    static func filter(_ html: String, tags: Set<String> = [], contents: Set<String> = [], image: (_ tag: String) -> String? = { _ in nil }) -> String {
        var walk = TagWalk(html), out: [UInt8] = []
        let space = UInt8(ascii: " ")
        out.reserveCapacity(walk.bytes.count)
        while let piece = walk.next() {
            switch piece {
            case .text(let range): out += walk.bytes[range]
            case .note: out.append(space)
            // Text after it would complete the tag.
            case .rest(let range): out += String(decoding: walk.bytes[range], as: UTF8.self).replacingOccurrences(of: "<", with: "&lt;").utf8
            case .tag(let name, let closing, let range):
                if contents.contains(name) {
                    if !closing { _ = walk.contents(of: name) }
                    out.append(space)
                } else if tags.contains(name) {
                    out.append(space)
                } else if name == "img", let other = image(String(decoding: walk.bytes[range], as: UTF8.self)) {
                    out += " \(other)".utf8
                } else {
                    out += walk.bytes[range]
                    // Styles are no place for tags, but a browser can be made to look for them there.
                    if name == "style", !closing, let styles = walk.contents(of: name) {
                        out += String(decoding: walk.bytes[styles], as: UTF8.self).replacingOccurrences(of: "<!--", with: " ")
                            .replacingOccurrences(of: "-->", with: " ").replacingOccurrences(of: "<", with: " ").utf8
                    }
                }
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Takes every attribute out but the address of a link. The tags are written anew, so a browser cannot see one longer than `TagWalk` does.
    static func bare(_ html: String) -> String {
        var walk = TagWalk(html), out: [UInt8] = []
        while let piece = walk.next() {
            switch piece {
            case .text(let range), .rest(let range): out += walk.bytes[range]
            case .note: out.append(UInt8(ascii: " "))
            case .tag(let name, let closing, let range):
                let tag = String(decoding: walk.bytes[range], as: UTF8.self)
                let link = name == "a" && !closing ? tag.firstMatch(of: /(?i)[\s\/]href\s*+=\s*+(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/.matchingSemantics(.unicodeScalar)) : nil
                let address = (link?.1 ?? link?.2 ?? link?.3).map { " href=\"\($0.replacingOccurrences(of: "\"", with: "&quot;", options: .literal))\"" } ?? ""
                out += "<\(closing ? "/" : "")\(name)\(address)>".utf8
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static let breaks: Set<String> = ["p", "div", "tr", "li", "h1", "h2", "h3", "h4", "h5", "h6"]

    /// Readable text, for the search index and previews.
    public static func plainText(_ html: String) -> String {
        var walk = TagWalk(html), out: [UInt8] = []
        while let piece = walk.next() {
            switch piece {
            case .text(let range), .rest(let range): out += walk.bytes[range]
            case .note: out.append(UInt8(ascii: " "))
            case .tag(let name, let closing, _):
                if !closing, ["style", "script", "head", "title"].contains(name) { _ = walk.contents(of: name) }
                let ends = name == "br" || (closing && breaks.contains(name))
                out.append(ends ? UInt8(ascii: "\n") : UInt8(ascii: " "))
            }
        }
        let text = String(decoding: decoded(out), as: UTF8.self)
        // Runs of space become one, or a line break when there is one in them.
        var result = String.UnicodeScalarView(), gap: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            // Filler in the previews of newsletters. Inside a word some languages need it.
            if unseen.contains(scalar.value), gap != nil || result.isEmpty { continue }
            if scalar.value <= 32 || (scalar.value > 127 && scalar.properties.isWhitespace) {
                if gap != "\n" { gap = scalar == "\n" || scalar == "\r" ? "\n" : " " }
                continue
            }
            if let gap, !result.isEmpty { result.append(gap) }
            gap = nil
            result.append(scalar)
        }
        return String(result)
    }

    /// Replaces letters written as codes, such as "&auml;" and "&#228;". Each is read once, or "&amp;lt;" would turn into a tag.
    private static func decoded(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [], rest = bytes[...]
        while let start = rest.firstIndex(of: UInt8(ascii: "&")) {
            out += rest[..<start]
            let after = rest[(start + 1)...]
            guard let end = after.prefix(10).firstIndex(of: UInt8(ascii: ";")), let letter = letter(String(decoding: after[..<end], as: UTF8.self)) else {
                out.append(UInt8(ascii: "&"))
                rest = after
                continue
            }
            out += Character(letter).utf8
            rest = after[(end + 1)...]
        }
        return out + rest
    }

    private static func letter(_ code: String) -> Unicode.Scalar? {
        guard code.hasPrefix("#") else { return letters[code] }
        let number = code.dropFirst(), hex = number.first == "x" || number.first == "X"
        return (hex ? UInt32(number.dropFirst(), radix: 16) : UInt32(number)).flatMap { $0 == 0 ? nil : Unicode.Scalar($0) }
    }

    /// Characters without any width: soft hyphens and joiners.
    private static let unseen: Set<UInt32> = [0xAD, 0x34F, 0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0xFEFF]

    private static let letters: [String: Unicode.Scalar] = {
        // The names of the characters from 160 to 255, in order.
        let latin = """
            nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr deg plusmn sup2 sup3 acute micro para middot \
            cedil sup1 ordm raquo frac14 frac12 frac34 iquest Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml \
            Igrave Iacute Icirc Iuml ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig \
            agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml eth ntilde ograve oacute \
            ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml
            """.split(separator: " ").enumerated().map { (String($1), Unicode.Scalar(UInt8(160 + $0))) }
        let others: [(String, Unicode.Scalar)] = [
            ("lt", "<"), ("gt", ">"), ("quot", "\""), ("apos", "'"), ("amp", "&"), ("ndash", "–"), ("mdash", "—"), ("lsquo", "‘"), ("rsquo", "’"),
            ("ldquo", "“"), ("rdquo", "”"), ("bdquo", "„"), ("hellip", "…"), ("bull", "•"), ("euro", "€"), ("trade", "™"), ("Scaron", "Š"),
            ("scaron", "š"), ("zwnj", "\u{200C}"), ("zwj", "\u{200D}"),
        ]
        return Dictionary(uniqueKeysWithValues: latin + others)
    }()
}
