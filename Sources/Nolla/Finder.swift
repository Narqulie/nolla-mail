import NollaCore
import SwiftUI
import WebKit

/// Looks for a text in the open conversation. `PageReader` reads every message, and only the one with the current hit has to be open:
/// each open message is a web process of its own, and an iPhone has no room for fifty.
@Observable
final class Finder {
    /// One hit: a message, and which of its hits.
    struct Hit: Equatable { var message: String, index: Int }

    private(set) var isOpen = false
    var text = "" {
        didSet {
            guard text != oldValue else { return }
            (moved, counts) = (false, texts.mapValues { Self.count(text, in: $0) })
            current = first
        }
    }
    /// The messages of the conversation in the order they are shown.
    @ObservationIgnored var messages: [String] = [] {
        didSet {
            for gone in Set(texts.keys).union(counts.keys).subtracting(messages) { (texts[gone], counts[gone]) = (nil, nil) }
            if !moved || current.map({ !messages.contains($0.message) }) == true { current = first }
        }
    }
    /// What the messages say, as their pages show it.
    @ObservationIgnored private(set) var texts: [String: String] = [:]
    private var counts: [String: Int] = [:]
    private(set) var current: Hit?
    /// The user has gone on from the first hit.
    @ObservationIgnored private var moved = false
    /// Changes when the cursor should go to the field.
    private(set) var asked = 0
    /// Changes with every step to a hit, also when there is only one.
    private(set) var steps = 0

    /// Not known before the messages above it have been read.
    private var first: Hit? {
        guard !text.isEmpty, let message = messages.first(where: { counts[$0] != 0 }), counts[message] != nil else { return nil }
        return Hit(message: message, index: 0)
    }
    var total: Int { counts.values.reduce(0, +) }
    /// "3 of 12".
    var status: String {
        guard !text.isEmpty else { return "" }
        guard let current else { return messages.contains { counts[$0] == nil } ? "Searching" : unreadable.isEmpty ? "Not found" : "Not all mail could be read" }
        return "\(place(of: current) + 1) of \(total)"
    }
    private func place(of hit: Hit) -> Int { messages.prefix { $0 != hit.message }.reduce(0) { $0 + (counts[$1] ?? 0) } + hit.index }

    /// Counts as `find` in the page does.
    static func count(_ wanted: String, in text: String) -> Int {
        let wanted = String(wanted.map { $0.lowercased().utf16.count == $0.utf16.count ? $0.lowercased() : String($0) }.joined()).replacing(/\s+/, with: " ")
        guard wanted != " ", !wanted.isEmpty else { return 0 }
        let all = text as NSString
        var count = 0, from = 0
        while from < all.length {
            let hit = all.range(of: wanted, options: .literal, range: NSRange(location: from, length: all.length - from))
            if hit.location == NSNotFound { break }
            (count, from) = (count + 1, NSMaxRange(hit))
        }
        return count
    }

    /// Messages that could not be fetched, for example without a connection.
    private var unreadable: Set<String> = []

    /// A message has been read, or there is no way to.
    func read(_ text: String?, in message: String) {
        guard isOpen, messages.contains(message) else { return }
        if text == nil { unreadable.insert(message) } else { unreadable.remove(message) }
        let says = text ?? ""
        texts[message] = says
        if !self.text.isEmpty { found(Self.count(self.text, in: says), in: message, for: self.text) }
    }
    /// The messages say something else now, such as a translation.
    func forget() { texts = [:] }

    #if os(macOS)
    /// Keys typed before the field has the cursor, which would act on mail otherwise. Nil when it has.
    @ObservationIgnored var held: [NSEvent]?
    /// Hands the held keys to the window again, in order and before any that came later.
    func release() {
        let keys = held ?? []
        held = nil
        for key in keys.reversed() { NSApp.postEvent(key, atStart: true) }
    }
    #endif

    func open() {
        (isOpen, asked) = (true, asked + 1)
        #if os(macOS)
        held = held ?? []
        #endif
    }
    func close() {
        (isOpen, text, texts, unreadable) = (false, "", [:], [])
        #if os(macOS)
        held = nil
        #endif
    }

    /// A page that is open has looked. It can have more than what was read, such as the mail it quotes.
    func found(_ count: Int, in message: String, for searched: String) {
        guard searched == text, counts[message] != count else { return }
        counts[message] = count
        if !moved || count == 0 && current?.message == message { current = first } else if let hit = current, hit.message == message, hit.index >= count {
            current?.index = count - 1
        }
    }

    /// Goes to the next hit or the one before, and around at the end.
    func go(by step: Int) {
        guard total > 0, let hit = current else { return }
        (moved, steps) = (true, steps + 1)
        var place = (place(of: hit) + step + total) % total
        for message in messages {
            let count = counts[message] ?? 0
            if place < count { return current = Hit(message: message, index: place) }
            place -= count
        }
    }
}

struct FindBar: View {
    @Bindable var finder: Finder
    @FocusState private var focused: Bool
    private static let prompt = "Find in conversation"
    #if os(macOS)
    /// Another field can have it until this one takes it.
    private var hasCursor: Bool { ((NSApp.keyWindow?.firstResponder as? NSText)?.delegate as? NSTextField)?.placeholderString == Self.prompt }
    #endif

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: MailAction.find.icon).foregroundStyle(.secondary)
            TextField(Self.prompt, text: $finder.text).textFieldStyle(.plain).focused($focused).autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never).submitLabel(.next)
                #else
                .onExitCommand { finder.close() }
                #endif
                .onSubmit {
                    finder.go(by: 1)
                    focused = true
                }
            Text(finder.status).font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).fixedSize()
            Button("Previous", systemImage: "chevron.up") { finder.go(by: -1) }.help("Previous (⇧⌘G)").disabled(finder.total == 0)
            Button("Next", systemImage: "chevron.down") { finder.go(by: 1) }.help("Next (⌘G)").disabled(finder.total == 0)
            Button("Close", systemImage: "xmark") { finder.close() }.help("Close (⎋)")
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
        .padding(.horizontal, 14).padding(.vertical, 9)
        // Glass would let the text of the mail through.
        .background(.thickMaterial, in: .capsule)
        .padding(.horizontal, 12).padding(.vertical, 8)
        // On the Mac a field cannot take the cursor in the pass that shows it.
        .task(id: finder.asked) {
            focused = false
            await Task.yield()
            focused = true
            #if os(macOS)
            for _ in 0..<100 where !hasCursor { try? await Task.sleep(for: .milliseconds(10)) }
            guard !Task.isCancelled else { return }
            if hasCursor { finder.release() } else { finder.held = nil }
            #endif
        }
        .onChange(of: finder.status) { if !finder.status.isEmpty { AccessibilityNotification.Announcement(finder.status).post() } }
    }
}

extension MailWebView {
    /// What a page is to mark: every hit, and one of them more strongly.
    struct Search: Equatable { var text = "", current: Int? }

    /// Marks hits without a change to the page. A line break or a new block ends a word, and signs without any width are passed over.
    /// Returns how many there are, and how far down the page the current one is, from 0 to 1.
    static let findScript = """
        const fold = c => { const low = c.toLowerCase(); return low.length === c.length ? low : c; };
        const read = () => {
          const unseen = /[\\u00AD\\u034F\\u200B-\\u200F\\uFEFF]/, space = /\\s/, blocks = 'p,div,td,th,li,h1,h2,h3,h4,h5,h6,blockquote,pre,table,section,article,center,dd,dt';
          const nodes = [], from = [], at = [];
          let all = '', last = '', block = null;
          const add = (c, node, offset) => {
            if (c === ' ' && last === ' ') return;
            all += c; last = c; from.push(node); at.push(offset);
          };
          const walker = Document.prototype.createTreeWalker.call(document, root, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
          while (walker.nextNode()) {
            const node = walker.currentNode;
            if (!(node instanceof Text)) { if (node.localName === 'br') add('\\n', -1, 0); continue; }
            const parent = node.parentElement;
            if (!parent || !Element.prototype.checkVisibility.call(parent)) continue;
            const now = Element.prototype.closest.call(parent, blocks);
            if (now !== block) { add('\\n', -1, 0); block = now; }
            const data = node.data, index = nodes.push(node) - 1;
            for (let i = 0; i < data.length; i++) if (!unseen.test(data[i])) add(space.test(data[i]) ? ' ' : fold(data[i]), index, i);
          }
          return { nodes, from, at, all };
        };
        const find = (text, current) => {
          CSS.highlights.delete('nolla-find'); CSS.highlights.delete('nolla-current');
          const wanted = Array.from(text, fold).join('').replace(/\\s+/g, ' ');
          if (!wanted.trim()) return [0, null];
          const { nodes, from, at, all } = read();
          const every = new Highlight(), one = new Highlight();
          let count = 0, top = null;
          for (let i = all.indexOf(wanted); i >= 0; i = all.indexOf(wanted, i + wanted.length)) {
            const end = i + wanted.length - 1, range = new Range();
            range.setStart(nodes[from[i]], at[i]); range.setEnd(nodes[from[end]], at[end] + 1);
            if (count++ === current) {
              one.add(range);
              const page = root.getBoundingClientRect(), box = range.getBoundingClientRect();
              top = page.height > 0 ? Math.min(1, Math.max(0, (box.top - page.top + box.height / 2) / page.height)) : 0;
            } else every.add(range);
          }
          CSS.highlights.set('nolla-find', every); CSS.highlights.set('nolla-current', one);
          return [count, top];
        };
        """
}

/// Reads mail as its page would show it, one message after the other in a page nobody sees. It fetches nothing.
final class PageReader: NSObject, WKNavigationDelegate {
    private let view: WKWebView
    private var loading = false
    private var done: CheckedContinuation<Void, Never>?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.userContentController.addUserScript(WKUserScript(source: MailWebView.rootScript + MailWebView.findScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        // Mail can hide parts of itself on a narrow page.
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: Platform.device == "iPhone" ? 390 : 700, height: 600), configuration: config)
        super.init()
        view.navigationDelegate = self
    }

    func text(of html: String) async -> String {
        await withCheckedContinuation {
            (done, loading) = ($0, true)
            view.loadHTMLString(html, baseURL: nil)
        }
        return (try? await view.callAsyncJavaScript("return read().all", contentWorld: .defaultClient) as? String) ?? ""
    }

    private func finish() {
        done?.resume()
        done = nil
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        defer { loading = false }
        return loading && action.targetFrame?.isMainFrame == true ? .allow : .cancel
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finish() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finish() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish() }
}
