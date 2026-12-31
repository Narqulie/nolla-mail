import Foundation
import GRDB
import ImageIO
import SwiftUI
import Testing
@testable import Nolla
@testable import NollaCore

func at(_ name: String) -> String { "\(name)@example.com" }

/// Keeps one draft with its files as the server does.
private final class DraftServer: @unchecked Sendable {
    enum Trouble { case none, away, loses, refuses, late }
    /// `textName` is what the draft's text answer calls it, when that is not the name in its list of files.
    struct Stored { var id = "", name: String, size = 1; var contentId: String? = nil, textName: String? = nil }
    private let lock = NSLock()
    private var stored: [Stored]
    private var trouble = Trouble.none
    private var number: Int, exists: Bool
    /// Every change of the files makes a new message of the draft.
    private var changes = 0
    private var version: String { "v\(changes)" }
    /// The server gives files ids of its own and calls the removal of an unknown one done, as Outlook does.
    private let ownIds: Bool
    /// What the list of files says of a size beyond what the draft says.
    private let drift: Int
    private let html: String
    /// What another app says of pictures in the text.
    private let marks: String
    /// Files inside an attached email. The text answer names them, and the list does not.
    private let inside: [Stored]

    /// A draft that is there already, made in another app, holds files.
    init(ownIds: Bool = false, holding files: [Stored] = [], inside: [Stored] = [], html: String = "Hi", marks: String = "inline", drift: Int = 0) {
        self.marks = marks
        (self.ownIds, self.inside, self.html, self.drift, exists) = (ownIds, inside, html, drift, !files.isEmpty)
        number = files.isEmpty ? 0 : 1
        stored = files.enumerated().map { .init(id: "f\($0)", name: $1.name, size: $1.size, contentId: $1.contentId, textName: $1.textName) }
    }

    var files: [String] { lock.withLock { stored.map(\.name).sorted() } }
    var sizes: [Int] { lock.withLock { stored.map(\.size) } }
    /// Another mail app puts these files into the draft in place of its own.
    func replace(with names: String...) { replace(with: names) }
    func replace(with names: [String]) { lock.withLock { stored = names.map { .init(id: "web-\($0)", name: $0) } } }
    var hasDraft: Bool { lock.withLock { exists } }
    private var late: (before: [Stored], file: Stored)?
    /// The file whose upload was given up arrives after all. Gmail then gets the whole draft as it was when that upload began.
    func finish() {
        lock.withLock {
            if let late { stored = (ownIds ? stored : late.before) + [late.file] }
            late = nil
        }
    }
    /// What goes wrong with files from now on. `loses` does the work and drops the answer, `late` does it at `finish`. `away` is for everything.
    func set(_ trouble: Trouble) { lock.withLock { self.trouble = trouble } }
    private var old: [Stored] = []
    func remember() { lock.withLock { old = stored } }
    /// A save that was given up ends after all, and the draft has the files of the time when it began.
    func rewind() { lock.withLock { stored = old } }
    /// Another mail app deletes the draft.
    func deleteDraft() { lock.withLock { (exists, stored) = (false, []) } }

    func answer(_ method: String, _ path: String) -> (Int, String)? {
        lock.withLock {
            if trouble == .away { return nil }
            let parts = path.split(separator: "/").map(String.init), last = parts.last ?? ""
            if last == "attachment-content" { return (200, Self.picture) }
            guard let place = parts.firstIndex(of: "drafts") else { return (404, "{}") }
            // Only a question about the draft says that it is missing. A change is just refused.
            let gone = method == "GET" ? (404, #"{"error":"Draft not found.","code":"DRAFT_NOT_FOUND"}"#) : (400, #"{"error":"Could not find this draft.","isKnownError":true}"#)
            if last == "drafts" {
                if method == "GET" { return exists ? (200, #"{"draftId":"d\#(number)","from":"","to":"\#(at("friend"))","cc":"","bcc":"","subject":"S","html":"\#(html)","attachments":[\#(texts)]}"#) : gone }
                if !exists { (number, exists) = (number + 1, true) }
                return saved
            }
            guard exists, parts.count > place + 1, parts[place + 1] == "d\(number)" else { return gone }
            if last == "attachments", method == "POST" {
                if trouble == .refuses { return (400, #"{"error":"Too much.","isKnownError":true}"#) }
                let query = StubServer.query, id = ownIds ? "own\(stored.count)-\(query["filename"]!)" : query["id"]!
                // Gmail replaces a file that comes again.
                stored.removeAll { $0.id == id }
                let file = Stored(id: id, name: query["filename"]!, size: Int(query["size"]!)!, contentId: query["contentId"])
                if trouble == .late {
                    late = (stored, file)
                    return nil
                }
                stored.append(file)
                changes += 1
                return trouble == .loses ? nil : (200, #"{"attachmentId":"\#(id)","messageId":"\#(version)"}"#)
            }
            if last == "attachments" { return (200, #"{"messageId":"\#(version)","attachments":[\#(list)]}"#) }
            if parts.contains("attachments"), method == "DELETE" {
                if trouble == .refuses { return (500, #"{"error":"Not now."}"#) }
                guard ownIds || stored.contains(where: { $0.id == last }) else { return (400, #"{"error":"This file is no longer on the draft.","isKnownError":true}"#) }
                stored.removeAll { $0.id == last }
                changes += 1
                return trouble == .loses ? nil : (200, #"{"messageId":"\#(version)"}"#)
            }
            if method == "DELETE" { (exists, stored) = (false, []) }
            return saved
        }
    }

    private var saved: (Int, String) { (200, #"{"draftId":"d\#(number)","messageId":"m\#(number)"}"#) }
    private var texts: String {
        (stored + inside).map { #"{"attachmentId":"\#($0.id)","filename":"\#($0.textName ?? $0.name)","mimeType":"image/png","size":\#($0.size),"inline":\#($0.contentId != nil && marks == "inline")\#(Self.id($0))}"# }.joined(separator: ",")
    }
    private var list: String {
        stored.map { #"{"id":"\#($0.id)","filename":"\#($0.name)","mimeType":"image/png","size":\#($0.size + drift),"disposition":"\#($0.contentId == nil ? "attachment" : marks)"\#(Self.id($0))}"# }.joined(separator: ",")
    }
    private static func id(_ file: Stored) -> String { file.contentId.map { #","contentId":"\#($0)""# } ?? "" }
    /// A picture that is text, since answers are text here.
    private static let picture = #"<svg xmlns="http://www.w3.org/2000/svg" width="9" height="9"><rect width="9" height="9"/></svg>"#
}

/// What a message window does with text when things go wrong.
@Suite @MainActor struct ComposeTests {
    private let db: MailDatabase
    private let host = UUID().uuidString.lowercased()

    init() async throws {
        db = try MailDatabase()
        try await db.setAccounts([Account(id: "a", email: "me@x.fi", provider: "google", disconnected: false)])
    }

    private func app(_ answer: @escaping StubServer.Answer) async throws -> AppModel {
        let service = MailService(server: StubServer.server(host, answer), database: db)
        try await service.startOffline()
        await service.stop()
        return AppModel(service: service)
    }

    /// The app as it knows its accounts, of which one is at Gmail.
    private func known(_ answer: @escaping StubServer.Answer) async throws -> AppModel {
        var states: [MailDatabase.AccountState] = []
        for try await now in db.accounts().values(in: db.pool) {
            states = now
            break
        }
        try #require(!states.isEmpty)
        return AppModel(service: try #require(try await app(answer).service), accounts: states)
    }

    private func unsent() async throws -> [KeptMessage] { try await db.pool.read { try MailDatabase.unsent($0) } }
    private var drafts: [String] { StubServer.requests(host).filter { $0.hasSuffix(" drafts") || $0.hasSuffix(" d1") } }

    private func written(_ app: AppModel) async -> ComposeModel {
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(accountId: "a", to: "ada@x.fi"))
        model.subject = "Letter"
        model.text = NSAttributedString(string: "Three paragraphs", attributes: RichText.base)
        return model
    }

    @Test func textWrittenOfflineComesBackAndReachesTheServerLater() async throws {
        let first = await written(try await app { _, _ in nil })
        first.keep()
        await #expect(throws: (any Error).self) { try await first.save() }
        let kept = try #require(try await unsent().first)
        #expect(kept.subject == "Letter")

        let again = ComposeModel(app: try await app { _, path in path.hasSuffix("drafts") ? (200, #"{"draftId":"d1","messageId":"m1"}"#) : (404, "{}") })
        await again.open(ComposeRequest(kept: kept))
        #expect(again.text.string == "Three paragraphs" && again.to == "ada@x.fi")
        try await again.save()
        #expect(try await unsent().isEmpty)
    }

    @Test func anImageInTheTextIsKeptToo() async throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        let offline = try await app { _, _ in nil }, model = await written(offline)
        let id = try #require(model.attachImage(png, name: "a.png", type: "image/png"))
        model.text = try #require(RichText.image(png, contentId: id))
        model.keep()
        let again = ComposeModel(app: offline)
        await again.open(ComposeRequest(kept: try #require(try await unsent().first)))
        #expect(RichText.contentIds(in: again.text) == [id])
    }

    private let draftSaved: StubServer.Answer = { method, path in
        method == "DELETE" || path.hasSuffix("drafts") || path.hasSuffix("/d1") || path.hasSuffix("attachments") ? (200, #"{"draftId":"d1","messageId":"m1","attachments":[]}"#) : (404, "{}")
    }
    private var removed: [String] { StubServer.requests(host).filter { $0.hasPrefix("DELETE") } }

    private func arrived(_ model: ComposeModel) async throws {
        func waits() -> Bool { model.files.contains { $0.state != .stored && $0.trouble == nil } }
        for _ in 0..<100 where waits() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!waits())
    }

    private func picture(_ name: String, in model: ComposeModel) throws -> NSAttributedString {
        let id = try #require(model.attachImage(Self.png, name: name, type: "image/png"))
        return try #require(RichText.image(Self.png, contentId: id))
    }

    /// Also when it is still on its way, and when the server gives it another id.
    @Test(arguments: [false, true], [false, true]) func aRemovedFileLeavesTheDraft(atOnce: Bool, ownIds: Bool) async throws {
        let server = DraftServer(ownIds: ownIds), model = await written(try await app(server.answer))
        model.attach(Data([1]), name: "keep.pdf", type: "application/pdf")
        model.attach(Data([1]), name: "wrong.pdf", type: "application/pdf")
        if !atOnce { try await arrived(model) }
        model.remove(model.attached[1])
        #expect(model.attached.map(\.name) == ["keep.pdf"])
        #expect(await model.send())
        #expect(server.files == ["keep.pdf"])
        let mail = try JSONDecoder().decode(JSON.self, from: try #require(try await db.nextOperation(account: "a")).payload)["intent"]
        #expect(mail["providerDraftId"].string == "d1")
    }

    /// Also when Nolla quit in between.
    @Test(arguments: [false, true]) func aPictureDeletedFromTheTextIsNotSent(reopened: Bool) async throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        let server = DraftServer(), app = try await app(server.answer)
        var model = await written(app)
        let id = try #require(model.attachImage(png, name: "a.png", type: "image/png"))
        model.text = try #require(RichText.image(png, contentId: id))
        model.keep()
        model.text = NSAttributedString(string: "No picture", attributes: RichText.base)
        if reopened {
            try await arrived(model)
            model.keep()
            let kept = try #require(try await unsent().first)
            model = ComposeModel(app: app)
            await model.open(ComposeRequest(kept: kept))
            #expect(model.files.count == 1)
        }
        #expect(await model.send())
        #expect(server.files.isEmpty && model.files.isEmpty)
        // With no file left, the message goes out as it is and not as the draft.
        let mail = try JSONDecoder().decode(JSON.self, from: try #require(try await db.nextOperation(account: "a")).payload)["intent"]
        #expect(mail["providerDraftId"].string == nil)
    }

    /// The window closes, or Nolla quits, before the server has taken the picture out. The message must not forget that.
    @Test(arguments: [false, true], [false, true]) func aRemovalThatIsNotDoneIsRemembered(quits: Bool, saved: Bool) async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        model.attach(Data([1]), name: "keep.pdf", type: "application/pdf")
        model.text = try picture("wrong.png", in: model)
        try await arrived(model)
        try await model.save()
        #expect(server.files == ["keep.pdf", "wrong.png"])
        model.text = NSAttributedString(string: "No picture", attributes: RichText.base)
        // Then the server has the text, and only the picture is left to do.
        if saved { try await model.save() }
        server.set(.refuses)
        model.close(saving: true)
        let atOnce = try await unsent().first
        try await Task.sleep(for: .milliseconds(300))
        let later = try await unsent().first, kept = try #require(quits ? atOnce : later)
        server.set(.none)

        let again = ComposeModel(app: app)
        await again.open(ComposeRequest(kept: kept))
        #expect(again.files.map(\.name) == ["keep.pdf"])
        #expect(await again.send())
        #expect(server.files == ["keep.pdf"])
    }

    /// The draft does not go out while a file is in it that the user took out.
    @Test func aPictureThatCannotBeRemovedStopsTheSend() async throws {
        let server = DraftServer(), model = await written(try await app(server.answer))
        model.attach(Data([1]), name: "keep.pdf", type: "application/pdf")
        model.text = try picture("wrong.png", in: model)
        try await arrived(model)
        model.text = NSAttributedString(string: "No picture", attributes: RichText.base)
        server.set(.refuses)
        #expect(await !model.send())
        #expect(await !model.send())
        server.set(.none)
        #expect(await model.send())
        #expect(server.files == ["keep.pdf"])
    }

    /// Brought back with Undo after a send that failed.
    @Test func aPictureBackInTheTextStays() async throws {
        let server = DraftServer(), model = await written(try await app(server.answer))
        let picture = try picture("a.png", in: model)
        model.attach(Data([1]), name: "keep.pdf", type: "application/pdf")
        model.text = picture
        try await arrived(model)
        model.text = NSAttributedString(string: "No picture", attributes: RichText.base)
        server.set(.refuses)
        #expect(await !model.send())
        server.set(.none)
        model.text = picture
        #expect(await model.send())
        #expect(server.files == ["a.png", "keep.pdf"])
    }

    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

    private nonisolated static let addresses = #"{"addresses":[{"email":"\#(at("main"))","isDefault":true},{"email":"\#(at("alias"))","isDefault":false}]}"#

    /// Mail to an alias is answered from it, also when the server cannot be asked at that moment.
    @Test func aReplyLeavesFromTheAliasTheMailCameTo() async throws {
        nonisolated(unsafe) var away = false
        let app = try await app { _, path in
            away ? nil : path.hasSuffix("send-as") ? (200, Self.addresses) : path.hasSuffix("signature") ? (200, #"{"signatureHtml":"<p>Signed</p>"}"#) : (404, "{}")
        }
        let mail = try await message(from: at("friend"), to: at("alias"), draft: false)
        for _ in 0..<2 {
            let model = ComposeModel(app: app)
            await model.open(ComposeRequest(kind: .reply, message: mail))
            #expect(model.sender.email == at("alias") && model.signature == "<p>Signed</p>")
            away = true
        }
    }

    /// Gmail refuses one of two requests. The signature that came is used all the same, and the next message asks again.
    @Test func aSignatureDoesNotDependOnTheAddresses() async throws {
        let model = await written(try await app { _, path in
            path.hasSuffix("signature") ? (200, #"{"signatureHtml":"<p>Ada</p>"}"#) : (429, "{}")
        })
        #expect(model.signature == "<p>Ada</p>")
        #expect(try await db.identity(account: "a") == nil)
    }

    @Test func aReplyThatMayLeaveFromTheWrongAddressAsksFirst() async throws {
        let app = try await app { _, _ in nil }, model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .reply, message: try await message(from: at("friend"), to: at("alias"), draft: false)))
        #expect(await !model.send())
        #expect(model.warning?.contains("address") == true)
        #expect(await model.send(despiteWarning: true))
    }

    /// The subject of a reply is not the user's own text, and mailing lists put their name in brackets there.
    @Test(arguments: [(ComposeRequest.Kind.reply, false), (.new, true)]) func onlyTheUsersOwnSubjectIsLookedThrough(kind: ComposeRequest.Kind, asks: Bool) async throws {
        let app = try await app { _, path in path.hasSuffix("send-as") ? (200, Self.addresses) : path.hasSuffix("signature") ? (200, "{}") : (404, "{}") }, model = ComposeModel(app: app)
        await model.open(kind == .new ? ComposeRequest(accountId: "a", to: at("friend")) : ComposeRequest(kind: kind, message: try await message(from: at("friend"), draft: false)))
        model.subject = (asks ? "" : "Re: ") + "[garden] Attachment is missing"
        model.text = NSAttributedString(string: "Thanks", attributes: RichText.base)
        #expect(await model.send() != asks)
        #expect((model.warning != nil) == asks)
    }

    /// The address replies should go to is only known to the server. The editor does not wait for it, and the send does.
    @Test func aReplyOpensBeforeTheServerSaysWhereItGoes() async throws {
        let answer = DispatchSemaphore(value: 0)
        let app = try await app { _, path in
            guard path.hasSuffix("/api/threads/t") else { return (404, "{}") }
            answer.wait()
            return (200, #"{"thread":{"messages":[{"id":"m","headers":{"reply-to":"\#(at("list"))"}}]}}"#)
        }
        let mail = try await message(from: at("friend"), draft: false)
        try await db.pool.write { [db] in try db.apply([], bodies: [BodyObservation(key: .init(accountId: "a", messageId: "m"), text: "Stored")], account: "a", in: $0) }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .replyAll, message: mail))
        #expect(model.ready && model.to == at("friend") && model.quote.contains("Stored"))
        #expect(!StubServer.requests(host).contains("POST hydration"))
        model.to += ", " + at("other")
        let first = Task { await model.send() }
        try await Task.sleep(for: .milliseconds(50))
        answer.signal()
        // The user has not seen this address yet.
        #expect(await !first.value)
        #expect(model.to == at("list") + ", " + at("other") && app.toast?.isError == true)
        #expect(await model.send())
    }

    @Test func aMailtoLinkBringsAllItAsksFor() throws {
        let request = ComposeRequest(accountId: "a", mailto: try #require(URL(string: "mailto:a%2Bb@x?Subject=Peru%20C++&body=Hei%0D%0A%C3%A4&cc=c@x&bcc=d@x&to=e@x&attach=/etc/passwd")))
        #expect([request.to, request.cc, request.bcc, request.subject, request.text] == ["a+b@x, e@x", "c@x", "d@x", "Peru C++", "Hei\nä"])
        #expect(ComposeRequest(accountId: "a", mailto: try #require(URL(string: "mailto:a@x"))).to == "a@x")
    }

    /// The address comes when the first save is done. The draft must get it too. With nothing written there is no draft to change.
    @Test(arguments: [false, true]) func aLateReplyAddressReachesTheDraft(writes: Bool) async throws {
        let answer = DispatchSemaphore(value: 0)
        let app = try await app { [draftSaved] method, path in
            guard path.hasSuffix("/api/threads/t") else { return draftSaved(method, path) }
            answer.wait()
            return (200, #"{"thread":{"messages":[{"id":"m","headers":{"reply-to":"\#(at("list"))"}}]}}"#)
        }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .reply, message: try await message(from: at("friend"), draft: false)))
        if writes {
            model.text = NSAttributedString(string: "A line", attributes: RichText.base)
            try await model.save()
        }
        answer.signal()
        for _ in 0..<100 where model.to != at("list") { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.to == at("list"))
        model.close(saving: true)
        // The copy goes when the answer to the last save is here, which takes longer on a busy Mac.
        for _ in 0..<200 where writes { if try await unsent().isEmpty { break } else { try await Task.sleep(for: .milliseconds(20)) } }
        if !writes { try await Task.sleep(for: .milliseconds(300)) }
        let stored = (StubServer.sent(host, to: "POST drafts") + StubServer.sent(host, to: "PUT d1")).compactMap { $0["content"]["to"].string }
        #expect(stored.last == (writes ? at("list") : nil))
        #expect(try await unsent().isEmpty)
    }

    /// On a bad connection the sender's own address has to do, as it does without one.
    @Test func sendDoesNotWaitLongForTheReplyAddress() async throws {
        let answer = DispatchSemaphore(value: 0)
        let app = try await app { _, path in
            if path.hasSuffix("/api/threads/t") { answer.wait() }
            return (404, "{}")
        }
        let model = ComposeModel(app: app)
        model.patience = .milliseconds(100)
        await model.open(ComposeRequest(kind: .reply, message: try await message(from: at("friend"), draft: false)))
        var sent: Bool?
        let sending = Task { sent = await model.send() }
        try await Task.sleep(for: .milliseconds(20))
        #expect(model.note == "Checking where replies go")
        for _ in 0..<100 where sent == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(sent == true && model.to == at("friend"))
        answer.signal()
        await sending.value
    }

    @Test func theSameReplyAddressInAnotherFormChangesNothing() async throws {
        let app = try await app { _, path in
            path.hasSuffix("/api/threads/t") ? (200, #"{"thread":{"messages":[{"id":"m","headers":{"reply-to":"\#(at("friend"))"}}]}}"#) : (404, "{}")
        }
        let sender = "Friend <\(at("friend"))>", model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .reply, message: try await message(from: sender, draft: false)))
        #expect(await model.send() && model.to == sender)
    }

    /// A refusal is an answer: nothing was scheduled, so there is nothing to look for.
    @Test func aRefusalOfSendLaterIsNotCalledUnclear() async throws {
        let app = try await app { [draftSaved] method, path in
            path.hasSuffix("scheduled-emails") ? (400, #"{"error":"Too far ahead.","isKnownError":true}"#) : draftSaved(method, path)
        }
        let model = await written(app)
        model.sendAt = .now + 3600
        for _ in 0..<2 {
            #expect(await !model.send())
            #expect(app.toast?.text == "Too far ahead.")
        }
    }

    private func twoAccounts(_ answer: @escaping StubServer.Answer) async throws -> AppModel {
        let accounts = ["a", "b"].map { Account(id: $0, email: at($0), provider: "google", disconnected: false) }
        try await db.setAccounts(accounts)
        let service = try #require(try await app(answer).service)
        return AppModel(service: service, accounts: accounts.map { .init(account: $0, labels: [], splits: [], preferences: .init()) })
    }

    /// From can change after the draft is saved. The draft moves along, also when a save is on its way.
    @Test(arguments: [false, true]) func aDraftMovesToTheAccountItIsSentFrom(whileSaving: Bool) async throws {
        nonisolated(unsafe) var made = 0
        let model = await written(try await twoAccounts { method, path in
            if method != "POST", let id = path.firstMatch(of: /\/d(\d)$/)?.1 { return (200, #"{"draftId":"d\#(id)","messageId":"m\#(id)"}"#) }
            guard path.hasSuffix("drafts") else { return (404, "{}") }
            made += 1
            if whileSaving { Thread.sleep(forTimeInterval: 0.2) }
            let id = StubServer.account == "a" ? 1 : 2
            return (200, #"{"draftId":"d\#(id)","messageId":"m\#(id)"}"#)
        })
        let first = Task { try await model.save() }
        if whileSaving { for _ in 0..<100 where made == 0 { try await Task.sleep(for: .milliseconds(10)) } } else { try await first.value }
        #expect(model.senders.map(\.accountId) == ["a", "b"])
        model.sender = .init(accountId: "b", email: at("b"))
        try await first.value
        #expect(try await unsent().map(\.accountId) == ["b"])
        try await model.save()
        for _ in 0..<50 where removed.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(removed == ["DELETE d1"] && made == 2, "\(made) \(StubServer.requests(host))")
        #expect(await model.send())
        #expect(try await db.nextOperation(account: "a") == nil)
        #expect(try await db.nextOperation(account: "b")?.targets == ["m2"])
    }

    /// A file lives in the draft, so the message stays where the draft is.
    @Test func aMessageWithAFileStaysInItsAccount() async throws {
        let model = await written(try await twoAccounts(draftSaved))
        model.attach(Data([1]), name: "a.pdf", type: "application/pdf")
        #expect(model.senders.map(\.accountId) == ["a"])
    }

    /// Two windows with the same draft would each save over the other.
    @Test func aDraftHasOneWindow() async throws {
        let app = try await app { method, path in
            path.hasSuffix("drafts") && method == "GET" ? (200, #"{"draftId":"d1","from":"","to":"","cc":"","bcc":"","subject":"S","html":"Hi","attachments":[]}"#) : (404, "{}")
        }
        var opened = 0, shown = 0
        app.showComposer = { _ in opened += 1 }
        let request = ComposeRequest(kind: .draft, message: try await message()), model = ComposeModel(app: app)
        model.bringForward = { shown += 1 }
        app.composing.append(model)
        // A double click asks twice before the draft has loaded.
        let loading = Task { await model.open(request) }
        await Task.yield()
        #expect(!model.ready)
        app.openComposer(request)
        #expect(opened == 0 && shown == 1)
        await loading.value
        app.openComposer(ComposeRequest(kind: .draft, message: try #require(request.message)))
        #expect(opened == 0 && shown == 2)
        // Its window is gone, though the last save may still run.
        model.close(saving: true)
        app.openComposer(request)
        #expect(opened == 1 && shown == 2)
    }

    /// The editor knows only simple styles, so a signature must not pass through it.
    @Test(arguments: ["", #"<br><div class=\"gmail_quote\">Older</div>"#]) func aReopenedDraftKeepsItsSignature(quote: String) async throws {
        let signed = #"<table><tr><td><img src=\"https://x/logo.png\">Ada</td></tr></table>"#
        let model = ComposeModel(app: try await app { method, path in
            path.hasSuffix("signature") ? (200, #"{"signatureHtml":"\#(signed)"}"#) : path.hasSuffix("send-as") ? (200, #"{"addresses":[]}"#)
                : path.hasSuffix("drafts") ? (200, #"{"draftId":"d1","from":"","to":"","cc":"","bcc":"","subject":"S","html":"<div>Hello</div><br>\#(signed)\#(quote)","attachments":[]}"#)
                : path.hasSuffix("attachments") ? (200, #"{"attachments":[]}"#) : (404, "{}")
        })
        await model.open(ComposeRequest(kind: .draft, message: try await message()))
        #expect(model.text.string == "Hello" && model.signature == signed.replacingOccurrences(of: "\\", with: ""))
        #expect(model.quote.isEmpty == quote.isEmpty)
    }

    /// The draft was saved while there was a connection. The message carries all of itself, so it can wait in the queue.
    @Test func aSavedMessageIsQueuedWithoutAConnection() async throws {
        nonisolated(unsafe) var away = false
        let model = await written(try await app { [draftSaved] method, path in away ? nil : draftSaved(method, path) })
        try await model.save()
        away = true
        #expect(await model.send())
        let mail = try JSONDecoder().decode(JSON.self, from: try #require(try await db.nextOperation(account: "a")).payload)["intent"]
        #expect(mail["html"].string?.contains("Three paragraphs") == true && mail["replacesDraftOfSession"].string == model.sessionId)
    }

    @Test func aSavedMessageWithAFileIsNotQueuedWithoutAConnection() async throws {
        nonisolated(unsafe) var away = false
        let model = await written(try await app { [draftSaved] method, path in away ? nil : draftSaved(method, path) })
        model.attach(Data([1]), name: "a.pdf", type: "application/pdf")
        try await model.save()
        away = true
        #expect(await !model.send())
        #expect(try await db.nextOperation(account: "a") == nil)
    }

    /// The answer to the first try is lost. The server takes a second one with the same id for the same job.
    @Test func sendingLaterTwiceIsOneJob() async throws {
        nonisolated(unsafe) var tries = 0
        let model = await written(try await app { [draftSaved] method, path in
            guard path.hasSuffix("scheduled-emails") else { return draftSaved(method, path) }
            tries += 1
            return tries == 1 ? (URLError.Code.timedOut.rawValue, "") : tries == 2 ? (400, #"{"error":"Already used.","isKnownError":true}"#) : (200, #"{"id":"s1"}"#)
        })
        func ids() -> [String?] { StubServer.sent(host, to: "POST scheduled-emails").map { $0["clientMutationId"].string } }
        model.sendAt = .now + 3600
        #expect(await !model.send())
        #expect(await !model.send())
        #expect(ids().count == 2 && ids()[0] == ids()[1])
        // The user has been told to look first. From here on it is a new job.
        #expect(await model.send())
        #expect(ids()[2] != ids()[1])
        model.sendAt = .now + 7200
        #expect(await model.send())
        #expect(Set(ids()).count == 3)
    }

    /// Another mail app can mark a picture as part of a text that does not show it, and a signature has pictures of its own.
    @Test(arguments: [false, true]) func picturesNollaDidNotPutInTheTextStay(sends: Bool) async throws {
        let signed = #"<img src=\"cid:logo\">Ada"#
        let app = try await app { [draftSaved] method, path in
            path.hasSuffix("signature") ? (200, #"{"signatureHtml":"\#(signed)"}"#) : path.hasSuffix("send-as") ? (200, #"{"addresses":[]}"#)
                : path.hasSuffix("attachment-content") ? (200, "x")
                : path.hasSuffix("attachments") ? (200, #"{"attachments":[{"id":"1","filename":"a.png","mimeType":"image/png","size":1,"disposition":"inline","contentId":"pic"},{"id":"2","filename":"logo.png","mimeType":"image/png","size":1,"disposition":"inline","contentId":"logo"}]}"#)
                : path.hasSuffix("drafts") && method == "GET" ? (200, #"{"draftId":"d1","from":"","to":"\#(at("friend"))","cc":"","bcc":"","subject":"S","html":"Hi<br>\#(signed)","attachments":[{"attachmentId":"x","filename":"a.png","mimeType":"image/png","size":1,"inline":true,"contentId":"pic"},{"attachmentId":"y","filename":"logo.png","mimeType":"image/png","size":1,"inline":true,"contentId":"logo"}]}"#)
                : draftSaved(method, path)
        }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .draft, message: try await message()))
        #expect(model.signature.contains("logo"))
        if sends { #expect(await model.send()) } else {
            model.close(saving: true)
            try await Task.sleep(for: .milliseconds(200))
            // Nothing was changed, so nothing is saved either.
            #expect(!StubServer.requests(host).contains { $0.hasPrefix("PUT") })
        }
        #expect(removed.isEmpty && model.files.count == 2)
    }

    /// The server did what it was asked, and nobody heard. Asking again is refused, which is no reason to stop the send.
    @Test(arguments: [false, true]) func aRemovalWhoseAnswerIsLostIsDone(isPicture: Bool) async throws {
        let server = DraftServer(), model = await written(try await app(server.answer))
        model.attach(Data([1]), name: "keep.pdf", type: "application/pdf")
        if isPicture { model.text = try picture("wrong.png", in: model) } else { model.attach(Data([1]), name: "wrong.pdf", type: "application/pdf") }
        try await arrived(model)
        server.set(.loses)
        if isPicture { model.text = NSAttributedString(string: "No picture", attributes: RichText.base) } else { model.remove(model.attached[1]) }
        #expect(await model.send())
        #expect(server.files == ["keep.pdf"])
    }

    /// The server keeps the sender a draft has when it is not told another one.
    @Test func aDraftGoesBackToTheMainAddress() async throws {
        let server = DraftServer()
        let model = await written(try await app { method, path in path.hasSuffix("send-as") ? (200, Self.addresses) : server.answer(method, path) })
        model.sender = .init(accountId: "a", email: at("alias"))
        try await model.save()
        #expect(StubServer.sent(host, to: "POST drafts").last?["content"]["from"].string == at("alias"))
        model.sender = .init(accountId: "a", email: at("main"))
        model.attach(Data([1]), name: "a", type: "application/pdf")
        #expect(await model.send())
        #expect(StubServer.sent(host, to: "PUT d1").last?["content"]["from"].string == at("main"))
        #expect(try await queued()?["from"].string == at("main"))
    }

    /// The window is closed while Send still asks where replies go. Nobody would see a question in it.
    @Test(arguments: [false, true]) func aSendThatStopsAfterItsWindowClosedSaysSo(offline: Bool) async throws {
        let answer = DispatchSemaphore(value: 0), server = DraftServer()
        let app = try await app { method, path in
            guard path.hasSuffix("/api/threads/t") else { return server.answer(method, path) }
            answer.wait()
            return (404, "{}")
        }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .reply, message: try await message(from: at("friend"), draft: false)))
        model.text = NSAttributedString(string: "See the attached file", attributes: RichText.base)
        let sending = Task { await model.send() }
        for _ in 0..<100 where !model.sending { try await Task.sleep(for: .milliseconds(10)) }
        if offline { server.set(.away) }
        model.close(saving: true)
        answer.signal()
        #expect(await !sending.value)
        #expect(model.warning == nil && says(app, offline ? "It is only on this" : "It is in Drafts"))
        #expect(try await queued() == nil)
    }

    /// Nobody could say which address the mail had come to. That is asked again when the message is, and not taken for the main one.
    @Test func aKeptReplyFindsItsAliasLater() async throws {
        nonisolated(unsafe) var away = true
        let app = try await app { _, path in
            away ? nil : path.hasSuffix("send-as") ? (200, Self.addresses) : path.hasSuffix("signature") ? (200, #"{"signatureHtml":"<p>Signed</p>"}"#) : (404, "{}")
        }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .reply, message: try await message(from: at("friend"), to: at("alias"), draft: false)))
        model.text = NSAttributedString(string: "Yes", attributes: RichText.base)
        model.close(saving: true)
        #expect(await !(try reopened(app)).send())
        away = false
        let again = try await reopened(app)
        #expect(again.sender.email == at("alias") && again.signature == "<p>Signed</p>")
    }

    /// The draft was gone, and the message moves on while the next one is being made. That one must not stay behind.
    @Test func aSecondDraftDoesNotStayInTheFirstAccount() async throws {
        let first = DraftServer(), second = DraftServer(), moved = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var made = 0
        let model = await written(try await twoAccounts { method, path in
            guard StubServer.account == "a" else { return second.answer(method, path) }
            if method == "POST", path.hasSuffix("drafts") {
                made += 1
                if made == 2 { moved.wait() }
            }
            return first.answer(method, path)
        })
        try await model.save()
        first.deleteDraft()
        model.subject = "Changed"
        let saving = Task { try? await model.save() }
        for _ in 0..<100 where made < 2 { try await Task.sleep(for: .milliseconds(10)) }
        model.sender = .init(accountId: "b", email: at("b"))
        moved.signal()
        await saving.value
        try await model.save()
        for _ in 0..<100 where first.hasDraft { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!first.hasDraft && second.hasDraft)
        #expect(await model.send())
        #expect(try await queued() == nil)
        #expect(try await db.nextOperation(account: "b") != nil)
    }

    // MARK: Signatures

    private static func choice(_ source: SignatureChoice.Source, own: String = "<div>Own</div>", onReplies: Bool = true) -> SignatureChoice {
        var choice = SignatureChoice()
        (choice.source, choice.own, choice.onReplies) = (source, own, onReplies)
        return choice
    }

    private nonisolated static let signing: StubServer.Answer = { _, path in
        path.hasSuffix("signature") ? (200, #"{"signatureHtml":"<p>Server</p>"}"#)
            : path.hasSuffix("send-as") ? (200, #"{"addresses":[{"email":"\#(at("main"))","isDefault":true,"signature":"<p>Main</p>"},{"email":"\#(at("alias"))","isDefault":false,"signature":"<p>Alias</p>"}]}"#) : (404, "{}")
    }

    @Test func aSignatureChoiceStaysWithItsMailboxUntilSignOut() async throws {
        #expect(try await db.signatureChoice(account: "a") == SignatureChoice())
        let chosen = Self.choice(.own, onReplies: false)
        try await db.setSignatureChoice(chosen, account: "a")
        try await db.setAccounts([Account(id: "a", email: at("new"), provider: "google", disconnected: false)])
        let app = try await app { _, _ in nil }
        #expect(await app.lossAtSignOut() == " You would lose 1 signature written on this Mac.")
        await app.signOut(erase: false)
        #expect(try await db.signatureChoice(account: "a") == chosen)
        try await db.eraseAll()
        #expect(try await db.signatureChoice(account: "a") == SignatureChoice())
    }

    /// The server's signature is one per address. One written here, or none, is for the whole mailbox.
    @Test(arguments: [(SignatureChoice.Source.server, "<p>Server</p>", "<p>Alias</p>"), (.own, "<div>Own</div>", "<div>Own</div>"), (.none, "", "")])
    func aMessageIsSignedAsChosen(source: SignatureChoice.Source, main: String, alias: String) async throws {
        try await db.setSignatureChoice(Self.choice(source), account: "a")
        let model = await written(try await app(Self.signing))
        #expect(model.signature == main)
        model.sender = .init(accountId: "a", email: at("alias"))
        #expect(model.signature == alias)
    }

    @Test(arguments: [ComposeRequest.Kind.reply, .replyAll, .forward]) func repliesCanGoWithoutASignature(kind: ComposeRequest.Kind) async throws {
        try await db.setSignatureChoice(Self.choice(.own, onReplies: false), account: "a")
        let app = try await app(Self.signing), mail = try await message(from: at("friend"), draft: false)
        _ = try await db.pool.write { [db] in try db.apply([], bodies: [BodyObservation(key: .init(accountId: "a", messageId: "m"), text: "Stored")], account: "a", in: $0) }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: kind, message: mail))
        #expect(model.ready && model.signature.isEmpty)
        model.sender = .init(accountId: "a", email: at("alias"))
        #expect(model.signature.isEmpty)
        #expect(await written(app).signature == "<div>Own</div>")
    }

    @Test func fromAnotherMailboxSignsAsThatOneDoes() async throws {
        let app = try await twoAccounts(Self.signing)
        try await db.setSignatureChoice(Self.choice(.own, own: "<div>A</div>"), account: "a")
        try await db.setSignatureChoice(Self.choice(.own, own: "<div>B</div>"), account: "b")
        let model = await written(app)
        #expect(model.signature == "<div>A</div>")
        model.sender = .init(accountId: "b", email: at("b"))
        for _ in 0..<100 where model.signature != "<div>B</div>" { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.signature == "<div>B</div>" && model.signatureChoice.own == "<div>B</div>")
    }

    /// Also after the mailbox has gone back to the server's signature. A draft that answers says so only by its quote.
    @Test(arguments: [SignatureChoice.Source.own, .server], ["", #"<br><div class=\"gmail_quote\">Older</div>"#])
    func aReopenedDraftKeepsTheOwnSignature(source: SignatureChoice.Source, quote: String) async throws {
        let own = "<div>--</div><div><br></div><div><b>Ada</b></div>"
        try await db.setSignatureChoice(Self.choice(source, own: own, onReplies: false), account: "a")
        let model = ComposeModel(app: try await app { method, path in
            path.hasSuffix("drafts") ? (200, #"{"draftId":"d1","from":"","to":"","cc":"","bcc":"","subject":"S","html":"<div>Hello</div><br>\#(own)\#(quote)","attachments":[]}"#)
                : path.hasSuffix("attachments") ? (200, #"{"attachments":[]}"#) : Self.signing(method, path)
        })
        await model.open(ComposeRequest(kind: .draft, message: try await message()))
        #expect(model.text.string == "Hello" && model.signature == own)
        model.sender = .init(accountId: "a", email: at("alias"))
        #expect(model.signature.isEmpty == !quote.isEmpty)
    }

    @Test func aKeptMessageKeepsTheSignatureItHad() async throws {
        try await db.setSignatureChoice(Self.choice(.own, own: "<div>Before</div>"), account: "a")
        let app = try await app(Self.signing)
        await written(app).keep()
        try await db.setSignatureChoice(Self.choice(.own, own: "<div>After</div>"), account: "a")
        #expect(try await reopened(app).signature == "<div>Before</div>")
    }

    // MARK: Files of a message

    private func open(_ app: AppModel) async throws -> ComposeModel {
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .draft, message: try await message()))
        try #require(model.ready)
        return model
    }
    private func reopened(_ app: AppModel) async throws -> ComposeModel {
        let kept = try #require(try await unsent().first), model = ComposeModel(app: app)
        await model.open(ComposeRequest(kept: kept))
        try #require(model.ready)
        return model
    }
    /// What the user is told.
    private func says(_ app: AppModel, _ text: String) -> Bool { app.toast?.text.contains(text) == true }
    /// A message with one draft as 0.2.0 would have kept it.
    private func reopened(_ app: AppModel, files: [[String: Any]]) async throws -> ComposeModel {
        let first = try await open(app)
        first.subject = "Newer"
        first.keep()
        let kept = try #require(try await unsent().first), model = ComposeModel(app: app)
        var content = try #require(try JSONSerialization.jsonObject(with: kept.content) as? [String: Any])
        (content["files"], content["pictures"]) = (files, nil)
        await model.open(ComposeRequest(kept: KeptMessage(id: kept.id, accountId: kept.accountId, subject: kept.subject, content: try JSONSerialization.data(withJSONObject: content))))
        try #require(model.ready)
        return model
    }
    private var uploads: Int { StubServer.requests(host).filter { $0 == "POST attachments" }.count }
    private func queued() async throws -> JSON? {
        try await db.nextOperation(account: "a").map { try JSONDecoder().decode(JSON.self, from: $0.payload)["intent"] }
    }

    /// The window shows it, so it goes along, or nothing goes.
    @Test(arguments: [false, true]) func aFileThatDidNotArriveIsSentAgain(isPicture: Bool) async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        try await model.save()
        server.set(.away)
        if isPicture { model.text = try picture("a", in: model) } else { model.attach(Data([1]), name: "a", type: "application/pdf") }
        try await arrived(model)
        #expect(model.files.map(\.name) == ["a"])
        #expect(await !model.send())
        #expect(says(app, "a is not attached yet"))
        server.set(.none)
        #expect(await model.send())
        #expect(server.files == ["a"])
    }

    /// Text that carries itself does not need the connection, whatever became of a file that is not wanted any more.
    @Test func afterAFailedFileIsRemovedTheTextIsQueued() async throws {
        let server = DraftServer(), model = await written(try await app(server.answer))
        try await model.save()
        server.set(.away)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        model.attached.first.map(model.remove)
        #expect(await model.send())
        let mail = try #require(try await queued())
        #expect(mail["html"].string?.contains("Three paragraphs") == true && mail["providerDraftId"].string == nil)
    }

    /// The server took a file, and nobody heard. Outlook also gave it another id than Nolla did.
    @Test(arguments: [false, true], [false, true]) func aFileThatArrivedUnheardGoesAlongOnce(ownIds: Bool, removed: Bool) async throws {
        let server = DraftServer(ownIds: ownIds), app = try await app(server.answer), model = await written(app)
        model.attach(Data([1]), name: "keep", type: "application/pdf")
        try await arrived(model)
        server.set(.loses)
        model.attach(Data([1, 2]), name: "unheard", type: "application/pdf")
        try await arrived(model)
        #expect(server.files == ["keep", "unheard"] && model.files.map(\.name) == ["keep", "unheard"])
        if removed { model.attached.first { $0.name == "unheard" }.map(model.remove) }
        server.set(.none)
        if ownIds, removed {
            // Only its name says that it is the removed one, and it could be a file of another app.
            #expect(await !model.send())
            #expect(server.files == ["keep", "unheard"] && says(app, "unheard is in the draft and not in this message"))
        }
        #expect(await model.send())
        #expect(server.files == (removed ? ["keep"] : ["keep", "unheard"]))
    }

    /// A refusal says why, and only the user makes Nolla ask again.
    @Test func aRefusedFileIsNotSentAgainByItself() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        server.set(.refuses)
        for name in ["a", "b"] { model.attach(Data([1]), name: name, type: "application/pdf") }
        // Nothing goes on after the first refusal, so neither file may look as if it were on its way.
        try await arrived(model)
        try await Task.sleep(for: .milliseconds(200))
        #expect(uploads == 1 && model.attached.map(\.name) == ["a", "b"])
        #expect(await !model.send())
        #expect(uploads == 2 && says(app, "Too much."))
        #expect(try await queued() == nil)
    }

    @Test func aFileThatCannotBeRemovedStopsTheSend() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        for name in ["keep", "wrong"] { model.attach(Data([1]), name: name, type: "application/pdf") }
        try await arrived(model)
        server.set(.refuses)
        model.remove(model.attached[1])
        for _ in 0..<2 {
            #expect(await !model.send())
            // The window does not list it, so the sentence has to name it.
            #expect(model.attached.map(\.name) == ["keep"] && says(app, "wrong, which you removed"))
        }
        #expect(try await queued() == nil)
        server.set(.none)
        #expect(await model.send())
        #expect(server.files == ["keep"])
    }

    /// Nolla knows the files of a draft from elsewhere only by name and size. A lost answer must not make it take another one.
    @Test(arguments: [[1, 2, 3], [3, 3, 3]]) func aFileOfAnOpenedDraftIsRemovedOnce(sizes: [Int]) async throws {
        let server = DraftServer(holding: zip(["a", "a", "b"], sizes).map { .init(name: $0, size: $1) }), model = try await open(try await app(server.answer))
        server.set(.loses)
        model.remove(model.attached[0])
        for _ in 0..<50 where server.files.count == 3 { try await Task.sleep(for: .milliseconds(20)) }
        server.set(.none)
        #expect(await model.send())
        #expect(server.files == ["a", "b"] && server.sizes == [sizes[1], sizes[2]])
        #expect(model.attached.map(\.name) == ["a", "b"])
    }

    /// 0.2.0 kept no ids of files. Two have that name, and neither has the size, so nobody can say which one to take.
    @Test func aFileThatCouldBeEitherOfTwoIsNotGuessed() async throws {
        let server = DraftServer(holding: [.init(name: "a", size: 1), .init(name: "a", size: 2), .init(name: "b", size: 3)], drift: 10)
        let app = try await app(server.answer)
        let model = try await reopened(app, files: [["name": "a", "size": 1], ["name": "a", "size": 2], ["name": "b", "size": 3]])
        for _ in 0..<2 {
            #expect(await !model.send())
            #expect(server.files == ["a", "a", "b"] && says(app, "a is not attached yet"))
        }
        model.remove(model.attached[0])
        #expect(await !model.send())
        #expect(server.files == ["a", "a", "b"] && says(app, "The draft has more than one file of this name."))
    }

    /// The window closes without a connection, or Nolla quits, and the message is opened again with or without one.
    @Test(arguments: [false, true], [(false, false), (false, true), (true, false), (true, true)])
    func aRemovedFileStaysRemovedWhenTheMessageIsOpenedAgain(opened: Bool, how: (other: Bool, offline: Bool)) async throws {
        let holding: [DraftServer.Stored] = how.other ? [.init(name: "wrong"), .init(name: "keep")] : [.init(name: "wrong")]
        let server = DraftServer(holding: opened ? holding : []), app = try await app(server.answer)
        let model = opened ? try await open(app) : await written(app)
        if !opened { for file in holding { model.attach(Data([1]), name: file.name, type: "application/pdf") } }
        try await arrived(model)
        server.set(.away)
        model.remove(model.attached[0])
        model.close(saving: true)
        try await Task.sleep(for: .milliseconds(100))
        if !how.offline { server.set(.none) }
        let again = try await reopened(app)
        try await Task.sleep(for: .milliseconds(100))
        #expect(again.attached.map(\.name) == (how.other ? ["keep"] : []))
        server.set(.none)
        #expect(await again.send())
        #expect(server.files == (how.other ? ["keep"] : []))
    }

    /// Nolla quit before the file was there, and its bytes are gone. The user has to hear that.
    @Test(arguments: [false, true]) func aFileLostByQuittingIsMentioned(hasDraft: Bool) async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        if hasDraft { try await model.save() }
        server.set(.away)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        model.keep()
        // Without a draft nobody has to be asked.
        if hasDraft { server.set(.none) }
        let again = try await reopened(app)
        try await arrived(again)
        server.set(.none)
        #expect(again.attached.isEmpty && says(app, "a is not in this message"))
        #expect(await !again.send(unattended: true))
        #expect(await !again.send())
        #expect(await again.send())
    }

    /// The same for a picture is no loss, since the text on this device has it.
    @Test func aPictureNotYetSentGoesAlongAfterAQuit() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        try await model.save()
        server.set(.away)
        model.text = try picture("a", in: model)
        try await arrived(model)
        model.keep()
        server.set(.none)
        #expect(try await reopened(app).send())
        #expect(server.files == ["a"])
    }

    /// The window listed it when Send was pressed, and only then did the server say that it is not there.
    @Test func aFileLostDuringSendIsNamedOnce() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        try await model.save()
        server.set(.away)
        for name in ["a", "b"] { model.attach(Data([1]), name: name, type: "application/pdf") }
        try await arrived(model)
        model.keep()
        let again = try await reopened(app)
        try await arrived(again)
        #expect(again.attached.map(\.name) == ["a"] && says(app, "b is not in this message"))
        server.set(.none)
        #expect(await !again.send())
        #expect(says(app, "b and a are not in this message") && again.attached.isEmpty)
        #expect(try await queued() == nil)
        // The user knows, and sends it as it is.
        #expect(await again.send())
    }

    /// The user did what the notice asks for.
    @Test func aLostFileThatIsAttachedAgainIsNotMissed() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        server.set(.away)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        model.keep()
        let again = try await reopened(app)
        server.set(.none)
        again.attach(Data([1]), name: "a", type: "application/pdf")
        #expect(await again.send())
        #expect(server.files == ["a"])
    }

    /// The disk says no every time, so there is nothing to try again.
    @Test func aFileThatCannotBeReadIsNamed() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try Data([1]).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.removeItem(at: url) }
        model.attach([url])
        try await arrived(model)
        #expect(model.attached.isEmpty && says(app, "could not be read"))
        #expect(await !model.send())
        #expect(says(app, "\(url.lastPathComponent) is not in this message"))
        #expect(await model.send())
    }

    /// The draft is gone, and the message goes on with a file that has yet to arrive. That is the smaller news.
    @Test func theNoticeAboutLostFilesStays() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        model.attach(Data([1]), name: "old", type: "application/pdf")
        try await arrived(model)
        server.deleteDraft()
        model.attach(Data([1]), name: "new", type: "application/pdf")
        try await arrived(model)
        model.remove(File(name: "none", type: "", size: 0, state: .stored))
        // The new file has its trouble when the smaller news is out.
        try await arrived(model)
        #expect(model.attached.map(\.name) == ["new"] && says(app, "old is not in this message"))
    }
    private typealias File = ComposeModel.File

    /// The server takes no such picture, and the quote it stands in cannot be edited. The window has to offer a way out.
    @Test func aPictureOfTheQuoteThatIsRefusedCanBeRemoved() async throws {
        let server = DraftServer(), app = try await app { method, path in
            path.hasSuffix("hydration") ? (200, #"{"changes":[],"unresolved":[],"bodies":[{"key":{"accountId":"a","messageId":"m"},"html":"<img src=\"cid:p\">","attachments":[{"attachmentId":"1","filename":"p.tiff","mimeType":"image/tiff","size":1,"inline":true,"contentId":"p"}]}]}"#)
                : server.answer(method, path)
        }
        server.set(.refuses)
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .forward, message: try await message(draft: false)))
        model.to = at("friend")
        #expect(await !model.send())
        #expect(model.attached.map(\.name) == ["p.tiff"] && says(app, "or remove it"))
        model.attached.first.map(model.remove)
        #expect(await model.send())
    }

    /// The window lists no pictures of the text, so there is no button to remove one with.
    @Test func aPictureOfTheTextThatIsRefusedIsDeletedThere() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        server.set(.refuses)
        model.text = try picture("a", in: model)
        #expect(await !model.send())
        #expect(model.attached.isEmpty && says(app, "or delete it from the text"))
        model.text = NSAttributedString(string: "No picture", attributes: RichText.base)
        #expect(await model.send())
    }

    /// The connection breaks, the user removes the file, and the draft does not have it yet. It gets there while Send saves the text.
    @Test(arguments: [false, true]) func aRemovedFileThatArrivesLateDoesNotGoAlong(ownIds: Bool) async throws {
        let server = DraftServer(ownIds: ownIds), app = try await app { method, path in
            if method == "PUT" { server.finish() }
            return server.answer(method, path)
        }
        let model = await written(app)
        model.attach(Data([1]), name: "keep", type: "application/pdf")
        try await arrived(model)
        server.set(.late)
        model.attach(Data([1]), name: "wrong", type: "application/pdf")
        try await arrived(model)
        model.remove(model.attached[1])
        server.set(.none)
        #expect(await !model.send())
        #expect(says(app, "wrong is in the draft and not in this message"))
        #expect(try await queued() == nil)
        #expect(await model.send())
        #expect(server.files == ["keep"])
    }

    /// Nothing else is in the message, and what is left to do is still something to keep.
    @Test func theRemovalOfTheOnlyThingInAMessageIsRemembered() async throws {
        let server = DraftServer(holding: [.init(name: "a")]), app = try await app(server.answer), model = try await open(app)
        (model.to, model.subject, model.text) = ("", "", NSAttributedString())
        server.set(.away)
        model.remove(model.attached[0])
        model.close(saving: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await reopened(app).attached.isEmpty)
    }

    /// Its signature and alias are read last. Closed before that, the copy on this device must stay as it was.
    @Test func aMessageClosedWhileItLoadsKeepsItsSignature() async throws {
        nonisolated(unsafe) var hold: DispatchSemaphore?
        let server = DraftServer(), app = try await app { method, path in
            if path.hasSuffix("signature") {
                hold?.wait()
                return hold == nil ? (200, #"{"signatureHtml":"<p>Signed</p>"}"#) : (500, "{}")
            }
            return server.answer(method, path)
        }
        let model = await written(app)
        try #require(model.signature == "<p>Signed</p>")
        try await model.save()
        server.set(.away)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        model.keep()
        let kept = try #require(try await unsent().first), again = ComposeModel(app: app), wait = DispatchSemaphore(value: 0)
        hold = wait
        let loading = Task { await again.open(ComposeRequest(kept: kept)) }
        for _ in 0..<100 where again.subject.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!again.ready)
        again.keep()
        server.set(.none)
        again.close(saving: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await unsent().first?.content == kept.content)
        wait.signal()
        await loading.value
    }

    /// Send stops the timer that saves the draft. When the message stays, so does the need to save it.
    @Test func aRefusedSendIsStillSaved() async throws {
        let server = DraftServer(), model = await written(try await app(server.answer))
        try await model.save()
        server.set(.refuses)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        model.subject = "Newer"
        #expect(await !model.send())
        for _ in 0..<150 where StubServer.sent(host, to: "PUT d1").isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(StubServer.sent(host, to: "PUT d1").last?["content"]["subject"].string == "Newer")
    }

    /// Nobody can take the file any more, so it must not look as if it were on its way.
    @Test func aFileAttachedAfterSigningOutSaysWhy() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        await app.signOut(erase: false)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        #expect(model.attached.first?.trouble == "Your session has ended. Sign in again.")
    }

    /// The draft's text answer calls a file without a name nothing, and names what is inside an attached email. Only its list tells
    /// what can be removed.
    @Test func aFileWithoutANameLeavesAnOpenedDraft() async throws {
        let server = DraftServer(holding: [.init(name: "attachment", textName: ""), .init(name: "mail.eml")], inside: [.init(name: "inner.pdf")])
        let model = try await open(try await app(server.answer))
        #expect(model.attached.map(\.name) == ["attachment", "mail.eml"])
        model.remove(model.attached[0])
        #expect(await model.send())
        #expect(server.files == ["mail.eml"])
    }

    /// An upload that was given up is finished late, and Gmail then gets the draft as it was before the newest file.
    /// The new one can have the name and the size of the old one, and is still another file.
    @Test(arguments: ["newest", "wrong"]) func aStoredFileThatVanishesFromTheDraftIsMissed(name: String) async throws {
        let server = DraftServer(), app = try await app { method, path in
            if method == "PUT" { server.finish() }
            return server.answer(method, path)
        }
        let model = await written(app)
        model.attach(Data([1]), name: "keep", type: "application/pdf")
        try await arrived(model)
        server.set(.late)
        model.attach(Data([1]), name: "wrong", type: "application/pdf")
        try await arrived(model)
        model.remove(model.attached[1])
        server.set(.none)
        model.attach(Data([1]), name: name, type: "application/pdf")
        try await arrived(model)
        #expect(server.files == ["keep", name])
        #expect(await !model.send())
        #expect(server.files == ["keep", "wrong"] && says(app, "\(name) is not attached yet: It is no longer in the draft.") && says(app, "wrong is in the draft and not in this message."))
        // Its bytes are gone, which is said once.
        #expect(await !model.send())
        #expect(says(app, "\(name) is not in this message"))
        #expect(try await queued() == nil)
        #expect(await model.send())
        #expect(server.files == ["keep"])
    }

    /// Nolla quits, and nothing in the kept message speaks of the file that was removed.
    @Test func aRemovedFileThatArrivesAfterAQuitDoesNotGoAlong() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        model.attach(Data([1]), name: "keep", type: "application/pdf")
        try await arrived(model)
        server.set(.late)
        model.attach(Data([1]), name: "wrong", type: "application/pdf")
        try await arrived(model)
        model.remove(model.attached[1])
        model.close(saving: false)
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(10)) }
        model.keep()
        server.set(.none)
        let again = try await reopened(app)
        server.finish()
        #expect(await !again.send())
        #expect(says(app, "wrong is in the draft and not in this message"))
        #expect(await again.send())
        #expect(server.files == ["keep"])
    }

    /// The same name and size, but the draft knows the removed file by an id of its own.
    @Test func aRemovedFileOfAnOpenedDraftDoesNotStandInForTheNewOne() async throws {
        let server = DraftServer(holding: [.init(name: "report")]), app = try await app(server.answer), model = try await open(app)
        server.remember()
        model.remove(model.attached[0])
        try await arrived(model)
        model.attach(Data([1]), name: "report", type: "application/pdf")
        try await arrived(model)
        server.rewind()
        #expect(await !model.send())
        #expect(says(app, "report is not attached yet: It is no longer in the draft.") && says(app, "report is in the draft and not in this message."))
        #expect(await !model.send())
        #expect(says(app, "report is not in this message"))
        #expect(await model.send())
        #expect(server.files.isEmpty)
    }

    @Test func removingAFailedFileLeavesThatOfAnotherApp() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        model.attach(Data([1]), name: "keep", type: "application/pdf")
        try await arrived(model)
        server.set(.refuses)
        model.attach(Data([1]), name: "a.pdf", type: "application/pdf")
        try await arrived(model)
        server.set(.none)
        server.replace(with: "keep", "a.pdf")
        model.remove(model.attached[1])
        try await arrived(model)
        #expect(server.files == ["a.pdf", "keep"])
        #expect(await !model.send())
        #expect(server.files == ["a.pdf", "keep"] && says(app, "a.pdf is in the draft and not in this message"))
        #expect(await model.send())
        #expect(server.files == ["keep"])
    }

    /// Gmail makes a new message of the draft with every change.
    @Test func aDraftHasOneWindowAfterItsFilesChanged() async throws {
        let server = DraftServer(), model = await written(try await app(server.answer))
        var message = try await message()
        func knows(_ id: String) -> Bool {
            message.id = id
            return model.isEditing(ComposeRequest(kind: .draft, message: message))
        }
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        #expect(knows("v1"))
        server.set(.loses)
        model.attach(Data([1]), name: "b", type: "application/pdf")
        try await arrived(model)
        #expect(!knows("v2"))
        server.set(.none)
        // The next look at the draft makes up for the answer that was lost.
        model.remove(model.attached[0])
        for _ in 0..<100 where server.files != ["b"] || !knows("v3") { try await Task.sleep(for: .milliseconds(10)) }
        #expect(knows("v2") && knows("v3"))
    }

    /// The server's own limits, said before anything is sent.
    @Test(arguments: [false, true]) func aFileOverTheLimitIsRefusedAtOnce(inText: Bool) async throws {
        let app = try await app { _, _ in nil }, model = await written(app), limit = (inText ? 3 : 10) * 1024 * 1024
        func add(_ size: Int) { if inText { _ = model.attachImage(Data(count: size), name: "big", type: "image/png") } else { model.attach(Data(count: size), name: "big", type: "application/pdf") } }
        add(limit + 1)
        #expect(model.files.isEmpty && says(app, inText ? "big does not fit. A picture in the text can be 3 MB. Attach it as a file instead." : "big does not fit. A file can be 10 MB."))
        add(limit)
        #expect(model.files.count == 1)
    }

    @Test func theEleventhFileIsRefusedAtOnce() async throws {
        let app = try await app { _, _ in nil }, model = await written(app)
        for number in 1...11 { model.attach(Data([1]), name: "\(number)", type: "application/pdf") }
        #expect(model.files.count == 10 && says(app, "11 does not fit. A message can have 10 files."))
    }

    /// Nobody can attach a picture of a quote as a file.
    @Test func aQuotedPictureOverTheLimitIsLeftOut() async throws {
        let app = try await app { method, path in
            path.hasSuffix("hydration") ? (200, #"{"changes":[],"unresolved":[],"bodies":[{"key":{"accountId":"a","messageId":"m"},"html":"<p>Hei <img src=\"cid:i\"></p>","attachments":[{"attachmentId":"1","filename":"a.png","mimeType":"image/png","size":4000000,"inline":true,"contentId":"i"}]}]}"#) : (404, "{}")
        }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .forward, message: try await message(draft: false)))
        #expect(model.files.isEmpty && says(app, "a.png does not fit. A picture in the text can be 3 MB, so the quote goes without it."))
    }

    @Test func aFileWithoutANameIsForwarded() async throws {
        let server = DraftServer(), app = try await app { method, path in
            path.hasSuffix("hydration") ? (200, #"{"changes":[],"unresolved":[],"bodies":[{"key":{"accountId":"a","messageId":"m"},"text":"Hei","attachments":[{"attachmentId":"1","filename":"","mimeType":"application/pdf","size":10,"inline":false}]}]}"#)
                : server.answer(method, path)
        }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .forward, message: try await message(draft: false)))
        try await arrived(model)
        #expect(server.files == ["attachment"])
    }

    /// Messages kept by 0.2.0 have no ids to compare.
    @Test func aMessageWithoutIdsIsComparedByNameAndSize() async throws {
        let server = DraftServer(holding: [.init(name: "a", size: 1), .init(name: "a", size: 2)])
        let model = try await reopened(try await app(server.answer), files: [["name": "a", "size": 1], ["name": "a", "size": 2]])
        #expect(await model.send())
        #expect(server.files == ["a", "a"] && removed.isEmpty)
    }

    /// The large one never was in the message, and the small one says nothing about it.
    @Test func twoFilesOfOneNameAreMissedOneByOne() async throws {
        let server = DraftServer(), app = try await app { method, path in
            path.hasSuffix("hydration") ? (200, #"{"changes":[],"unresolved":[],"bodies":[{"key":{"accountId":"a","messageId":"m"},"text":"Hei","attachments":[{"attachmentId":"1","filename":"scan.pdf","mimeType":"application/pdf","size":20000000,"inline":false},{"attachmentId":"2","filename":"scan.pdf","mimeType":"application/pdf","size":3,"inline":false}]}]}"#)
                : server.answer(method, path)
        }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .forward, message: try await message(draft: false)))
        model.to = at("friend")
        #expect(await !model.send(unattended: true))
        #expect(await !model.send())
        #expect(says(app, "scan.pdf is not in this message"))
        #expect(await model.send())
        #expect(server.files == ["scan.pdf"])
    }

    @Test func attachingOneOfTwoLostFilesLeavesTheOther() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        server.set(.away)
        for _ in 0..<2 { model.attach(Data([1]), name: "scan.pdf", type: "application/pdf") }
        try await arrived(model)
        model.keep()
        let again = try await reopened(app)
        server.set(.none)
        again.attach(Data([1]), name: "scan.pdf", type: "application/pdf")
        #expect(await !again.send())
        #expect(says(app, "scan.pdf is not in this message"))
    }

    /// Without a connection Send stops with an error and not with a question.
    @Test func anErrorAfterTheWindowClosedSaysThatNothingWasSent() async throws {
        let answer = DispatchSemaphore(value: 0), server = DraftServer()
        let app = try await app { method, path in
            guard path.hasSuffix("/api/threads/t") else { return server.answer(method, path) }
            answer.wait()
            return (404, "{}")
        }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .reply, message: try await message(from: at("friend"), draft: false)))
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        let sending = Task { await model.send() }
        for _ in 0..<100 where !model.sending { try await Task.sleep(for: .milliseconds(10)) }
        server.set(.away)
        model.close(saving: true)
        answer.signal()
        #expect(await !sending.value)
        #expect(says(app, "was not sent. It is only on this"))
    }

    /// The server takes the content id from such a file when it saves the draft, so the recipient would get an empty frame.
    @Test func aPictureMarkedAsAnAttachmentIsAddedAgain() async throws {
        let server = DraftServer(holding: [.init(name: "a", contentId: "pic")], html: #"Hi <img src=\"cid:pic\">"#, marks: "attachment")
        let app = try await app(server.answer), model = try await open(app)
        #expect(model.attached.map(\.name) == ["a"])
        #expect(await !model.send())
        #expect(says(app, "Delete it and add it again") && server.files == ["a"])
    }

    /// The only thing in it was a file, and that was taken out.
    @Test func anEmptiedMessageIsNotKept() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = ComposeModel(app: app)
        await model.open(ComposeRequest(accountId: "a"))
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        model.remove(model.attached[0])
        model.close(saving: true)
        for _ in 0..<200 { if try await unsent().isEmpty, server.files.isEmpty { break } else { try await Task.sleep(for: .milliseconds(20)) } }
        #expect(server.files.isEmpty)
        #expect(try await unsent().isEmpty)
    }

    /// The user has read about the file and wants it. Only Send takes it out, since that is what the sentence says.
    @Test(arguments: ["close", "attach", "remove", "reopen"]) func aFileFromElsewhereSurvivesAllButSend(what: String) async throws {
        let server = DraftServer(holding: [.init(name: "a"), .init(name: "b")]), app = try await app(server.answer), model = try await open(app)
        server.replace(with: "a", "b", "v2")
        // The ids are other ones, too. The same name and size are enough for those.
        #expect(await !model.send())
        #expect(says(app, "v2 is in the draft and not in this message. Press Send to take it out and send. To keep it, close this message and open the draft again."))
        #expect(model.attached.map(\.name) == ["a", "b"])
        switch what {
        case "attach": model.attach(Data([1]), name: "c", type: "application/pdf")
        case "remove": model.remove(model.attached[1])
        case "reopen":
            model.subject = "Newer"
            model.keep()
            let again = try await reopened(app)
            try await Task.sleep(for: .milliseconds(100))
            #expect(again.attached.map(\.name) == ["a", "b"])
        default: model.close(saving: true)
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.files.contains("v2"))
        let fresh = try await open(app)
        #expect(fresh.attached.map(\.name).contains("v2"))
    }

    /// One file was replaced by another in the web page. Both are named before anything is deleted.
    @Test func everyFileFromElsewhereIsNamedAtOnce() async throws {
        let server = DraftServer(holding: [.init(name: "v1")]), app = try await app(server.answer), model = try await open(app)
        server.replace(with: "v2", "v3")
        #expect(await !model.send())
        #expect(says(app, "v1 is not attached yet") && says(app, "v2 and v3 are in the draft and not in this message."))
        model.remove(model.attached[0])
        try await Task.sleep(for: .milliseconds(100))
        #expect(server.files == ["v2", "v3"])
        // This is the yes.
        #expect(await model.send())
        #expect(server.files.isEmpty)
    }

    /// 0.2.0 kept the empty name of the draft's text answer. The list has another word for it.
    @Test func aKeptFileWithoutANameIsFound() async throws {
        let server = DraftServer(holding: [.init(name: "attachment", textName: "")])
        let model = try await reopened(try await app(server.answer), files: [["name": "", "size": 1]])
        #expect(model.attached.map(\.name) == ["attachment"])
        #expect(await model.send())
        #expect(server.files == ["attachment"])
    }

    /// A removed file is remembered by its id after a quit, too, so that the new one of that name is missed.
    @Test func aRemovedFileDoesNotStandInForANewOneAfterAQuit() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        try await model.save()
        server.set(.late)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        model.remove(model.attached[0])
        server.set(.none)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        model.subject = "Newer"
        model.keep()
        let again = try await reopened(app)
        server.finish()
        #expect(await !again.send())
        #expect(says(app, "a is not attached yet") && says(app, "a is in the draft and not in this message"))
    }

    /// The list is read while the window still shows the text.
    @Test func textWrittenDuringTheLastLookGoesAlong() async throws {
        let server = DraftServer(), look = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var looks = 0
        let model = await written(try await app { method, path in
            if method == "GET", path.hasSuffix("attachments") {
                looks += 1
                look.wait()
            }
            return server.answer(method, path)
        })
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        let sending = Task { await model.send() }
        for _ in 0..<100 where looks == 0 { try await Task.sleep(for: .milliseconds(10)) }
        model.text = NSAttributedString(string: "One more line", attributes: RichText.base)
        look.signal()
        #expect(await sending.value)
        #expect(try await queued()?["html"].string?.contains("One more line") == true)
    }

    /// Send looks at the draft for longer than the pause after which typing is saved. A save of its own would then change a
    /// draft that has gone out, and take the copy away that Undo needs.
    @Test func typingDuringSendDoesNotSaveBehindIt() async throws {
        let server = DraftServer(), look = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var looks = 0
        let model = await written(try await app { method, path in
            if method == "GET", path.hasSuffix("attachments") {
                looks += 1
                if looks == 1 { look.wait() }
            }
            return server.answer(method, path)
        })
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        let sending = Task { await model.send() }
        for _ in 0..<100 where looks == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let saves = drafts.count
        model.subject = "Letter!"
        try await Task.sleep(for: .milliseconds(2300))
        #expect(drafts.count == saves)
        look.signal()
        #expect(await sending.value)
        #expect(try await queued()?["subject"].string == "Letter!")
        #expect(try await db.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM keptMessage WHERE operationId IS NOT NULL") } == 1)
        #expect(try await unsent().isEmpty)
    }

    /// The message is out, and nothing may make a copy of it that says otherwise: not the pause after typing, and not an
    /// iPhone that leaves the app. A removed file that is still in the draft is no reason either, since nothing of the draft goes.
    @Test(arguments: [false, true]) func aMessageThatIsOutIsNotKeptAgain(leavesTheApp: Bool) async throws {
        let server = DraftServer(), put = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var holds = false
        let app = try await app { method, path in
            if method == "PUT", holds { put.wait() }
            return server.answer(method, path)
        }
        let model = await written(app)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        server.set(.refuses)
        model.remove(model.attached[0])
        holds = true
        var sent: Bool?
        let sending = Task { sent = await model.send() }
        for _ in 0..<100 where !drafts.contains("PUT d1") { try await Task.sleep(for: .milliseconds(10)) }
        model.subject = "Letter!"
        try await Task.sleep(for: .milliseconds(300))
        holds = false
        for _ in 0..<5 { put.signal() }
        while leavesTheApp, sent == nil {
            model.keep()
            await Task.yield()
        }
        await sending.value
        #expect(sent == true)
        if leavesTheApp { model.keep() } else { try await Task.sleep(for: .milliseconds(700)) }
        #expect(try await unsent().isEmpty)
        #expect(try await queued() != nil)
    }

    /// The file could not be taken out before the message went. When the message comes back, that is still to be done.
    @Test(arguments: [false, true]) func aRemovedFileStaysRemovedWhenTheMessageComesBack(fromItsCard: Bool) async throws {
        let server = DraftServer(), app = try await app { method, path in
            method == "DELETE" && !path.contains("drafts") ? (200, #"{"status":"cancelled"}"#) : server.answer(method, path)
        }
        var model = await written(app)
        model.attach(Data([1]), name: "a.pdf", type: "application/pdf")
        try await arrived(model)
        server.set(.away)
        model.remove(model.attached[0])
        #expect(await model.send())
        #expect(server.files == ["a.pdf"])
        if fromItsCard {
            let kept = try #require(try await linked().first)
            model = ComposeModel(app: app)
            await model.open(ComposeRequest(kept: kept))
        } else {
            app.undo()
            for _ in 0..<100 where !ComposeModel.undone.values.contains(where: { $0 === model }) { try await Task.sleep(for: .milliseconds(20)) }
        }
        server.set(.none)
        model.close(saving: true)
        for _ in 0..<100 where !server.files.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(server.files.isEmpty && server.hasDraft)
    }

    /// The window closes while Send still saves, and the removed file leaves the draft only after the message is out. The copy
    /// of the message has to stay, since the server can refuse it, and the draft is left alone.
    @Test(arguments: [false, true]) func closingDuringSendLeavesTheCopy(draftGoes: Bool) async throws {
        let server = DraftServer(), put = DispatchSemaphore(value: 0), look = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var holdsLook = false, looks = 0, saves = 0
        let app = try await app { method, path in
            if method == "PUT" {
                saves += 1
                if saves == 1 { put.wait() }
            }
            if method == "GET", path.hasSuffix("attachments"), holdsLook {
                looks += 1
                look.wait()
            }
            return server.answer(method, path)
        }
        let model = await written(app)
        model.attach(Data([1]), name: "a.pdf", type: "application/pdf")
        try await arrived(model)
        server.set(.refuses)
        model.remove(model.attached[0])
        let sending = Task { await model.send() }
        // Send has tried to take the file out by then, and waits for its save.
        for _ in 0..<100 where !drafts.contains("PUT d1") { try await Task.sleep(for: .milliseconds(10)) }
        holdsLook = true
        model.close(saving: true)
        server.set(.none)
        put.signal()
        #expect(await sending.value)
        for _ in 0..<100 where looks == 0 { try await Task.sleep(for: .milliseconds(10)) }
        if draftGoes { server.deleteDraft() }
        holdsLook = false
        for _ in 0..<5 { look.signal() }
        for _ in 0..<100 where app.composing.contains(where: { $0 === model }) { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await linked().map(\.subject) == ["Letter"])
        #expect(server.hasDraft != draftGoes)
        #expect(drafts == ["POST drafts", "PUT d1"])
    }

    /// The copies of messages that are on their way out.
    private func linked() async throws -> [KeptMessage] {
        try await db.pool.read { try KeptMessage.fetchAll($0, sql: "SELECT id, accountId, subject, content, maybeSent FROM keptMessage WHERE operationId IS NOT NULL") }
    }

    /// The server takes 50 of the messages that a draft has been, and Edit in Send Later needs the newest.
    @Test func aLongMessageCanBeSentLater() async throws {
        nonisolated(unsafe) var saves = 0
        let model = await written(try await app { [draftSaved] method, path in
            if path.hasSuffix("scheduled-emails") { return (200, #"{"id":"s1"}"#) }
            if path.hasSuffix("attachments") { return (200, #"{"messageId":"m\#(saves)","attachments":[]}"#) }
            guard path.hasSuffix("drafts") || method == "PUT" else { return draftSaved(method, path) }
            saves += 1
            return (200, #"{"draftId":"d1","messageId":"m\#(saves)"}"#)
        })
        for number in 1...60 {
            model.subject = "\(number)"
            try await model.save()
        }
        model.sendAt = .now + 3600
        #expect(await model.send())
        let ids = StubServer.sent(host, to: "POST scheduled-emails").first?["draftMessageIds"].strings ?? []
        #expect(ids.count == 50 && ids.last == "m\(saves)" && ids.first == "m\(saves - 49)")
    }

    /// Gmail keeps the id that Nolla gives a file, so one without it is another one, whatever its name.
    @Test func aFailedFileIsNotTakenForThatOfAnotherApp() async throws {
        let server = DraftServer(), app = try await known(server.answer), model = await written(app)
        model.attach(Data([1]), name: "keep", type: "application/pdf")
        try await arrived(model)
        server.set(.refuses)
        model.attach(Data([1, 2]), name: "a.pdf", type: "application/pdf")
        try await arrived(model)
        server.set(.none)
        server.replace(with: "keep", "a.pdf")
        #expect(await !model.send())
        #expect(server.sizes.sorted() == [1, 1, 2] && says(app, "a.pdf is in the draft and not in this message"))
        #expect(await model.send())
        #expect(server.files == ["a.pdf", "keep"] && server.sizes.sorted() == [1, 2])
    }

    /// The server counts what is in the draft, so a file that has to go makes room first.
    @Test func aFileThatHasToGoMakesRoomForTheTenth() async throws {
        let server = DraftServer(), names = (1...9).map { "\($0)" }, app = try await app { method, path in
            method == "POST" && path.hasSuffix("attachments") && server.files.count >= 10 ? (400, #"{"error":"Attach at most 10 files.","isKnownError":true}"#) : server.answer(method, path)
        }
        let model = await written(app)
        for name in names { model.attach(Data([1]), name: name, type: "application/pdf") }
        try await arrived(model)
        server.replace(with: names + ["v2"])
        #expect(await !model.send())
        #expect(says(app, "v2 is in the draft"))
        model.attach(Data([1]), name: "tenth", type: "application/pdf")
        try await arrived(model)
        #expect(await model.send())
        #expect(server.files == (names + ["tenth"]).sorted())
    }

    /// One answer of the server leaves them out. Their ids tell them apart when the next one has them.
    @Test func twoFilesOfOneNameSurviveAnIncompleteList() async throws {
        let server = DraftServer(ownIds: true, drift: 10)
        nonisolated(unsafe) var incomplete = false
        let model = await written(try await app { method, path in
            incomplete && method == "GET" && path.hasSuffix("attachments") ? (200, #"{"attachments":[]}"#) : server.answer(method, path)
        })
        for _ in 0..<2 { model.attach(Data([1]), name: "scan", type: "application/pdf") }
        try await arrived(model)
        incomplete = true
        #expect(await !model.send())
        incomplete = false
        #expect(await model.send())
        #expect(server.files == ["scan", "scan"])
    }

    /// Another mail app put it there. It stood in the text while Nolla had it open, so it goes when the text does.
    @Test(arguments: [false, true]) func aPictureOfAnotherAppLeavesWithTheText(quits: Bool) async throws {
        let server = DraftServer(holding: [.init(name: "a", contentId: "pic"), .init(name: "keep")], html: #"Hi <img src=\"cid:pic\">"#), app = try await app(server.answer)
        var model = try await open(app)
        try #require(RichText.contentIds(in: model.text) == ["pic"])
        model.text = NSAttributedString(string: "No picture", attributes: RichText.base)
        if quits {
            model.keep()
            model = try await reopened(app)
        }
        #expect(await model.send())
        #expect(server.files == ["keep"])
    }

    /// The files went with the draft. The user hears it once, and can send after that.
    @Test func aDraftThatIsGoneTakesItsFilesAlong() async throws {
        let server = DraftServer(), model = await written(try await app(server.answer))
        let picture = try picture("a", in: model)
        model.attach(Data([1]), name: "keep", type: "application/pdf")
        model.text = picture
        try await arrived(model)
        try await model.save()
        server.deleteDraft()
        model.text = NSAttributedString(string: "No picture", attributes: RichText.base)
        #expect(await !model.send())
        #expect(model.files.isEmpty)
        #expect(await model.send())
        #expect(server.files.isEmpty)
    }

    /// A file added after that is not lost. It waits for the next Send, and does not look as if it were on its way.
    @Test func aFileAddedToADraftThatIsGoneGoesWithTheNextOne() async throws {
        let server = DraftServer(), model = await written(try await app(server.answer))
        model.attach(Data([1]), name: "old", type: "application/pdf")
        try await arrived(model)
        server.deleteDraft()
        model.attach(Data([1]), name: "new", type: "application/pdf")
        try await arrived(model)
        #expect(await !model.send())
        #expect(model.files.map(\.name) == ["new"] && model.files.first?.trouble != nil)
        #expect(await model.send())
        #expect(server.files == ["new"])
    }

    /// Undo brings the picture back into the text while the server is taking it out of the draft.
    @Test func aPictureThatComesBackTooLateIsSentAgain() async throws {
        let server = DraftServer(), hold = DispatchSemaphore(value: 0)
        let model = await written(try await app { method, path in
            if method == "DELETE" { hold.wait() }
            return server.answer(method, path)
        })
        let picture = try picture("a", in: model)
        model.attach(Data([1]), name: "keep", type: "application/pdf")
        model.text = picture
        try await arrived(model)
        model.text = NSAttributedString(string: "No picture", attributes: RichText.base)
        let first = Task { await model.send() }
        for _ in 0..<100 where removed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        model.text = picture
        hold.signal()
        _ = await first.value
        #expect(await model.send())
        #expect(server.files == ["a", "keep"])
    }

    @Test func aFileRemovedDuringItsUploadDoesNotGoAlong() async throws {
        let server = DraftServer(), hold = DispatchSemaphore(value: 0)
        let model = await written(try await app { method, path in
            if method == "POST", path.hasSuffix("attachments"), StubServer.query["filename"] == "wrong" { hold.wait() }
            return server.answer(method, path)
        })
        model.attach(Data([1]), name: "wrong", type: "application/pdf")
        for _ in 0..<100 where uploads == 0 { try await Task.sleep(for: .milliseconds(10)) }
        model.remove(model.attached[0])
        model.attach(Data([1]), name: "keep", type: "application/pdf")
        hold.signal()
        #expect(await model.send())
        #expect(server.files == ["keep"])
    }

    @Test func aPictureDeletedAndBroughtBackAtOnceStays() async throws {
        let server = DraftServer(), model = await written(try await app(server.answer)), picture = try picture("a", in: model)
        model.text = picture
        model.text = NSAttributedString(string: "No picture", attributes: RichText.base)
        model.text = picture
        #expect(await model.send())
        #expect(server.files == ["a"])
    }

    /// The menu does not offer this while a file is there. The account can also change in other ways.
    @Test(arguments: [false, true]) func aFileOnItsWayMovesToTheOtherAccount(duringUpload: Bool) async throws {
        let first = DraftServer(), second = DraftServer(), left = DispatchSemaphore(value: 0)
        let app = try await twoAccounts { method, path in
            guard StubServer.account == "a" else { return second.answer(method, path) }
            // The draft in the first account is deleted before the file gets there, which is then refused.
            if duringUpload, method == "POST", path.hasSuffix("attachments") { left.wait() }
            if !duringUpload { Thread.sleep(forTimeInterval: 0.05) }
            defer { if method == "DELETE" { left.signal() } }
            return first.answer(method, path)
        }
        let model = await written(app)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        for _ in 0..<100 where duringUpload ? uploads == 0 : drafts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        model.sender = .init(accountId: "b", email: at("b"))
        try await arrived(model)
        // The refusal was about the old draft, and is no news.
        #expect(model.files.map(\.name) == ["a"] && second.files == ["a"] && app.toast == nil)
        // The draft in the first account goes, with what was in it.
        for _ in 0..<100 where !first.files.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(first.files.isEmpty)
    }

    /// 0.2.0 kept only the names of files that were in the draft.
    @Test func aMessageKeptByAnOlderVersionStillOpens() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        try await arrived(model)
        model.subject = "Newer"
        model.keep()
        var kept = try #require(try await unsent().first)
        var content = try #require(try JSONSerialization.jsonObject(with: kept.content) as? [String: Any])
        content["files"] = [["name": "a", "size": 1]]
        content["pictures"] = nil
        kept = KeptMessage(id: kept.id, accountId: kept.accountId, subject: kept.subject, content: try JSONSerialization.data(withJSONObject: content))
        let again = ComposeModel(app: app)
        await again.open(ComposeRequest(kept: kept))
        #expect(again.ready && again.attached.map(\.name) == ["a"])
        #expect(await again.send())
        #expect(server.files == ["a"])
    }

    @Test func anUndoneMessageKeepsItsFile() async throws {
        let server = DraftServer(), app = try await app { method, path in
            method == "DELETE" && !path.contains("drafts") ? (200, #"{"status":"cancelled"}"#) : server.answer(method, path)
        }
        let model = await written(app)
        model.attach(Data([1]), name: "a", type: "application/pdf")
        #expect(await model.send())
        app.undo()
        for _ in 0..<100 where !ComposeModel.undone.values.contains(where: { $0 === model }) { try await Task.sleep(for: .milliseconds(20)) }
        model.subject = "Better"
        #expect(await model.send())
        #expect(server.files == ["a"] && model.files.map(\.name) == ["a"])
    }

    @Test func pressingSendTwiceSendsOnce() async throws {
        let server = DraftServer(), model = await written(try await app(server.answer))
        model.attach(Data([1]), name: "a", type: "application/pdf")
        async let first = model.send(), second = model.send()
        let sent = await [first, second]
        #expect(sent.filter { $0 }.count == 1)
        #expect(try await db.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM operation") } == 1)
    }

    /// The session ends while the draft is being saved, and the user will sign in again.
    @Test func textSurvivesASessionThatEndsDuringASave() async throws {
        let app = try await app { _, path in
            Thread.sleep(forTimeInterval: 0.1)
            return path.hasSuffix("drafts") ? (401, "{}") : (404, "{}")
        }
        let model = await written(app), saving = Task { try? await model.save() }
        for _ in 0..<100 where drafts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        await app.signOut(erase: false)
        await saving.value
        model.close(saving: true)
        #expect(model.text.string == "Three paragraphs")
        #expect(try await unsent().map(\.subject) == ["Letter"])
    }

    /// One file is too large and never was in the message. The other does not arrive, and stays listed: before, a second press
    /// of Send left it out. Now the user has to remove it first.
    @Test(arguments: [20_000_000, 10]) func aForwardThatLacksAFileIsNotSentUnseen(size: Int) async throws {
        let app = try await app { method, path in
            path.hasSuffix("hydration") ? (200, #"{"changes":[],"unresolved":[],"bodies":[{"key":{"accountId":"a","messageId":"m"},"text":"Hei","attachments":[{"attachmentId":"1","filename":"a.pdf","mimeType":"application/pdf","size":\#(size),"inline":false}]}]}"#)
                : path.hasSuffix("drafts") || path.hasSuffix("/d1") ? (200, #"{"draftId":"d1","messageId":"m1"}"#) : (500, "{}")
        }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .forward, message: try await message(draft: false)))
        model.to = at("friend")
        #expect(await !model.send(unattended: true))
        #expect(try await queued() == nil)
        if size == 10 {
            #expect(model.files.map(\.name) == ["a.pdf"])
            #expect(await !model.send())
            model.attached.first.map(model.remove)
        } else {
            #expect(model.files.isEmpty)
            #expect(await !model.send())
            #expect(says(app, "a.pdf is not in this message"))
        }
        #expect(await model.send())
    }

    @Test func aDraftThatOnlyHalfLoadsIsNotSaved() async throws {
        let model = ComposeModel(app: try await app { method, path in
            path.hasSuffix("drafts") && method == "GET"
                ? (200, #"{"draftId":"d1","from":"","to":"ada@x.fi","cc":"","bcc":"","subject":"S","html":"<p>Long text <img src=\"cid:i\"></p>","attachments":[{"attachmentId":"1","filename":"a.png","mimeType":"image/png","size":1,"inline":true,"contentId":"i"}]}"#)
                : (500, "{}")
        })
        await model.open(ComposeRequest(kind: .draft, message: try await message()))
        #expect(!model.ready && model.problem != nil)
        model.subject = "Changed"
        model.keep()
        try await model.save()
        #expect(await !model.send())
        #expect(drafts == ["GET drafts"])
        #expect(try await unsent().isEmpty)
    }

    /// Everything in the message, as the server gets it.
    @Test func aSendCarriesAllOfTheMessage() async throws {
        let app = try await app { method, path in
            path.hasSuffix("hydration") ? (200, #"{"changes":[],"unresolved":[],"bodies":[{"key":{"accountId":"a","messageId":"m"},"text":"What they wrote"}]}"#)
                : path.hasSuffix("signature") ? (200, #"{"signatureHtml":"<p>Signed</p>"}"#)
                : path.hasSuffix("send-as") ? (200, #"{"addresses":[{"email":"\#(at("main"))","isDefault":true},{"email":"\#(at("alias"))","name":"Me","isDefault":false}]}"#) : (404, "{}")
        }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .reply, message: try await message(from: at("friend"), draft: false)))
        model.sender = .init(accountId: "a", email: at("alias"))
        (model.cc, model.bcc) = (at("c"), at("b") + ", " + at("b2"))
        model.text = NSAttributedString(string: "My answer", attributes: RichText.base)
        let before = MailDatabase.nowMs
        #expect(await model.send())
        let payload = try JSONDecoder().decode(JSON.self, from: try #require(try await db.nextOperation(account: "a")).payload), mail = payload["intent"]
        #expect(mail["kind"].string == "send" && mail["from"].string == "\"Me\" <\(at("alias"))>")
        #expect(mail["to"].strings == [at("friend")] && mail["cc"].strings == [at("c")] && mail["bcc"].strings == [at("b"), at("b2")])
        #expect(mail["subject"].string == "Re: S" && mail["html"].string?.contains("My answer") == true && mail["html"].string?.contains("Signed") == true)
        #expect(mail["quotedHtml"].string?.contains("What they wrote") == true)
        #expect(mail["replyToMessageId"].string == "m" && mail["replyToConversationId"].string == "t")
        #expect(mail["providerDraftId"].string == nil && mail["replacesDraftOfSession"].string == model.sessionId)
        // The time to undo it.
        #expect(Int64(mail["sendAtMs"].int ?? 0) >= before + Int64(MailDatabase.undoSendSeconds) * 1000)
    }

    @Test func anUndoneMessageIsSavedWhenItsWindowCloses() async throws {
        let app = try await app { method, path in
            path.hasSuffix("drafts") ? (200, #"{"draftId":"d1","messageId":"m1"}"#) : method == "DELETE" ? (200, #"{"status":"cancelled"}"#) : (404, "{}")
        }
        let model = await written(app)
        #expect(await model.send())
        #expect(try await unsent().isEmpty)
        #expect(drafts.isEmpty)
        app.undo()
        for _ in 0..<100 where !ComposeModel.undone.values.contains(where: { $0 === model }) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try await unsent().count == 1)
        try await model.save()
        #expect(drafts == ["POST drafts"])
        #expect(try await unsent().isEmpty)
    }

    @Test func textWrittenAfterItsMessageWentOutBecomesANewDraft() async throws {
        // The server throws away a draft of a message it has sent.
        nonisolated(unsafe) var saves = 0
        let model = await written(try await app { _, path in
            guard path.hasSuffix("drafts") else { return (404, "{}") }
            saves += 1
            return (200, saves == 1 ? #"{"draftId":"gone","messageId":null,"sessionSent":true}"# : #"{"draftId":"d1","messageId":"m1"}"#)
        })
        let old = model.sessionId
        try await model.save()
        #expect(drafts == ["POST drafts", "POST drafts"] && model.sessionId != old)
        #expect(try await unsent().isEmpty)
    }

    @Test func textWhoseDraftIsGoneBecomesANewDraft() async throws {
        nonisolated(unsafe) var made = 0
        let model = await written(try await app { method, path in
            if path.hasSuffix("/d1") {
                return method == "PUT" ? (400, #"{"error":"Could not find this draft.","isKnownError":true}"#) : (404, #"{"error":"Draft not found.","code":"DRAFT_NOT_FOUND"}"#)
            }
            guard path.hasSuffix("drafts") else { return (404, "{}") }
            made += 1
            return (200, #"{"draftId":"d\#(made)","messageId":"m1"}"#)
        })
        try await model.save()
        model.subject = "Changed"
        try await model.save()
        #expect(drafts == ["POST drafts", "PUT d1", "GET d1", "POST drafts"])
        #expect(try await unsent().isEmpty)
    }

    @Test func aMessageWhoseDraftIsGoneIsNotSentUnasked() async throws {
        let model = await written(try await app { method, path in
            path.hasSuffix("/d1") ? (404, #"{"error":"Draft not found.","code":"DRAFT_NOT_FOUND"}"#)
                : path.hasSuffix("drafts") ? (200, #"{"draftId":"d1","messageId":"m1"}"#) : (404, "{}")
        })
        try await model.save()
        #expect(await !model.send())
        #expect(try await db.nextOperation(account: "a") == nil)
    }

    @Test func signingOutSaysWhatWouldBeLost() async throws {
        let app = try await app { _, _ in nil }
        #expect(await app.lossAtSignOut().isEmpty)
        #expect(await written(app).send())
        try await db.enqueue(.archive, messages: ["x"], account: "a")
        #expect(await app.lossAtSignOut() == " You would lose 1 message that is not sent and 1 change the server does not have yet.")
    }

    /// The user chose that signing out erases open messages too. A session that just ended keeps them for the next sign-in.
    @Test(arguments: [true, false]) func signingOutErasesOpenMessages(erases: Bool) async throws {
        let app = try await app { _, _ in nil }, model = await written(app)
        app.composing.append(model)
        #expect(await app.lossAtSignOut() == " A message is open. What is not in Drafts yet is erased with it.")
        model.keep()
        let leaving = Task { await app.signOut(erase: erases) }
        // The user goes on typing while the mail is being erased, and after it.
        while app.service != nil {
            model.subject += "x"
            model.keep()
            await Task.yield()
        }
        model.keep()
        await leaving.value
        model.subject = "Later"
        model.close(saving: true)
        try await Task.sleep(for: .milliseconds(100))
        // Counted in the table, since without its account the list would not show it.
        #expect(try await db.pool.read { try String.fetchAll($0, sql: "SELECT subject FROM keptMessage") } == (erases ? [] : ["Later"]))
        #expect(model.text.string == "Three paragraphs")
    }

    /// Erasing a large mailbox takes a while. Nobody signs in meanwhile, and the session lasts as long: when Nolla is killed
    /// in the middle, the next start opens the mailbox, and the user sees that it is still here.
    @Test func theSessionEndsAfterTheErasing() async throws {
        let app = try await known { _, _ in nil }
        let done = DispatchSemaphore(value: 0), busy = Task.detached { [db] in try await db.pool.write { _ in _ = done.wait(timeout: .now() + 5) } }
        try await Task.sleep(for: .milliseconds(50))
        let leaving = Task { await app.signOut(erase: true) }
        for _ in 0..<100 where app.service != nil || !app.accounts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(app.service == nil && app.accounts.isEmpty)
        // A session that began now would write to the same file.
        #expect(app.erasing)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!StubServer.requests(host).contains("POST sign-out"))
        done.signal()
        try await busy.value
        await leaving.value
        #expect(!app.erasing)
        #expect(try await db.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM account") } == 0)
        for _ in 0..<100 where !StubServer.requests(host).contains("POST sign-out") { try await Task.sleep(for: .milliseconds(20)) }
        #expect(StubServer.requests(host).contains("POST sign-out"))
    }

    /// The text of a card that is being sent is part of what signing out erases.
    @Test func aCardThatIsBeingSentCountsAsOpen() async throws {
        let call = ToolCall(id: UUID().uuidString, name: "sendEmail", output: .object([
            "requiresConfirmation": .bool(true), "actionType": .string("send_email"),
            "pendingAction": .object(["to": .string(at("friend")), "subject": .string("S"), "content": .string("Yes")]),
        ]), dynamic: true)
        let app = try await app { _, _ in (404, "{}") }, chat = AssistantChat(window: WindowModel(app: app), accountId: "a")
        nonisolated(unsafe) var open = 0
        // This comes just before the change, and the task just after it.
        withObservationTracking { _ = app.composing } onChange: { Task { @MainActor in open = app.composing.count } }
        chat.confirm(call, in: ChatMessage(id: "m", isUser: false, parts: [.tool(call)]), text: "Yes", changed: false)
        for _ in 0..<100 where chat.confirmed[call.id] == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(chat.confirmed[call.id] != nil)
        #expect(open == 1 && app.composing.isEmpty)
    }

    @Test func textWrittenWhileItIsScheduledLeavesNoCopy() async throws {
        let app = try await app { [draftSaved] method, path in
            guard path.hasSuffix("scheduled-emails") else { return draftSaved(method, path) }
            Thread.sleep(forTimeInterval: 0.3)
            return (200, #"{"id":"s1"}"#)
        }
        let model = await written(app)
        model.sendAt = .now + 3600
        let sending = Task { await model.send() }
        for _ in 0..<200 where !StubServer.requests(host).contains("POST scheduled-emails") { try await Task.sleep(for: .milliseconds(5)) }
        model.subject += "!"
        model.keep()
        #expect(await sending.value)
        #expect(try await unsent().isEmpty)
    }

    /// The user signed out and erased this device, and in again, with the window open all the time.
    @Test func theOldCopyGoesWithItsDraftAfterSigningInAgain() async throws {
        let server = DraftServer(), app = try await app(server.answer), model = await written(app)
        try await model.save()
        model.stopKeeping()
        model.subject = "Newer"
        model.keep()
        #expect(try await unsent().count == 1)
        server.deleteDraft()
        server.set(.none)
        try await model.save()
        #expect(try await unsent().isEmpty)
    }

    @Test func anOlderSaveDoesNotDropNewerText() async throws {
        // The first save is slow and works; the second one fails.
        nonisolated(unsafe) var saves = 0
        let model = await written(try await app { _, path in
            guard path.hasSuffix("/api/user/drafts") || path.hasSuffix("/d1") else { return (404, "{}") }
            saves += 1
            if saves == 1 { Thread.sleep(forTimeInterval: 0.3) }
            return saves == 1 ? (200, #"{"draftId":"d1","messageId":"m1"}"#) : nil
        })
        let first = Task { try await model.save() }
        try await Task.sleep(for: .milliseconds(100))
        model.subject = "Newer"
        await #expect(throws: (any Error).self) { try await model.save() }
        try await first.value
        #expect(try await unsent().map(\.subject) == ["Newer"])
    }

    @Test func theAssistantsReplyGoesToTheAddressOnItsCard() async throws {
        let call = ToolCall(id: "c", name: "replyEmail", output: .object([
            "requiresConfirmation": .bool(true), "actionType": .string("reply_email"), "reference": .object(["from": .string("boss@x.fi")]),
            "pendingAction": .object(["messageId": .string("m"), "content": .string("Yes")]),
        ]), dynamic: true)
        // The address can be asked for once; a second look would fail and fall back to the sender.
        nonisolated(unsafe) var asked = 0
        let app = try await app { _, path in
            guard path.hasSuffix("/api/threads/t") else { return (404, "{}") }
            asked += 1
            return asked == 1 ? (200, #"{"thread":{"messages":[{"id":"m","headers":{"reply-to":"other@x.fi"}}]}}"#) : (500, "{}")
        }
        _ = try await message(from: "boss@x.fi", draft: false)
        let window = WindowModel(app: app), chat = AssistantChat(window: window, accountId: "a")
        await chat.findReplyRecipient(for: call)
        #expect(chat.replyRecipients["c"] == "other@x.fi")
        let model = ComposeModel(app: app)
        await model.open(try await chat.request(for: call, text: "Yes"))
        #expect(model.to == "other@x.fi")
    }

    @Test func aForwardWithoutItsMessageDoesNotOpen() async throws {
        let model = ComposeModel(app: try await app { _, _ in nil })
        await model.open(ComposeRequest(kind: .forward, message: try await message(draft: false)))
        #expect(!model.ready && model.problem != nil)
        #expect(await !model.send())
    }

    /// A picture that Nolla put into the first message is in the quote of the forwarded one, not in its text.
    @Test func aPictureInTheQuoteStaysWhenTheMessageIsOpenedAgain() async throws {
        let server = DraftServer(), app = try await app { method, path in
            if path.hasSuffix("attachment-content") { return (200, "x") }
            return path.hasSuffix("hydration") ? (200, #"{"changes":[],"unresolved":[],"bodies":[{"key":{"accountId":"a","messageId":"m"},"html":"<img src=\"cid:p@nolla\">","attachments":[{"attachmentId":"1","filename":"p.png","mimeType":"image/png","size":1,"inline":true,"contentId":"p@nolla"}]}]}"#)
                : server.answer(method, path)
        }
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(kind: .forward, message: try await message(draft: false)))
        model.to = at("friend")
        try await arrived(model)
        model.keep()
        let again = ComposeModel(app: app)
        await again.open(ComposeRequest(kept: try #require(try await unsent().first)))
        #expect(await again.send())
        #expect(server.files == ["p.png"])
    }

    /// What another app shares is read at once, and its folder goes. A file that is too large is named, not attached.
    @Test func sharedFilesAreInTheMessage() async throws {
        let server = DraftServer(), app = try await app(server.answer)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString), file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var mail = SharedMail(subject: "A page", text: "https://x.fi")
        try Data("x".utf8).write(to: file)
        try mail.add(file, name: "a.txt", in: folder)
        try Data(count: MailService.fileLimit + 1).write(to: file)
        try mail.add(file, name: "film.mov", in: folder)
        try mail.save(in: folder)
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(accountId: "a", shared: mail, in: folder))
        #expect(SharedMail.next(in: folder) == nil)
        #expect(app.toast?.text.contains("film.mov does not fit") == true)
        #expect(model.subject == "A page" && model.text.string == "https://x.fi")
        try await arrived(model)
        #expect(server.files == ["a.txt"])
    }

    /// A photo as the iPhone keeps it: in a format of its own, with the place.
    @Test func aSharedPhotoLosesItsPlace() async throws {
        let server = DraftServer(), app = try await app(server.answer)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString), file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).heic")
        defer { try? FileManager.default.removeItem(at: folder) }
        let drawing = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let target = try #require(CGImageDestinationCreateWithURL(file as CFURL, "public.heic" as CFString, 1, nil))
        CGImageDestinationAddImage(target, drawing.makeImage()!, [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 61.5, kCGImagePropertyGPSLatitudeRef: "N"]] as CFDictionary)
        #expect(try CGImageDestinationFinalize(target) && Photo.hasPlace(Data(contentsOf: file)))
        var mail = SharedMail()
        try mail.add(file, name: "Beach", in: folder)
        let model = ComposeModel(app: app)
        await model.open(ComposeRequest(accountId: "a", shared: mail, in: folder))
        try await arrived(model)
        #expect(server.files == ["Beach.jpg"] && model.files.first?.type == "image/jpeg")
        let sent = try #require(StubServer.data(host, to: "POST attachments").first)
        #expect(!Photo.hasPlace(sent) && sent.starts(with: [0xFF, 0xD8]))
    }

    /// The same chat can be open in two windows, and its card shows again after a restart.
    @Test(arguments: [true, false]) func aCardThatIsSettledSendsNothingElsewhere(inEditor: Bool) async throws {
        let call = ToolCall(id: UUID().uuidString, name: "sendEmail", output: .object([
            "requiresConfirmation": .bool(true), "actionType": .string("send_email"),
            "pendingAction": .object(["to": .string("friend" + "@" + "example.com"), "subject": .string("S"), "content": .string("Yes")]),
        ]), dynamic: true)
        let app = try await app { _, _ in (404, "{}") }, window = WindowModel(app: app)
        let one = AssistantChat(window: window, accountId: "a"), two = AssistantChat(window: window, accountId: "a")
        let card = ChatMessage(id: "m", isUser: false, parts: [.tool(call)])
        func queued() async throws -> Int { try await db.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM operation")! } }
        func confirm(_ chat: AssistantChat) { chat.confirm(call, in: card, text: "Yes", changed: false) }

        if inEditor { await one.edit(call, text: "Yes") } else {
            confirm(one)
            confirm(two)
            for _ in 0..<100 where one.confirmed[call.id] == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        confirm(two)
        for _ in 0..<200 where !(two.edited.contains(call.id) || two.confirmed[call.id] != nil) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try await queued() == (inEditor ? 0 : 1))
        #expect(inEditor ? two.edited.contains(call.id) : two.confirmed[call.id] != nil)
        await two.edit(call, text: "Yes")
        #expect(two.edited.contains(call.id) == inEditor)
    }

    private func message(from sender: String = "me", to recipient: String = "", draft: Bool = true) async throws -> Message {
        try await db.pool.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO message (accountId, id, threadId, receivedAt, subject, preview, sender, recipients, cc, bcc, read, starred, inbox, sent, draft, trash,
                    spam, hasAttachments, hidden, confirmed, syncedAt) VALUES ('a', 'm', 't', 1, 'S', '', ?, ?, '[]', '[]', 1, 0, 0, 0, ?, 0, 0, 0, 0, ?, 1)
                """, arguments: [sender, MailDatabase.encode([recipient].filter { !$0.isEmpty }), draft, MailDatabase.encode(MessageFields())])
            return try Message.fetchOne(db, sql: "SELECT * FROM message")!
        }
    }
}
