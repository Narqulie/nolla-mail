import NollaCore
import SwiftUI

/// Looks for a text in the open conversation. Each message is a page of its own and counts its hits itself.
@Observable
final class Finder {
    /// One hit: a message, and which of its hits.
    struct Hit: Equatable { var message: String, index: Int }

    private(set) var isOpen = false
    var text = "" { didSet { if text != oldValue { (counts, current, moved) = ([:], nil, false) } } }
    /// The messages of the conversation in the order they are shown.
    @ObservationIgnored var messages: [String] = []
    private var counts: [String: Int] = [:]
    private(set) var current: Hit?
    /// The user has gone on from the first hit.
    @ObservationIgnored private var moved = false
    /// Changes when the cursor should go to the field.
    private(set) var asked = 0

    var total: Int { counts.values.reduce(0, +) }
    /// "3 of 12".
    var status: String {
        guard !text.isEmpty else { return "" }
        guard let current else { return "Not found" }
        return "\(place(of: current) + 1) of \(total)"
    }
    private func place(of hit: Hit) -> Int { messages.prefix { $0 != hit.message }.reduce(0) { $0 + (counts[$1] ?? 0) } + hit.index }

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
        (isOpen, text) = (false, "")
        #if os(macOS)
        held = nil
        #endif
    }

    /// A page has looked. Pages are ready in any order, and until the user goes on, the first hit of the conversation is the one shown.
    func found(_ count: Int, in message: String, for searched: String) {
        guard searched == text, counts[message] != count else { return }
        counts[message] = count
        if let hit = current, hit.message == message, hit.index >= count { current = nil }
        if current == nil || !moved { current = messages.first { counts[$0] ?? 0 > 0 }.map { Hit(message: $0, index: 0) } }
    }

    /// Goes to the next hit or the one before, and around at the end.
    func go(by step: Int) {
        guard total > 0, let hit = current else { return }
        moved = true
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

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: MailAction.find.icon).foregroundStyle(.secondary)
            TextField("Find in conversation", text: $finder.text).textFieldStyle(.plain).focused($focused).autocorrectionDisabled()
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
            for _ in 0..<100 where !(NSApp.keyWindow?.firstResponder is NSText) { try? await Task.sleep(for: .milliseconds(10)) }
            if !Task.isCancelled { finder.release() }
            #endif
        }
    }
}

extension MailWebView {
    /// What a page is to mark: every hit, and one of them more strongly.
    struct Search: Equatable { var text = "", current: Int? }

    /// Marks hits without a change to the page. A line break or a new block ends a word, and signs without any width are passed over.
    /// Returns how many there are, and how far down the page the current one is, from 0 to 1.
    static let findScript = """
        const find = (text, current) => {
          const fold = c => { const low = c.toLowerCase(); return low.length === c.length ? low : c; };
          const unseen = /[\\u00AD\\u034F\\u200B-\\u200F\\uFEFF]/, space = /\\s/, blocks = 'p,div,td,th,li,h1,h2,h3,h4,h5,h6,blockquote,pre,table,section,article,center,dd,dt';
          CSS.highlights.delete('nolla-find'); CSS.highlights.delete('nolla-current');
          const wanted = fold(text).replace(/\\s+/g, ' ');
          if (!wanted.trim()) return [0, null];
          const nodes = [], from = [], at = [];
          let all = '', block = null;
          const add = (c, node, offset) => {
            if (c === ' ' && all.endsWith(' ')) return;
            all += c; from.push(node); at.push(offset);
          };
          const walker = Document.prototype.createTreeWalker.call(document, root, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
          while (walker.nextNode()) {
            const node = walker.currentNode;
            if (node.nodeType === 1) { if (node.localName === 'br') add('\\n', -1, 0); continue; }
            const parent = node.parentElement;
            if (!parent || !Element.prototype.checkVisibility.call(parent)) continue;
            const now = Element.prototype.closest.call(parent, blocks);
            if (now !== block) { add('\\n', -1, 0); block = now; }
            const data = node.data, index = nodes.push(node) - 1;
            for (let i = 0; i < data.length; i++) if (!unseen.test(data[i])) add(space.test(data[i]) ? ' ' : fold(data[i]), index, i);
          }
          const every = new Highlight(), one = new Highlight();
          let count = 0, top = null;
          for (let i = all.indexOf(wanted); i >= 0; i = all.indexOf(wanted, i + wanted.length)) {
            const last = i + wanted.length - 1, range = new Range();
            if (from[i] < 0 || from[last] < 0) continue;
            range.setStart(nodes[from[i]], at[i]); range.setEnd(nodes[from[last]], at[last] + 1);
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
