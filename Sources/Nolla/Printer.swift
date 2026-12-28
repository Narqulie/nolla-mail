import NollaCore
import WebKit

/// Prints a conversation through a web view that is never shown.
final class Printer: NSObject, WKNavigationDelegate {
    private static var current: Printer?
    private let view: WKWebView
    private var loaded: CheckedContinuation<Void, Never>?
    /// Only the page this puts together may load; anywhere else the mail tries to go is refused.
    private var loading = true

    private override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 560, height: 800), configuration: config)
        super.init()
        view.navigationDelegate = self
    }

    static func print(_ thread: ThreadSummary, from window: Platform.Window?) async {
        guard let service = AppModel.shared.service else { return }
        var pages = "<h1 style=\"font:bold 20px -apple-system\">\(HTML.escape(thread.subject))</h1>"
        var images = true
        for message in thread.messages where !message.draft {
            var body = try? await service.database.storedBody(message)
            if body == nil {
                try? await service.loadBody(message)
                body = try? await service.database.storedBody(message)
            }
            guard let body else { return AppModel.shared.show(Toast(text: "A message in this conversation could not be loaded.", isError: true)) }
            images = images && AppModel.shared.allowsImages(from: message.sender)
            let head = [("From", message.sender), ("To", message.recipients.joined(separator: ", ")), ("Cc", message.cc.joined(separator: ", ")),
                        ("Date", message.date.formatted(date: .long, time: .shortened))]
                .filter { !$0.1.isEmpty }.map { "<b>\($0.0):</b> \(HTML.escape($0.1))" }.joined(separator: "<br>")
            pages += "<hr><p style=\"font:12px -apple-system\">\(head)</p><div>\(HTML.printable(await embed(body, of: message, service)))</div>"
        }
        let printer = Printer()
        current = printer
        await withCheckedContinuation { done in
            printer.loaded = done
            printer.view.loadHTMLString(HTML.document(html: pages, text: nil, remoteContent: images, showQuote: thread.messages.count == 1, forPrint: true), baseURL: nil)
        }
        await Platform.print(printer.view, title: thread.subject, from: window)
        current = nil
    }

    /// Puts images from inside the message into the page itself.
    private static func embed(_ body: NollaCore.Body, of message: Message, _ service: MailService) async -> NollaCore.Body {
        var body = body
        for file in body.attachments {
            guard let id = file.contentId, body.html?.contains("cid:\(id)") == true, file.mimeType.hasPrefix("image/"),
                  let data = try? await service.attachment(file, of: message) else { continue }
            body.html = body.html?.replacingOccurrences(of: "cid:\(id)", with: "data:\(file.mimeType);base64,\(data.base64EncodedString())")
        }
        return body
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        defer { loading = false }
        return loading ? .allow : .cancel
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?.resume(); loaded = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { loaded?.resume(); loaded = nil }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { loaded?.resume(); loaded = nil }
}
