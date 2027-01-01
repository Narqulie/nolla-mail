import Foundation
import GRDB
import os
import Testing
@testable import Nolla
@testable import NollaCore

/// What the actions of a mail window do, and what they say when there is nothing to do.
@Suite @MainActor struct WindowTests {
    private let db: MailDatabase
    private let host = UUID().uuidString.lowercased()
    private let app: AppModel
    private let trash = #"{"changes":[{"kind":"message_patch","key":{"accountId":"a","messageId":"old"},"reference":{"conversationId":"old"},"fields":{"receivedAtMs":1,"roles":["trash"]}}],"bodies":[],"unresolved":[]}"#

    /// Two mailboxes with one label each and one in common.
    init() async throws {
        db = try MailDatabase()
        let host = host, trash = trash
        let accounts = ["a", "b"].map { Account(id: $0, email: at($0), provider: "google", disconnected: false) }
        try await db.setAccounts(accounts)
        app = AppModel(service: MailService(server: StubServer.server(host) { _, path in
            path.hasSuffix("threads") ? (200, #"{"threads":[{"messages":[{"id":"old"}]}]}"#) : path.hasSuffix("hydration") ? (200, trash) : nil
        }, database: db), accounts: accounts.map { account in
            let labels = [("only-\(account.id)", "Only \(account.id)"), ("both-\(account.id)", "Both")].map { MailLabel(id: $0.0, name: $0.1, type: "user") }
            return .init(account: account, labels: labels, splits: [], preferences: .init())
        })
    }

    private func add(_ id: String, account: String = "a", thread: String, roles: String = "\"inbox\"", from: String = "", read: Bool = true) async throws {
        let json = """
            {"kind":"message_patch","key":{"accountId":"\(account)","messageId":"\(id)"},"reference":{"accountId":"\(account)","conversationId":"\(thread)"},
            "fields":{"from":"\(from)","read":\(read),"receivedAtMs":\(MailDatabase.nowMs),"roles":[\(roles)]}}
            """
        try await db.pool.write { [db] in _ = try db.apply([JSONDecoder().decode(ProviderChange.self, from: Data(json.utf8))], bodies: [], account: account, in: $0) }
    }

    /// A window that shows a list with these conversations selected.
    private func window(_ place: Place = .mailbox(.inbox), search: String = "", select ids: String...) async throws -> WindowModel {
        let window = WindowModel(app: app)
        window.place = place
        window.searchText = search
        window.observe()
        func found() -> [ThreadID] { window.rows.map(\.id).filter { ids.contains($0.threadId) } }
        for _ in 0..<100 where found().count < ids.count { try await Task.sleep(for: .milliseconds(20)) }
        window.selection = Set(found())
        try #require(window.selectedThreads.count == ids.count)
        return window
    }

    private func changes(_ count: Int = 1) async throws -> [Waiting] {
        for _ in 0..<50 where try await waiting().count < count { try await Task.sleep(for: .milliseconds(20)) }
        return try await waiting()
    }
    private typealias Waiting = (change: Change, targets: [String])
    private func waiting() async throws -> [Waiting] {
        try await db.pool.read { try NollaCore.Operation.fetchAll($0, sql: "SELECT * FROM operation ORDER BY seq").map { ($0.change, $0.targets) } }
    }

    @Test func moveOffersOnlyWhatEveryMailboxHas() async throws {
        try await add("1", thread: "t1")
        try await add("2", account: "b", thread: "t2")
        #expect(try await window(select: "t1").labelsToMoveTo == ["Both", "Only a"])
        #expect(try await window(select: "t1", "t2").labelsToMoveTo == ["Both"])
    }

    @Test func moveToALabelTheMailboxLacksLeavesTheMailOpen() async throws {
        try await add("1", thread: "t1")
        let window = try await window(select: "t1")
        window.move(toLabel: "Only b")
        #expect(window.selection.count == 1 && app.toast?.isError == true)
        #expect(try await waiting().isEmpty)
        window.move(toLabel: "Only a")
        #expect(try await changes(2).map(\.change) == [.label(id: "only-a", present: true), .archive])
    }

    /// New mail of a muted conversation never shows in the inbox, and other mail of the same moment does.
    @Test func newMailOfAMutedConversationIsArchived() async throws {
        try await db.setLabels([MailLabel(id: "L", name: "muted conversations", type: "user"), MailLabel(id: "O", name: "Other", type: "user")], account: "a")
        func bring(_ messages: (id: String, thread: String, label: String)...) async throws -> [String] {
            let changes = try messages.map { try JSONDecoder().decode(ProviderChange.self, from: Data("""
                {"kind":"message_patch","key":{"accountId":"a","messageId":"\($0.id)"},"reference":{"conversationId":"\($0.thread)"},
                "fields":{"read":false,"receivedAtMs":1,"roles":["inbox"],"labelIds":[\($0.label)]}}
                """.utf8)) }
            let threads = Set(messages.map(\.thread))
            return try await db.pool.write { [db] in
                var told = try db.apply(changes, bodies: [], account: "a", in: $0).map(\.id)
                for thread in threads { told += try db.settle(thread, labels: ["L"], account: "a", in: $0).map(\.id) }
                return told
            }
        }
        _ = try await bring(("1", "quiet", ""), ("2", "loud", "\"O\""))
        // The label comes to a message that is here already, as when another device mutes. What is in the inbox stays there.
        #expect(try await bring(("1", "quiet", "\"L\"")).isEmpty)
        #expect(try await self.waiting().isEmpty)
        #expect(try await bring(("3", "quiet", ""), ("4", "loud", ""), ("5", "new", "")) == ["4", "5"])
        let waiting = try await waiting()
        #expect(waiting.map(\.targets) == [["3"], ["3"]] && waiting.map(\.change) == [.archive, .label(id: "L", present: true)])
        #expect(try await db.message(anyOf: ["3"], account: "a")?.inbox == false)
        // Muted mail that was put back in the inbox, on a device that sees all of it for the first time.
        #expect(try await bring(("6", "back", "\"L\""), ("7", "back", "\"L\"")).count == 2)
        #expect(try await self.waiting().count == 2)
    }

    @Test func mailOutOfSpamIsUnmuted() async throws {
        let account = Account(id: "a", email: at("a"), provider: "google", disconnected: false)
        let app = AppModel(service: MailService(server: StubServer.server(host) { _, _ in nil }, database: db),
                           accounts: [.init(account: account, labels: [MailLabel(id: "L", name: "muted conversations", type: "user")], splits: [], preferences: .init())])
        let json = #"{"kind":"message_patch","key":{"accountId":"a","messageId":"1"},"reference":{"conversationId":"t"},"fields":{"receivedAtMs":1,"roles":["spam"],"labelIds":["L"]}}"#
        try await db.pool.write { [db] in _ = try db.apply([JSONDecoder().decode(ProviderChange.self, from: Data(json.utf8))], bodies: [], account: "a", in: $0) }
        let window = WindowModel(app: app)
        window.place = .mailbox(.spam)
        window.observe()
        for _ in 0..<100 where window.threads.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        window.selection = Set(window.threads.map(\.id))
        window.run(.moveToInbox)
        #expect(try await changes(2).map(\.change).last == .label(id: "L", present: false))
    }

    @Test func mutingLabelsAndArchivesAndTheInboxUnmutes() async throws {
        let account = Account(id: "a", email: at("a"), provider: "google", disconnected: false)
        let app = AppModel(service: MailService(server: StubServer.server(host) { _, _ in nil }, database: db),
                           accounts: [.init(account: account, labels: [MailLabel(id: "L", name: MailDatabase.mutedLabel, type: "user")], splits: [], preferences: .init())])
        try await add("1", thread: "t", roles: "")
        try await add("2", thread: "t")
        func window(_ place: Place) async throws -> WindowModel {
            let window = WindowModel(app: app)
            window.place = place
            window.observe()
            for _ in 0..<100 where window.threads.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            window.selection = Set(window.threads.map(\.id))
            return window
        }
        let inbox = try await window(.mailbox(.inbox))
        #expect(inbox.title(of: .mute) == "Mute")
        inbox.run(.mute)
        let done = try await changes(2)
        #expect(done.map(\.change) == [.label(id: "L", present: true), .archive] && done.map(\.targets) == [["1", "2"], ["2"]])
        let all = try await window(.mailbox(.all))
        #expect(all.title(of: .mute) == "Unmute")
        all.run(.moveToInbox)
        #expect(try await changes(4).suffix(2).map(\.change) == [.unarchive, .label(id: "L", present: false)])
    }

    @Test func filesOfAllMailAreListed() async throws {
        func bring(_ id: String, _ roles: String, at: Int, _ files: String) async throws {
            let change = try JSONDecoder().decode(ProviderChange.self, from: Data(#"{"kind":"message_patch","key":{"accountId":"a","messageId":"\#(id)"},"reference":{"conversationId":"\#(id)"},"fields":{"subject":"About \#(id)","from":"Ada","receivedAtMs":\#(at),"roles":[\#(roles)],"hasAttachments":true}}"#.utf8))
            let body = try JSONDecoder().decode(BodyObservation.self, from: Data(#"{"key":{"accountId":"a","messageId":"\#(id)"},"html":"x","attachments":[\#(files)]}"#.utf8))
            try await db.pool.write { [db] in _ = try db.apply([change], bodies: [body], account: "a", in: $0) }
        }
        func file(_ name: String, _ type: String, inline: Bool = false) -> String { #"{"attachmentId":"\#(name)","filename":"\#(name)","mimeType":"\#(type)","size":1,"inline":\#(inline),"contentId":"c"}"# }
        try await bring("1", "", at: 1, [file("lasku.pdf", "application/octet-stream"), file("logo.png", "image/png", inline: true), file("scan.pdf", "application/pdf", inline: true)].joined(separator: ","))
        try await bring("2", "\"inbox\"", at: 2, file("photo.HEIC", "image/heic"))
        try await bring("3", "\"trash\"", at: 3, file("gone.pdf", "application/pdf"))
        for try await files in db.files(accounts: ["a"]).values(in: db.pool) {
            #expect(files.map(\.file.filename) == ["photo.HEIC", "lasku.pdf", "scan.pdf"] && files.map(\.kind) == [.image, .pdf, .pdf])
            #expect(files.filter { $0.matches("LASK") }.count == 1 && files.filter { $0.matches("about 2") }.count == 1 && files.filter { $0.matches("ada") }.count == 3)
            break
        }
        for try await files in db.files(accounts: ["b"]).values(in: db.pool) { #expect(files.isEmpty); break }
    }

    /// The command says what it will do, does that, and does not ask the server again.
    @Test(arguments: [true, false]) func autoArchiveSaysWhatItDoes(before: Bool) async throws {
        let account = Account(id: "a", email: at("a"), provider: "google", disconnected: false)
        let app = AppModel(service: MailService(server: StubServer.server(host) { _, path in
            path.hasSuffix("newsletters") ? (200, before ? #"{"searchedSenderStatus":"AUTO_ARCHIVED"}"# : "{}") : path.hasSuffix("status") ? (200, "{}") : nil
        }, database: db), accounts: [.init(account: account, labels: [], splits: [], preferences: .init())])
        try await add("1", thread: "t", from: "Shop <News\(at("shop"))>")
        let window = WindowModel(app: app, opensSelection: false)
        window.observe()
        for _ in 0..<100 where window.threads.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let start = "Auto-Archive Sender", stop = "Stop Auto-Archiving Sender"
        window.open(window.threads[0].id)
        #expect(window.title(of: .autoArchive) == start)
        await window.learnSender()
        #expect(window.title(of: .autoArchive) == (before ? stop : start))
        window.run(.autoArchive)
        for _ in 0..<100 where window.title(of: .autoArchive) == (before ? stop : start) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(window.title(of: .autoArchive) == (before ? start : stop))
        await window.learnSender()
        #expect(StubServer.requests(host).count { $0.hasSuffix("newsletters") } == 1 && StubServer.requests(host).count { $0.hasSuffix("status") } == 1)
    }

    /// The menu of a row in the list has no time to ask.
    @Test func autoArchivedSendersAreKnownBeforeAMenuOpens() async throws {
        let account = Account(id: "a", email: at("a"), provider: "google", disconnected: false)
        let filtered = #"{"newsletters":[{"name":"news\#(at("shop"))","autoArchived":{"id":"f"}},{"name":"more\#(at("shop"))"}]}"#
        let service = MailService(server: StubServer.server(host) { _, path in path.hasSuffix("newsletters") ? (200, filtered) : nil }, database: db)
        // A filter that the user made is told apart, and only for the sender asked about.
        #expect(try await service.autoArchive(of: "News\(at("shop"))", account: "a") == .filter)
        #expect(try await service.autoArchive(of: "more\(at("shop"))", account: "a") == .off)
        let app = AppModel(service: service, accounts: [.init(account: account, labels: [], splits: [], preferences: .init())])
        try await add("1", thread: "t", from: "Shop <news\(at("shop"))>")
        let window = WindowModel(app: app)
        window.observe()
        for _ in 0..<100 where window.threads.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        app.refreshSettings()
        let row = Set(window.threads.map(\.id))
        for _ in 0..<100 where window.title(of: .autoArchive, for: row) == "Auto-Archive Sender" { try await Task.sleep(for: .milliseconds(20)) }
        #expect(window.title(of: .autoArchive, for: row) == "Auto-Archived by a Filter")
        // The server would delete the filter, so nothing is sent.
        window.run(.autoArchive, on: row, shown: "Auto-Archived by a Filter")
        for _ in 0..<100 where app.toast == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(app.toast?.text.hasPrefix("A filter in your mailbox") == true && !StubServer.requests(host).contains { $0.hasSuffix("status") })
    }

    /// The server can answer while the menu is open. The name on screen counts.
    @Test(arguments: [true, false]) func autoArchiveGoesByTheNameThatWasShown(isOn: Bool) async throws {
        let account = Account(id: "a", email: at("a"), provider: "google", disconnected: false)
        let app = AppModel(service: MailService(server: StubServer.server(host) { _, path in path.hasSuffix("newsletters") ? (200, isOn ? #"{"searchedSenderStatus":"AUTO_ARCHIVED"}"# : "{}") : (200, "{}") }, database: db),
                           accounts: [.init(account: account, labels: [], splits: [], preferences: .init())])
        try await add("1", thread: "t", from: "Shop <news\(at("shop"))>")
        let window = WindowModel(app: app, opensSelection: false)
        window.observe()
        for _ in 0..<100 where window.threads.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        window.open(window.threads[0].id)
        await window.learnSender()
        window.run(.autoArchive, shown: isOn ? "Auto-Archive Sender" : "Stop Auto-Archiving Sender")
        for _ in 0..<100 where app.toast == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(app.toast?.text.hasSuffix("already.") == true && !StubServer.requests(host).contains { $0.hasSuffix("status") })
    }

    /// Used before the server has answered, it only ever does what it says, and has nothing to undo when that was so already.
    @Test func autoArchiveOfAnUnknownSenderNeverStopsIt() async throws {
        let account = Account(id: "a", email: at("a"), provider: "google", disconnected: false)
        let app = AppModel(service: MailService(server: StubServer.server(host) { _, path in path.hasSuffix("newsletters") ? (200, #"{"searchedSenderStatus":"AUTO_ARCHIVED"}"#) : nil }, database: db),
                           accounts: [.init(account: account, labels: [], splits: [], preferences: .init())])
        try await add("1", thread: "t", from: "Shop <news\(at("shop"))>")
        let window = WindowModel(app: app)
        window.observe()
        for _ in 0..<100 where window.threads.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        window.selection = Set(window.threads.map(\.id))
        window.run(.autoArchive)
        for _ in 0..<100 where app.toast == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(app.toast?.text.hasSuffix("already.") == true && app.undoTitle == nil)
        #expect(window.title(of: .autoArchive) == "Stop Auto-Archiving Sender")
        #expect(!StubServer.requests(host).contains { $0.hasSuffix("status") })
    }

    @Test func archivedMailCanBeSnoozedFromASearch() async throws {
        try await add("1", thread: "t1", roles: "")
        try await window(search: "newer_than:1d", select: "t1").snooze(until: .now + 3600)
        #expect(try await changes().map(\.targets) == [["1"]])
    }

    /// Of a conversation in the inbox, only what is there: older messages stay in the archive.
    @Test func snoozeTakesWhatIsInTheInbox() async throws {
        try await add("1", thread: "t1", roles: "")
        try await add("2", thread: "t1")
        try await window(select: "t1").snooze(until: .now + 3600)
        #expect(try await changes().map(\.targets) == [["2"]])
    }

    /// A notification can be about mail that is folded into a bundle, kept out of the tab, or in another account.
    @Test(arguments: [true, false]) func aNotificationOpensItsConversationAtOnce(onMac: Bool) async throws {
        try await add("1", thread: "t1", roles: "")
        let window = WindowModel(app: app, opensSelection: onMac)
        window.show(account: "b")
        window.searchText = "nothing"
        app.pendingThread = ThreadID(accountId: "a", threadId: "t1")
        window.takePendingThread()
        // The server cannot be reached here, and nothing waits for it.
        for _ in 0..<50 where window.openThread == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(window.openThread?.id.threadId == "t1" && app.pendingThread == nil && window.title == "Conversation")
        #expect(onMac || window.opened?.threadId == "t1")
        #expect(app.toast == nil)
    }

    /// Plain http would send the session to anyone on the way, so it is only for this computer.
    @Test(arguments: [
        ("mail.example.com", "https://mail.example.com"), (" https://mail.example.com/path?x=1#y ", "https://mail.example.com"),
        ("https://user:secret@mail.example.com:8443/", "https://mail.example.com:8443"),
        ("http://localhost:3000", "http://localhost:3000"), ("http://127.0.0.1:3000/", "http://127.0.0.1:3000"),
        ("http://mail.example.com", nil), ("http://localhost.evil.example", nil), ("http://evil.example/localhost", nil), ("http://localhost@evil.example", nil),
        ("ftp://mail.example.com", nil), ("javascript://mail.example.com", nil), ("https://", nil), ("", nil),
    ] as [(String, String?)])
    func theServerAddressThatSignInTakes(text: String, address: String?) {
        #expect(AppModel.server(from: text)?.absoluteString == address)
    }

    /// An answer can repeat a link from mail. The text of a link comes in one piece, with bold in it or without.
    @Test func aLinkInAnAnswerIsAskedAboutAsInMail() {
        let text = MarkdownView.inline("See [Click here](https://fine.example), [**mybank**.fi](https://evil.example/x) and [mybank.fi](https://mybank.fi/a)")
        let links = MarkdownView.links(in: text)
        #expect(links.map(\.text) == ["Click here", "mybank.fi", "mybank.fi"])
        #expect(links.map { LinkDoubt($0.url, text: $0.text)?.named } == [nil, "mybank.fi", nil])
        // Nothing else shows the address of a link in an answer, so the text names its site when the link does not.
        #expect(String(text.characters) == "See Click here (fine.example), mybank.fi (evil.example) and mybank.fi")
        #expect(String(MarkdownView.inline("[Write](mailto:a@b.example) or see <https://www.fine.example/a>").characters) == "Write or see https://www.fine.example/a")
    }

    @Test func aFileNameShowsItsRealEnding() {
        #expect(Preview.safeName("lasku\u{202E}fdp.app") == "laskufdp.app")
        #expect(Preview.safeName("../kesä 1:2.pdf") == "-kesä 1-2.pdf")
    }

    /// Quick Look opens the address in a web location and loads the pictures of a page.
    @Test func aFileThatCanFetchIsOnlySaved() {
        for name in ["Invoice.webloc", "a.inetloc", "a.url", "a.xhtml", "a.xht", "a.mht", "a.mhtml", "a.html", "a.svg", "a.webarchive", "a.eml", "a.app", "a.dmg", "a", "a.unheard"] {
            #expect(!Preview.canShow(name), "\(name)")
        }
        for name in ["a.pdf", "a.png", "a.txt", "a.docx", "a.md", "a.rtf", "a.csv", "a.mp3", "a.mov"] { #expect(Preview.canShow(name), "\(name)") }
    }

    @Test func aClosedWindowIsForgotten() async throws {
        try await add("1", thread: "t1")
        weak var closed: WindowModel?
        do {
            let window = try await window(select: "t1")
            window.assistant.draft = "Hello"
            #expect(window.assistant.draft == "Hello")
            closed = window
            window.stop()
        }
        for _ in 0..<50 where closed != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(closed == nil)
    }

    /// The view was drawn with an assistant that is gone. It has to hear that there is another one.
    @Test func aWindowShownAgainTakesItsNewAssistant() {
        let window = WindowModel(app: app), told = OSAllocatedUnfairLock(initialState: false)
        window.stop()
        let old = withObservationTracking { window.assistant } onChange: { told.withLock { $0 = true } }
        window.start()
        #expect(told.withLock { $0 } && window.assistant !== old && window.assistant === window.assistant)
        window.stop()
    }

    @Test func aClosedWindowStopsFollowingTheMail() async throws {
        try await add("1", thread: "t1")
        let window = try await window(select: "t1")
        window.stop()
        try await add("2", thread: "t2")
        try await Task.sleep(for: .milliseconds(200))
        // An answer of the assistant can still point the window somewhere.
        window.observe()
        try await Task.sleep(for: .milliseconds(100))
        #expect(window.threads.count == 1)
        window.start()
        for _ in 0..<50 where window.threads.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(window.threads.count == 2)
    }

    /// The account is remembered between starts, and can be gone by the next one.
    @Test func aWindowLeavesAnAccountThatIsGone() async throws {
        try await add("1", thread: "t1")
        let window = WindowModel(app: app)
        window.show(account: "gone")
        window.observe()
        for _ in 0..<100 where window.threads.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(window.accountId == nil && window.threads.count == 1)
    }

    /// The session ends on the server too, and no mail stays here. When the server ended it, the mail waits for the next sign-in.
    @Test(arguments: [true, false]) func signingOut(erases: Bool) async throws {
        try #require(app.serverURL == nil)
        try await add("1", thread: "t1")
        await app.signOut(erase: erases)
        for _ in 0..<50 where erases && !StubServer.requests(host).contains("POST sign-out") { try await Task.sleep(for: .milliseconds(20)) }
        #expect(StubServer.requests(host).contains("POST sign-out") == erases)
        #expect(try await db.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM message") } == (erases ? 0 : 1))
        #expect(app.service == nil && app.accounts.isEmpty)
    }

    /// Gmail's listing leaves the trash out, so nothing else would ever bring this message here.
    @Test func openingTheTrashAsksTheServerForItsMail() async throws {
        try await app.service?.startOffline()
        let window = WindowModel(app: app)
        for _ in 0..<2 {
            window.place = .mailbox(.trash)
            for _ in 0..<100 where window.threads.isEmpty || window.searchingServer { try await Task.sleep(for: .milliseconds(20)) }
            #expect(window.threads.map(\.id.threadId).contains("old"))
            window.place = .mailbox(.inbox)
        }
        // One question for each mailbox, not one for each visit.
        #expect(StubServer.requests(host).filter { $0 == "GET threads" }.count == 2)
        await app.service?.stop()
    }

    @Test func aSearchEndsWithItsWindowAndStartsAgainWithIt() async throws {
        try await app.service?.startOffline()
        let window = WindowModel(app: app)
        window.start()
        window.searchText = "words"
        for _ in 0..<100 where !window.searchingServer { try await Task.sleep(for: .milliseconds(20)) }
        window.stop()
        #expect(!window.searchingServer)
        // What was already on its way still arrives.
        try await Task.sleep(for: .milliseconds(200))
        let asked = StubServer.requests(host).filter { $0 == "GET threads" }.count
        window.start()
        for _ in 0..<100 where StubServer.requests(host).filter({ $0 == "GET threads" }).count == asked || window.searchingServer { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!window.searchingServer && StubServer.requests(host).filter { $0 == "GET threads" }.count > asked)
        window.stop()
        await app.service?.stop()
    }

    /// The two questions to the server do not cancel each other, and one that failed is asked again.
    @Test func aSearchAndTheTrashAskTheServerApart() async throws {
        nonisolated(unsafe) var away = true
        let service = MailService(server: StubServer.server(host + "x") { _, path in path.hasSuffix("threads") && !away ? (200, #"{"threads":[]}"#) : nil }, database: db)
        let app = AppModel(service: service, accounts: app.accounts)
        try await service.startOffline()
        let window = WindowModel(app: app)
        func settled() async throws { for _ in 0..<100 where window.searchingServer { try await Task.sleep(for: .milliseconds(20)) } }
        window.place = .mailbox(.trash)
        #expect(window.searchingServer)
        window.searchText = "words"
        #expect(!window.searchingServer)
        window.searchText = ""
        try await settled()
        #expect(window.searchFellShort)
        // Another folder does not show the notice, and does not stop a search.
        window.searchText = "words"
        window.place = .mailbox(.inbox)
        #expect(!window.searchFellShort)
        for _ in 0..<100 where !window.searchFellShort { try await Task.sleep(for: .milliseconds(20)) }
        #expect(window.searchFellShort)
        away = false
        window.searchText = ""
        window.place = .mailbox(.trash)
        #expect(window.searchingServer)
        try await settled()
        #expect(!window.searchFellShort)
        await service.stop()
    }

    /// Unsubscribing takes a while, and by then the user can be reading something else.
    @Test func archivingASendersMailLeavesOtherMailOpen() async throws {
        try await add("1", thread: "t1", from: at("news"))
        try await add("2", thread: "t2", from: at("friend"))
        let window = try await window(select: "t2")
        let news = try #require(try await db.messages(in: ThreadID(accountId: "a", threadId: "t1")).first)
        window.block(SenderPrompt(message: news, options: Unsubscribe(header: nil)), archive: true)
        #expect(try await changes().map(\.targets) == [["1"]])
        #expect(window.selection.map(\.threadId) == ["t2"])
    }

    @Test func anyMessageOfAConversationCanBeAnswered() async throws {
        try await add("1", thread: "t1")
        try await add("2", thread: "t1")
        var opened: [ComposeRequest] = []
        app.showComposer = { opened.append($0) }
        let window = try await window(select: "t1"), first = try #require(window.openThread?.messages.first)
        window.answer(first, .replyAll)
        window.run(.reply)
        #expect(opened.map(\.kind) == [.replyAll, .reply] && opened.map { $0.message?.id } == ["1", "2"])
    }

    /// A mail link can start Nolla, and then comes before the window.
    @Test func aMailLinkWaitsForTheWindow() {
        app.open(mailLink: URL(string: "mailto:ada?subject=Hi")!)
        app.open(mailLink: URL(string: "https://x.fi")!)
        var opened: [ComposeRequest] = []
        app.showComposer = { opened.append($0) }
        app.showComposer = { opened.append($0) }
        #expect(opened.map(\.subject) == ["Hi"] && opened.first?.accountId == "a" && opened.first?.to == "ada")
    }

    @Test func sharedMailWaitsUntilItIsWhole() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString), file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(SharedMail.next(in: folder) == nil)
        try Data("x".utf8).write(to: file)
        var mail = SharedMail()
        // A name is only a name, wherever it says it is.
        for name in ["a.txt", "../../a.txt"] { try mail.add(file, name: name, in: folder) }
        #expect(SharedMail.next(in: folder) == nil)
        try mail.save(in: folder)
        #expect(SharedMail.next(in: folder) == mail && mail.files == ["a.txt", "a.txt"])
        #expect(try mail.urls(in: folder).map { try String(contentsOf: $0, encoding: .utf8) } == ["x", "x"])
        #expect(mail.urls(in: folder).allSatisfy { $0.standardized.path.hasPrefix(folder.path) })
        mail.remove(from: folder)
        #expect(SharedMail.next(in: folder) == nil)
        // The ending says what a file is, so it has the right one.
        let photo = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).jpeg")
        try Data("x".utf8).write(to: photo)
        var photos = SharedMail()
        for name in ["At 12.30.15", "Beach", "a.jpg"] { try photos.add(photo, name: name, in: folder) }
        #expect(photos.files == ["At 12.30.15.jpeg", "Beach.jpeg", "a.jpg"])
    }

    /// What the system's search has to learn: new mail, changes that show there, and mail that has gone.
    @Test func spotlightHearsOfEveryChange() async throws {
        func work() async throws -> (mail: [String], gone: [String]) {
            var mail: Set<String> = [], gone: Set<String> = []
            while let batch = try await db.spotlightBatch(limit: 2) {
                mail.formUnion(batch.mail.map(\.id)); gone.formUnion(batch.gone)
                try await db.spotlightDone(batch)
            }
            return (mail.sorted(), gone.sorted())
        }
        _ = try await work()
        try await add("1", thread: "t", from: "Ada")
        try await add("2", thread: "t", from: "Bo")
        try await add("3", thread: "t", roles: "\"trash\"", from: "Cy")
        #expect(try await work() == (["1", "2"], ["a/3"]))
        // Reading changes nothing there.
        try await db.pool.write { try $0.execute(sql: "UPDATE message SET read = 1 - read, inbox = 1 - inbox, starred = 1") }
        #expect(try await db.spotlightBatch() == nil)
        try await add("1", thread: "t", roles: "\"spam\"", from: "Ada")
        try await db.pool.write { try $0.execute(sql: "DELETE FROM message WHERE id = '2'") }
        // A change that comes while a batch is on its way stays for the next.
        let batch = try #require(try await db.spotlightBatch())
        #expect(batch.mail.isEmpty && batch.gone.sorted() == ["a/1", "a/2"])
        try await add("1", thread: "t", from: "Ada")
        try await db.spotlightDone(batch)
        #expect(try await work() == (["1"], []))
        try await db.spotlightAgain()
        #expect(try await work().mail == ["1"])
        try await db.spotlightAgain(["a/1", "a/gone"])
        #expect(try await work() == (["1"], ["a/gone"]))
        let item = Spotlight.item(try #require(try await db.message(anyOf: ["1"], account: "a")))
        #expect(item.uniqueIdentifier == "a/1" && item.attributeSet.title == "(no subject)" && item.attributeSet.authorNames == ["Ada"])
        try await db.eraseAll()
        #expect(try await db.spotlightBatch() == nil)
    }

    @Test func mailFromTheSystemsSearchOpens() async throws {
        try await add("1", thread: "t1")
        app.open(spotlight: "a/1")
        for _ in 0..<100 where app.pendingThread == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(app.pendingThread == ThreadID(accountId: "a", threadId: "t1"))
        app.open(spotlight: "a/gone")
        for _ in 0..<100 where app.toast == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(app.toast?.isError == true)
        app.pendingSearch = "Ada"
        let window = WindowModel(app: app)
        window.takePendingSearch()
        #expect(window.searchText == "Ada" && app.pendingSearch == nil)
    }

    @Test func aRowIsUnreadForWhatIsInTheInbox() async throws {
        func thread() async throws -> ThreadSummary { let id = ThreadID(accountId: "a", threadId: "t"); return ThreadSummary(id: id, latest: .max, messages: try await db.messages(in: id), labelIds: []) }
        try await add("1", thread: "t", roles: "", read: false)
        #expect(try await thread().unread)
        try await add("2", thread: "t")
        #expect(try await !thread().unread)
        try await add("3", thread: "t", read: false)
        #expect(try await thread().unread)
    }

    @Test func namesOfSenders() async throws {
        for (index, name) in ["A", "B", "B", "C", "D"].enumerated() { try await add("\(index)", thread: "\(index)", from: name, read: false) }
        let mail = try await db.unread(among: ["0", "1", "2", "3", "4"], account: "a").sorted { $0.id < $1.id }
        #expect(AppModel.senders(of: mail) == "A, B and 2 others" && AppModel.senders(of: Array(mail[..<4])) == "A, B and C" && AppModel.senders(of: Array(mail[1..<3])) == "B")
    }

    @Test func moveToInboxSaysWhenThereIsNothingToMove() async throws {
        try await add("1", thread: "t1")
        let window = try await window(select: "t1")
        window.run(.moveToInbox)
        #expect(app.toast?.text == "Already in the inbox." && window.selection.count == 1)
    }

    @Test func mailThatCannotBeSnoozedStaysOpen() async throws {
        try await add("1", thread: "t1", roles: "\"trash\"")
        let window = try await window(.mailbox(.trash), select: "t1")
        window.snooze(until: .now + 3600)
        #expect(window.selection.count == 1 && app.toast?.isError == true)
        #expect(try await waiting().isEmpty)
    }
}
