import SwiftUI
import Testing
import WebKit
@testable import Nolla
@testable import NollaCore

@Suite @MainActor struct FinderTests {
    private func page(_ html: String) async throws -> WKWebView {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        view.loadHTMLString(HTML.document(html: html, text: nil, remoteContent: false, showQuote: false), baseURL: nil)
        for _ in 0..<250 where view.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        // The page names its pictures after what the script needs, as hostile mail could.
        _ = try await view.callAsyncJavaScript("\(MailWebView.rootScript) \(MailWebView.findScript) globalThis.find = find", contentWorld: .defaultClient)
        return view
    }
    private func find(_ text: String, _ current: Int = 0, in view: WKWebView) async throws -> (count: Int, place: Double?) {
        let answer = try #require(try await view.callAsyncJavaScript("return globalThis.find(text, current)", arguments: ["text": text, "current": current], contentWorld: .defaultClient) as? [Any])
        return (try #require(answer.first as? Int), answer.last as? Double)
    }

    @Test(.timeLimit(.minutes(1))) func findsWhatTheReaderSees() async throws {
        let view = try await page("""
            <img name="createTreeWalker"><img name="documentElement"><form><input name="nodeType"><input name="localName"></form><p>Mökki <b>in</b>
               January</p><p>fire<br>wood fire&shy;wood FIRE<i>WOOD</i></p><style>p { color: red } /* january */</style>
            <div class="gmail_quote">January again</div><table><tr><td>one</td><td>two</td></tr></table><div style="height:3000px"></div><p>last january</p>
            """)
        for (text, count) in [("mökki in january", 1), ("JANUARY", 2), ("firewood", 2), ("onetwo", 0), ("one", 1), ("color", 0), ("", 0), ("  ", 0), ("again", 0), ("a", 5)] {
            #expect(try await find(text, in: view).count == count, "\(text)")
        }
        let first = try await find("january", 0, in: view), last = try await find("january", 1, in: view)
        #expect(try #require(first.place) < 0.1 && #require(last.place) > 0.9)
        #expect(try await find("january", 7, in: view).place == nil)
    }

    /// What is read ahead and what an open page counts have to agree.
    @Test(.timeLimit(.minutes(1))) func readsWhatAPageShows() async throws {
        let mail = "<img name=createTreeWalker><p>Mökki <b>sau</b>na&shy;ilta İstanbul</p><p style='display:none'>sauna</p><div class=gmail_quote>sauna</div><p>SAUNA  sauna<br>una</p>"
        let html = HTML.document(html: mail, text: nil, remoteContent: false, showQuote: false)
        let reader = PageReader(), view = try await page(mail)
        _ = await reader.text(of: HTML.document(html: nil, text: "first", remoteContent: false, showQuote: false))
        let says = await reader.text(of: html)
        for (text, count) in [("sauna", 3), ("Saunailta", 1), ("sauna sauna", 1), ("sauna una", 0), ("MÖKKI", 1), ("İ", 1), (" ", 0), ("", 0), ("a", 9)] {
            #expect(Finder.count(text, in: says) == count, "\(text)")
            #expect(try await find(text, in: view).count == count, "\(text)")
        }
    }

    /// A link is judged by its own text, or by none: never by the text of a link that was clicked before.
    @Test(.timeLimit(.minutes(1))) func aLinkAnswersOnlyForItself() async throws {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.userContentController.addUserScript(WKUserScript(source: MailWebView.clickScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 400), configuration: config)
        // As in the app, a click goes nowhere. Without this the page would leave for the link's site in the middle of the test.
        final class Stay: NSObject, WKNavigationDelegate {
            var loaded = false
            func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
                defer { loaded = true }
                return loaded ? .cancel : .allow
            }
        }
        let stay = Stay()
        view.navigationDelegate = stay
        // A field named "closest" stands in the form's way to its own function of that name.
        view.loadHTMLString(HTML.document(html: """
            <a id="fine" href="https://example.org">Click here</a><a href="https://evil.example"><span id="plain">https://mybank.fi</span></a>
            <div><a href="https://evil.example"><form id="form"><input name="closest" type="hidden">https://mybank.fi</form></a></div><p id="none">No link</p>
            """, text: nil, remoteContent: false, showQuote: false), baseURL: nil)
        for _ in 0..<250 where view.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        func text(after event: String?, on id: String) async throws -> String? {
            if let event {
                let send = "Document.prototype.querySelector.call(document, id).dispatchEvent(new MouseEvent(event, {bubbles: true, cancelable: true}))"
                _ = try? await view.callAsyncJavaScript(send, arguments: ["id": "#" + id, "event": event], contentWorld: .defaultClient)
            }
            return try await view.callAsyncJavaScript(MailWebView.takeClicked, contentWorld: .defaultClient) as? String
        }
        #expect(try await text(after: "click", on: "fine") == "Click here")
        // Nothing was clicked since, as when the link is followed from the menu of another.
        #expect(try await text(after: nil, on: "") == nil)
        #expect(try await text(after: "click", on: "plain") == "https://mybank.fi")
        _ = try await view.callAsyncJavaScript("Document.prototype.querySelector.call(document, '#fine').click()", contentWorld: .defaultClient)
        #expect(try await text(after: "click", on: "form")?.contains("mybank.fi") == true)
        #expect(try await text(after: "contextmenu", on: "plain") == "https://mybank.fi")
        #expect(try await text(after: "click", on: "none") == nil)
        withExtendedLifetime(stay) {}
    }

    /// Without a connection, "Not found" would be untrue.
    @Test func saysWhenAMessageCouldNotBeRead() {
        let finder = Finder()
        finder.messages = ["a", "b"]
        finder.open()
        finder.text = "x"
        finder.read("nothing", in: "a")
        finder.read(nil, in: "b")
        #expect(finder.status == "Not all mail could be read")
        finder.read("nothing", in: "b")
        #expect(finder.status == "Not found")
    }

    @Test func goesThroughTheConversationInOrder() {
        let finder = Finder()
        finder.messages = ["a", "b", "c"]
        finder.open()
        finder.read("", in: "a")
        finder.text = "x"
        #expect(finder.status == "Searching")
        // An open page can answer before the messages above it are read.
        finder.found(2, in: "c", for: "x")
        #expect(finder.current == nil)
        finder.read("x marks", in: "b")
        finder.found(5, in: "a", for: "old")
        #expect(finder.current == .init(message: "b", index: 0) && finder.status == "1 of 3")
        finder.go(by: 1)
        #expect(finder.current == .init(message: "c", index: 0) && finder.status == "2 of 3")
        // Images or the quote came into a page above.
        finder.found(2, in: "b", for: "x")
        #expect(finder.current?.message == "c" && finder.status == "3 of 4")
        finder.go(by: 1)
        #expect(finder.status == "4 of 4")
        // The page was loaded again with less in it.
        finder.found(1, in: "c", for: "x")
        #expect(finder.status == "3 of 3")
        finder.go(by: 1)
        #expect(finder.current == .init(message: "b", index: 0))
        finder.go(by: -1)
        // The message with the hit leaves the conversation.
        finder.messages = ["a", "b"]
        #expect(finder.current == .init(message: "b", index: 0) && finder.status == "1 of 2")
        finder.text = "marks"
        #expect(finder.status == "1 of 1")
        finder.text = "y"
        #expect(finder.status == "Not found" && finder.current == nil)
        finder.close()
        #expect(!finder.isOpen && finder.text.isEmpty && finder.texts.isEmpty)
    }
}
