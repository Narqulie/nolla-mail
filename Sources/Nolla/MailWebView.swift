import NollaCore
import SwiftUI
import WebKit

/// Shows one message. The mail's own scripts are off, the page policy blocks the network unless images are allowed,
/// nothing is stored, and every link leaves for the browser.
struct MailWebView {
    let html: String
    @Binding var height: CGFloat
    /// Finds an image inside the message by its content id.
    let inline: (String) async -> (Data, String)?
    /// What to mark in the page, and who hears how many hits there are and how far down the current one is.
    var search = Search()
    var found: (_ count: Int, _ place: Double?, Search) -> Void = { _, _, _ in }
    /// Told the address of the link under the pointer, and an empty text when there is none.
    var hover: (String) -> Void = { _ in }
    /// Follows a link, given with its text, or nil when the page would not say what was clicked.
    let open: (_ url: URL, _ text: String?) -> Void

    #if os(macOS)
    private static let fit = ""
    private static let point = """
        let hovered;
        const hover = url => { if (url !== hovered) webkit.messageHandlers.page.postMessage(hovered = url); };
        addEventListener('mouseover', event => hover(String(link(event)?.href ?? '')), true);
        root.addEventListener('mouseleave', () => hover(''));
        """
    #else
    /// A finger does not point. It presses long, which brings up a menu.
    private static let point = ""
    /// Shrinks a page that is wider than the screen, such as a newsletter, so that all of it shows. Zooming in still works.
    private static let fit = """
        if (innerWidth !== width) { width = innerWidth; body.style.zoom = ''; }
        const wide = root.scrollWidth;
        if (wide > width + 1) body.style.zoom = Math.max(0.4, width / wide * (Number(body.style.zoom) || 1));
        """
    #endif

    /// Remembers the text of the link that was clicked last, or whose menu was opened.
    /// A form hands out its field named "closest" in place of its own function, so the function is taken from the prototype.
    static let clickScript = """
        let clicked = null;
        const link = event => event.target instanceof Element ? Element.prototype.closest.call(event.target, 'a[href], area[href]') : null;
        for (const type of ['click', 'auxclick', 'contextmenu']) addEventListener(type, event => { clicked = link(event)?.innerText ?? null; }, true);
        """
    /// The text is handed over once, so that it never answers for a link that is followed later.
    static let takeClicked = "const text = clicked; clicked = null; return text"

    /// Reports the height of the page and the link under the pointer.
    /// It runs in its own script world, out of reach of the mail.
    /// Mail can hide what "document" offers behind pictures of the same name.
    static let rootScript = "const root = Object.getOwnPropertyDescriptor(Document.prototype, 'documentElement').get.call(document);\n"
    private static let measure = WKUserScript(source: rootScript + """
        const body = root.querySelector('body');
        \(clickScript)
        \(point)
        let width = 0;
        new ResizeObserver(() => {
        \(fit)
        webkit.messageHandlers.page.postMessage(Math.ceil(root.getBoundingClientRect().height));
        }).observe(root);
        \(findScript)
        """, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)

    private func makeView(_ coordinator: Coordinator) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.setURLSchemeHandler(coordinator, forURLScheme: "cid")
        config.userContentController.addUserScript(Self.measure)
        config.userContentController.add(WeakHandler(coordinator), contentWorld: .defaultClient, name: "page")
        #if os(macOS)
        let view = PassThroughWebView(frame: .zero, configuration: config)
        view.setValue(false, forKey: "drawsBackground")
        // A force click on a link would load its page to show it.
        view.allowsLinkPreview = false
        #else
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        // The conversation scrolls, not the message in it. Mail that is zoomed in can still move sideways.
        view.scrollView.bounces = false
        view.scrollView.showsVerticalScrollIndicator = false
        coordinator.follow(view.scrollView)
        #endif
        view.navigationDelegate = coordinator
        view.uiDelegate = coordinator
        view.underPageBackgroundColor = .clear
        return view
    }

    private func update(_ view: WKWebView, _ coordinator: Coordinator) {
        coordinator.parent = self
        guard coordinator.shown != html else { return coordinator.find(in: view) }
        coordinator.shown = html
        coordinator.searched = Search()
        (coordinator.arrived, coordinator.ready) = (false, false)
        coordinator.loading = true
        view.loadHTMLString(html, baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKURLSchemeHandler, WKScriptMessageHandler {
        var parent: MailWebView
        var shown: String?
        /// Only the load this view starts may go through; anything else the page tries is refused.
        var loading = false
        private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

        init(_ parent: MailWebView) { self.parent = parent }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let link = message.body as? String { return parent.hover(link) }
            guard let height = message.body as? Double, height > 0 else { return }
            pageHeight = height
            resize()
            if arrived, !ready, let view = message.webView {
                ready = true
                find(in: view)
            }
        }

        /// The page has begun to come, and its text is all here. Its pictures can take much longer.
        var arrived = false, ready = false
        /// What the page was last asked to mark.
        var searched = Search()
        func find(in view: WKWebView) {
            let search = parent.search
            guard ready, search != searched else { return }
            searched = search
            Task {
                let answer = try? await view.callAsyncJavaScript("return find(text, current)", arguments: ["text": search.text, "current": search.current ?? -1], contentWorld: .defaultClient) as? [Any]
                guard searched == search, let answer, let count = answer.first as? Int else { return }
                parent.found(count, answer.last as? Double, search)
            }
        }
        /// A page that has just come, or come again with its images or its quote, has nothing marked yet.
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { arrived = true }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            find(in: webView)
        }

        private var pageHeight = 0.0
        private func resize() {
            let height = min(pageHeight * scale, 200_000)
            if height > 0, abs(parent.height - height) > 0.5 { parent.height = height }
        }

        #if os(macOS)
        private let scale = 1.0
        #else
        /// An iPhone shrinks a page that is wider than the screen.
        private var scale: Double { Double(scroller?.zoomScale ?? 1) }
        private weak var scroller: UIScrollView?
        private var zooming: NSKeyValueObservation?

        func follow(_ view: UIScrollView) {
            scroller = view
            zooming = view.observe(\.contentSize) { [weak self] _, _ in MainActor.assumeIsolated { self?.resize() } }
        }
        #endif

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if loading, action.navigationType == .other, action.targetFrame?.isMainFrame == true {
                loading = false
                return .allow
            }
            if action.navigationType == .linkActivated { open(action.request.url, in: webView) }
            return .cancel
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if action.navigationType == .linkActivated { open(action.request.url, in: webView) }
            return nil
        }

        #if os(iOS)
        /// Shows where a link goes. The system's own preview would load the page and tell its site.
        func webView(_ webView: WKWebView, contextMenuConfigurationFor element: WKContextMenuElementInfo) async -> UIContextMenuConfiguration? {
            guard let url = element.linkURL else { return nil }
            return UIContextMenuConfiguration(identifier: nil) {
                let page = UIHostingController(rootView: Text(url.absoluteString).lineLimit(8).padding(16).frame(width: 320, alignment: .leading))
                page.preferredContentSize = page.sizeThatFits(in: CGSize(width: 320, height: 400))
                return page
            } actionProvider: { [parent] _ in
                // The address stands above, so there is nothing to ask.
                let open = UIAction(title: "Open Link", image: UIImage(systemName: "safari")) { _ in parent.open(url, "") }
                return UIMenu(children: (Self.mayOpen(url) ? [open] : []) + [
                    UIAction(title: "Copy Link", image: UIImage(systemName: "doc.on.doc")) { _ in Platform.copy(url.absoluteString) },
                ])
            }
        }

        /// A tap on the preview does not open the page either.
        func webView(_ webView: WKWebView, contextMenuForElement element: WKContextMenuElementInfo, willCommitWithAnimator animator: any UIContextMenuInteractionCommitAnimating) {}
        #endif

        /// The system can stop the process that draws the page, for example when memory is short. A page that stops it itself is not tried again.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard revived < .now - 10 else { return }
            (revived, shown) = (.now, nil)
            parent.update(webView, self)
        }
        private var revived = Date.distantPast

        private func open(_ url: URL?, in view: WKWebView) {
            guard let url, Self.mayOpen(url) else { return }
            Task {
                parent.open(url, try? await view.callAsyncJavaScript(MailWebView.takeClicked, contentWorld: .defaultClient) as? String)
            }
        }
        /// A link of another kind could start something in another app.
        private static func mayOpen(_ url: URL) -> Bool { ["http", "https", "tel", "mailto"].contains(url.scheme?.lowercased()) }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let url = task.request.url!
            let id = String(url.absoluteString.dropFirst("cid:".count)).removingPercentEncoding ?? ""
            let key = ObjectIdentifier(task)
            tasks[key] = Task {
                let found = await parent.inline(id)
                // WebKit raises an exception when a stopped task is answered.
                guard tasks.removeValue(forKey: key) != nil else { return }
                guard let (data, type) = found, type.hasPrefix("image/") else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
                task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: nil))
                task.didReceive(data)
                task.didFinish()
            }
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { tasks.removeValue(forKey: ObjectIdentifier(task))?.cancel() }
    }

    /// The content controller keeps its handlers alive, which would keep every closed message in memory.
    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: Coordinator?
        init(_ target: Coordinator) { self.target = target }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(controller, didReceive: message)
        }
    }

    #if os(macOS)
    /// The conversation scrolls, not the message in it. Wide mail can still scroll sideways.
    private final class PassThroughWebView: WKWebView {
        override func scrollWheel(with event: NSEvent) {
            if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) { super.scrollWheel(with: event) } else { nextResponder?.scrollWheel(with: event) }
        }

        /// A download would ask the link's server for a file that Nolla does not keep, and there is no new window to open.
        override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
            menu.items.removeAll { item in
                let name = item.identifier?.rawValue ?? ""
                return name.hasPrefix("WKMenuItemIdentifierDownload") || name.hasSuffix("InNewWindow")
            }
        }
    }
    #endif
}

#if os(macOS)
extension MailWebView: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> WKWebView { makeView(context.coordinator) }
    func updateNSView(_ view: WKWebView, context: Context) { update(view, context.coordinator) }
}
#else
extension MailWebView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView { makeView(context.coordinator) }
    func updateUIView(_ view: WKWebView, context: Context) { update(view, context.coordinator) }
}
#endif
