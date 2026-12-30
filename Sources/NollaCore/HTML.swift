import Foundation

/// Small text transforms for mail bodies. Safety in the reader does not rest on these: scripts are off, a content
/// policy blocks the network, and links open in the browser.
public enum HTML {
    /// A sign with an accent on it is another character to Swift, and the same sign to a browser. Hence "literal".
    public static func escape(_ text: String) -> String {
        [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;")].reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1, options: .literal) }
    }

    /// Whether showing the message in full would contact other servers.
    public static func hasRemoteContent(_ mail: String) -> Bool {
        let html = filter(mail, contents: ["script"]) { isPixel($0) ? "" : nil }
        // "*+" never gives back a space it took, which keeps a long run of them cheap.
        return html.contains(/(?i)(src|background|srcset|poster)\s*+=\s*+["']?\s*+(https?:)?\/\//)
            || html.contains(/(?i)url\(\s*+["']?\s*+(https?:)?\/\//)
    }

    /// Images of one pixel, and hidden ones, only tell the sender that the mail was opened, so they are never loaded.
    private static func isPixel(_ image: String) -> Bool {
        if image.contains(/(?i)\swidth\s*=\s*["']?[01](px)?["'\s>\/]|["'\s;](max-)?width\s*:\s*[01](px)?\s*[;"'!]/),
           image.contains(/(?i)\sheight\s*=\s*["']?[01](px)?["'\s>\/]|["'\s;](max-)?height\s*:\s*[01](px)?\s*[;"'!]/) { return true }
        // Newsletters hide the picture for the other screen size too, and show it by its class.
        return image.contains(/(?i)["'\s;](display\s*:\s*none|visibility\s*:\s*hidden|opacity\s*:\s*0\s*[;"'!])/) && !image.contains(/(?i)\s(class|id)\s*=/)
    }

    /// Where quoted earlier mail starts, if the message has any.
    static func quoteStart(_ html: String) -> String.Index? {
        var walk = TagWalk(html)
        while let piece = walk.next() {
            guard case .tag(let name, false, let range) = piece, name == "div" || name == "blockquote" else { continue }
            if String(decoding: walk.bytes[range], as: UTF8.self).contains(/(?i)class\s*+=\s*+["'][^"']*gmail_quote|type\s*+=\s*+["']?cite/) {
                return html.utf8.index(html.startIndex, offsetBy: range.lowerBound)
            }
        }
        return nil
    }

    public static func hasQuote(_ html: String) -> Bool { quoteStart(html) != nil }

    /// Splits a draft into the part being written and the quoted mail below it.
    public static func splitQuote(_ html: String) -> (written: String, quote: String) {
        guard let start = quoteStart(html) else { return (html, "") }
        return (String(html[..<start]), String(html[start...]))
    }

    /// Drops the document around a body, so it can sit inside another message.
    public static func fragment(_ html: String) -> String {
        filter(html, tags: ["html", "body"], contents: ["head", "script"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What a message says by itself, without the mail it quotes. A message that is all quote keeps it.
    public static func newText(_ body: Body) -> String {
        guard let html = body.html, !html.isEmpty else { return body.text ?? "" }
        let written = plainText(splitQuote(html).written)
        return written.isEmpty ? plainText(html) : written
    }

    /// A body as one part of a printed page. Its own styles stay.
    public static func printable(_ body: Body) -> String {
        guard let html = body.html, !html.isEmpty else { return "<div class=\"nolla-text\">\(linked(body.text ?? ""))</div>" }
        return filter(html, tags: ["html", "head", "body"])
    }

    /// Images inside a quoted message do not travel with a reply, so their empty frames go.
    static func withoutInlineImages(_ html: String) -> String { filter(html) { $0.contains(/(?i)\ssrc\s*=\s*["']?cid:/) ? "" : nil } }

    #if os(macOS)
    private static func font(forPrint: Bool) -> String { "14px -apple-system, sans-serif" }
    #else
    /// Follows the text size chosen in iOS, except on paper.
    private static func font(forPrint: Bool) -> String { forPrint ? "17px -apple-system, sans-serif" : "-apple-system-body" }
    #endif

    /// The page the reader shows for one message.
    public static func document(html: String?, text: String?, remoteContent: Bool, showQuote: Bool, forPrint: Bool = false) -> String {
        let remote = remoteContent ? " https: http:" : ""
        let policy = "default-src 'none'; img-src data: cid:\(remote); style-src 'unsafe-inline'\(remote); font-src data:\(remote)"
        let body: String, plain: Bool
        if let html, !html.isEmpty {
            // Links to fetch or connect ahead of time are not covered by the policy, so they go.
            body = filter(html, tags: ["link", "meta", "base", "iframe", "object", "embed"], contents: ["script"]) { isPixel($0) ? "" : nil }
            // Mail that sets no colours of its own can follow the system appearance.
            plain = !forPrint && !html.contains(/(?i)(bgcolor|background|[^-]color\s*:|<font)/)
        } else {
            body = "<div class=\"nolla-text\">\(linked(text ?? ""))</div>"
            plain = true
        }
        return """
            <!doctype html><html><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="\(policy)">
            <meta name="referrer" content="no-referrer"><meta name="viewport" content="width=device-width">
            <style>
            :root { color-scheme: \(plain ? "light dark" : "light"); }
            html { overflow-y: \(forPrint ? "visible" : "hidden"); }
            body { margin: \(plain ? "0" : "12px"); font: \(font(forPrint: forPrint)); line-height: 1.45; overflow-wrap: break-word;
                   \(plain ? "background: transparent" : "background: #fff; color: #1d1d1f"); }
            .nolla-text { white-space: pre-wrap; }
            html { -webkit-text-size-adjust: 100%; }
            img { max-width: 100%; height: auto; }
            ::highlight(nolla-find) { background: #ffe680; color: #000; }
            ::highlight(nolla-current) { background: #ff9500; color: #000; }
            \(showQuote ? "" : ".gmail_quote, blockquote[type=cite] { display: none !important; }")
            </style></head><body>\(body)</body></html>
            """
    }

    /// The site that the text of a link names, when the link goes to another one. Text that is no address says nothing.
    public static func otherSite(namedIn text: String, than url: URL) -> String? {
        // Characters nobody sees could keep an address from being taken for one.
        let text = String(String.UnicodeScalarView(text.unicodeScalars.filter { !unseen.contains($0.value) }))
        guard let target = site(of: url),
              let match = text.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: /(?i)(https?:\/\/)?((?:[\p{L}\p{N}-]+\.)+[\p{L}]{2,})(?::\d+)?(?:[\/?#]\S*)?/) else { return nil }
        let host = String(match.2)
        // "report.pdf" and "Node.js" have the form of an address too.
        if match.1 == nil, let ending = host.split(separator: ".").last, fileEndings.contains(ending.lowercased()) { return nil }
        guard let named = URL(string: "https://\(host)").flatMap(site) else { return nil }
        return named == target ? nil : host
    }
    private static let fileEndings: Set = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "csv", "ics", "zip", "jpg", "jpeg", "png", "gif", "svg", "html", "js", "ts", "json", "xml", "md", "py", "sh", "swift"]

    /// The part of an address its owner registered: "example.fi" of "mail.example.fi".
    /// shortcut: knows the usual endings of two parts, such as "co.uk". The public suffix list has all of them.
    private static func site(of url: URL) -> String? {
        guard let parts = url.host(percentEncoded: false)?.lowercased().split(separator: "."), let first = parts.first, !first.isEmpty else { return nil }
        return parts.suffix(parts.count > 2 && ["co", "com", "org", "net", "gov", "gob", "ac", "edu", "or", "ne"].contains(parts[parts.count - 2]) ? 3 : 2).joined(separator: ".")
    }

    /// Plain text as HTML, with its web addresses as links. They are looked for before anything is escaped, or the "&gt;" after one would count as part of it.
    private static func linked(_ text: String) -> String {
        var result = "", rest = text.startIndex
        for match in text.matches(of: /https?:\/\/[^\s<>"]+[^\s<>"'.,;:!?)\]]/.matchingSemantics(.unicodeScalar)) {
            let link = escape(String(match.output))
            result += escape(String(text[rest..<match.range.lowerBound])) + "<a href=\"\(link)\">\(link)</a>"
            rest = match.range.upperBound
        }
        return result + escape(String(text[rest...]))
    }

    /// The quote below a reply, in the form Gmail and Inbox Zero write it.
    public static func replyQuote(from sender: String, date: Date, html: String?, text: String?) -> String {
        """
        <div class="gmail_quote gmail_quote_container"><div class="gmail_attr">\
        On \(quoteDate(date)), \(escape(sender)) wrote:<br></div>\
        <blockquote class="gmail_quote" style="margin:0px 0px 0px 0.8ex;border-left:1px solid rgb(204,204,204);padding-left:1ex">\
        \(withoutInlineImages(content(html: html, text: text)))</blockquote></div>
        """
    }

    public static func forwardQuote(of message: Message, html: String?, text: String?) -> String {
        """
        <div class="gmail_quote gmail_quote_container"><div class="gmail_attr">---------- Forwarded message ----------<br>\
        From: \(escape(message.sender))<br>Date: \(quoteDate(message.date))<br>\
        Subject: \(escape(message.subject))<br>To: \(escape(message.recipients.joined(separator: ", ")))<br></div><br>\
        \(content(html: html, text: text))</div>
        """
    }

    private static func content(html: String?, text: String?) -> String {
        if let html, !html.isEmpty { return fragment(html) }
        return escape(text ?? "").replacingOccurrences(of: "\n", with: "<br>")
    }

    private static func quoteDate(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "EEE, d MMM yyyy 'at' H:mm"
        return format.string(from: date)
    }
}

/// "Ada Lovelace <ada@example.com>" taken apart.
public extension Address {
    /// The shortest names that tell addresses apart: what stands before the @, or the place, or all of it.
    static func shortNames(of emails: [String]) -> [String: String] {
        func names(_ part: (String) -> Substring?) -> [String: String]? {
            let all = emails.compactMap { email in part(email).map { (email, String($0)) } }
            guard all.count == emails.count, Set(all.map { $0.1.lowercased() }).count == emails.count else { return nil }
            return Dictionary(uniqueKeysWithValues: all)
        }
        return names { $0.split(separator: "@").first } ?? names { $0.split(separator: "@").last?.split(separator: ".").first }
            ?? Dictionary(emails.map { ($0, $0) }) { first, _ in first }
    }
}

public struct Address: Hashable, Sendable {
    public var name: String
    public var email: String

    public init(_ raw: String) {
        if let open = raw.lastIndex(of: "<"), let close = raw[open...].firstIndex(of: ">") {
            email = raw[raw.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            name = raw[..<open].trimmingCharacters(in: .whitespaces.union(["\""]))
        } else {
            email = raw.trimmingCharacters(in: .whitespaces)
            name = ""
        }
    }

    public var display: String { name.isEmpty ? email : name }
    /// First name or the part before the @, for tight spaces.
    public var short: String {
        name.isEmpty ? String(email.prefix { $0 != "@" }) : String(name.split(separator: " ").first ?? "")
    }

    /// Splits a header or a typed line at the commas between addresses.
    public static func list(_ line: String) -> [String] {
        var result: [String] = [], current = "", quoted = false, angled = false
        for char in line {
            switch char {
            case "\"": quoted.toggle()
            case "<" where !quoted: angled = true
            case ">" where !quoted: angled = false
            default: break
            }
            if (char == "," || char == ";" || char == "\n") && !quoted && !angled {
                result.append(current)
                current = ""
            } else { current.append(char) }
        }
        return (result + [current]).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public static func isValid(_ raw: String) -> Bool {
        Address(raw).email.wholeMatch(of: /[^@\s<>,]+@[^@\s<>,]+\.[^@\s<>,.]+/) != nil
    }
}
