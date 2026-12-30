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
        _ = try await view.callAsyncJavaScript("globalThis.root = Object.getOwnPropertyDescriptor(Document.prototype, 'documentElement').get.call(document); \(MailWebView.findScript) globalThis.find = find", contentWorld: .defaultClient)
        return view
    }
    private func find(_ text: String, _ current: Int = 0, in view: WKWebView) async throws -> (count: Int, place: Double?) {
        let answer = try #require(try await view.callAsyncJavaScript("return globalThis.find(text, current)", arguments: ["text": text, "current": current], contentWorld: .defaultClient) as? [Any])
        return (try #require(answer.first as? Int), answer.last as? Double)
    }

    @Test(.timeLimit(.minutes(1))) func findsWhatTheReaderSees() async throws {
        let view = try await page("""
            <img name="createTreeWalker"><img name="documentElement"><p>Mökki <b>in</b>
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

    @Test func goesThroughTheConversationInOrder() {
        let finder = Finder()
        finder.messages = ["a", "b", "c"]
        finder.open()
        finder.text = "x"
        #expect(finder.status == "Not found")
        // The pages answer in any order.
        finder.found(2, in: "c", for: "x")
        #expect(finder.current == .init(message: "c", index: 0) && finder.status == "1 of 2")
        finder.found(1, in: "a", for: "x")
        finder.found(5, in: "b", for: "old")
        #expect(finder.current == .init(message: "a", index: 0) && finder.status == "1 of 3")
        finder.go(by: 1)
        #expect(finder.current == .init(message: "c", index: 0) && finder.status == "2 of 3")
        finder.found(1, in: "b", for: "x")
        #expect(finder.current?.message == "c" && finder.status == "3 of 4")
        for _ in 0..<2 { finder.go(by: 1) }
        #expect(finder.status == "1 of 4")
        finder.go(by: -1)
        #expect(finder.current == .init(message: "c", index: 1) && finder.status == "4 of 4")
        // The page was loaded again with less in it.
        finder.found(0, in: "c", for: "x")
        #expect(finder.status == "1 of 2")
        finder.text = "y"
        #expect(finder.total == 0 && finder.current == nil)
        finder.close()
        #expect(!finder.isOpen && finder.text.isEmpty)
    }
}
