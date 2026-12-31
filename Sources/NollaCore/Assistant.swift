import Foundation

/// Any JSON value. Tool calls of the assistant have no fixed shape.
public enum JSON: Codable, Hashable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSON]), object([String: JSON])

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null } else if let bool = try? value.decode(Bool.self) { self = .bool(bool) } else if let number = try? value.decode(Double.self) {
            self = .number(number)
        } else if let string = try? value.decode(String.self) { self = .string(string) } else if let array = try? value.decode([JSON].self) {
            self = .array(array)
        } else { self = .object(try value.decode([String: JSON].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .number(let number): if let whole = Int(exactly: number) { try value.encode(whole) } else { try value.encode(number) }
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        }
    }

    public subscript(key: String) -> JSON { if case .object(let object) = self { object[key] ?? .null } else { .null } }
    public var string: String? { if case .string(let string) = self, !string.isEmpty { string } else { nil } }
    public var int: Int? { if case .number(let number) = self { Int(exactly: number.rounded()) } else { nil } }
    public var isTrue: Bool { self == .bool(true) }
    public var array: [JSON] { if case .array(let array) = self { array } else { [] } }
    public var strings: [String] { array.compactMap(\.string) }

    static func strings(_ values: [String]) -> JSON { .array(values.map(JSON.string)) }
}

// MARK: - Messages

/// Something the assistant did, or wants to do.
public struct ToolCall: Hashable, Sendable, Identifiable {
    public var id, name: String
    public var running = true
    public var input = JSON.null
    public var output = JSON.null
    public var error: String?
    /// Run by a provider that keeps its own list of tools, such as Claude Code. Inbox Zero cannot find these when the user approves one.
    public var dynamic = false

    /// What to tell the user when it failed. The server marks slips the model corrects by itself.
    public var problem: String? {
        if isHidden { return nil }
        if let error { return error }
        if output["error"] != .null { return output["error"].string ?? output["error"]["message"].string ?? "It did not work." }
        guard output["success"] == .bool(false) else { return nil }
        return output["message"].string ?? output["reason"].string ?? "It did not work."
    }
    public var isHidden: Bool { output["toolErrorVisibility"].string == "hidden" }

    /// The action waiting for the user's yes.
    public var pendingAction: String? {
        guard output["requiresConfirmation"].isTrue else { return nil }
        return output["actionType"].string ?? (output["pendingDelete"] == .null ? nil : "delete_split")
    }
    /// Whether an action writes a message.
    public static func isMail(_ action: String) -> Bool { ["send_email", "reply_email", "forward_email"].contains(action) }
    public var isConfirmed: Bool { output["confirmationState"].string == "confirmed" }
    public var isCancelled: Bool { output["confirmationState"].string == "cancelled" }
}

public struct ChatMessage: Hashable, Sendable, Identifiable {
    public enum Part: Hashable, Sendable { case text(String), thinking, image, tool(ToolCall) }
    public var id: String
    public var isUser: Bool
    public var parts: [Part]

    public init(id: String, isUser: Bool, parts: [Part]) { (self.id, self.isUser, self.parts) = (id, isUser, parts) }

    public var tools: [ToolCall] { parts.compactMap { if case .tool(let call) = $0 { call } else { nil } } }

    /// A message as the server stores it.
    init?(stored: JSON) {
        guard let id = stored["id"].string else { return nil }
        self.init(id: id, isUser: stored["role"].string == "user", parts: stored["parts"].array.compactMap { part in
            switch part["type"].string {
            case "text": return part["text"].string.map { .text($0) }
            case "file": return .image
            case let type? where type.hasPrefix("tool-") || type == "dynamic-tool":
                var call = ToolCall(id: part["toolCallId"].string ?? "", name: part["toolName"].string ?? String(type.dropFirst(5)))
                call.dynamic = type == "dynamic-tool"
                (call.running, call.input, call.output, call.error) = (false, part["input"], part["output"], part["errorText"].string)
                return .tool(call)
            default: return nil
            }
        })
    }
}

/// Puts a reply together from the pieces the server streams (the AI SDK's UI message stream).
struct ReplyBuilder {
    var message = ChatMessage(id: UUID().uuidString, isUser: false, parts: [])
    private var texts: [String: Int] = [:]

    /// Returns false for pieces that change nothing on screen.
    mutating func add(_ piece: JSON) -> Bool {
        let id = piece["id"].string ?? ""
        switch piece["type"].string {
        case "start": if let id = piece["messageId"].string { message.id = id }
        case "text-start":
            endThinking()
            message.parts.append(.text(""))
            texts[id] = message.parts.count - 1
        case "text-delta":
            guard case .string(let more) = piece["delta"], let index = texts[id], message.parts.indices.contains(index),
                  case .text(let text) = message.parts[index] else { return false }
            message.parts[index] = .text(text + more)
        case "reasoning-end": endThinking()
        case "reasoning-start": if message.parts.last != .thinking { message.parts.append(.thinking) }
        case "tool-input-start": update(piece) { _ in }
        case "tool-input-available": update(piece) { $0.input = piece["input"] }
        case "tool-input-error", "tool-output-error":
            update(piece) { ($0.running, $0.error) = (false, piece["errorText"].string ?? "It did not work.") }
        case "tool-output-available": update(piece) { ($0.running, $0.output) = (false, piece["output"]) }
        default: return false
        }
        return true
    }

    /// The marker is only shown while nothing else happens. It is always last, so no index moves.
    private mutating func endThinking() { if message.parts.last == .thinking { message.parts.removeLast() } }

    private mutating func update(_ piece: JSON, _ change: (inout ToolCall) -> Void) {
        guard let id = piece["toolCallId"].string else { return }
        if let index = message.parts.firstIndex(where: { if case .tool(let call) = $0 { call.id == id } else { false } }), case .tool(var call) = message.parts[index] {
            change(&call)
            message.parts[index] = .tool(call)
        } else {
            endThinking()
            var call = ToolCall(id: id, name: piece["toolName"].string ?? "")
            call.dynamic = piece["dynamic"].isTrue
            change(&call)
            message.parts.append(.tool(call))
        }
    }
}

/// An email the assistant mentions.
public struct MentionedMail: Hashable, Sendable {
    public var threadId: String
    public var from, subject, date: String?
    /// Set when it can be in another mailbox than the chat that mentions it.
    public var accountId: String?

    public init(threadId: String, from: String? = nil, subject: String? = nil, date: String? = nil) {
        (self.threadId, self.from, self.subject, self.date) = (threadId, from, subject, date)
    }
}

public enum ChatText {
    public enum Piece: Hashable, Sendable { case markdown(String), mail(MentionedMail) }

    /// Every conversation the assistant's tools returned, by id and by the short reference a search gives it.
    public static func mentioned(in messages: [ChatMessage]) -> [String: MentionedMail] {
        var found: [String: MentionedMail] = [:], ambiguous: Set<String> = []
        func add(_ key: String, _ mail: MentionedMail) {
            if let old = found[key], old.threadId != mail.threadId { ambiguous.insert(key) }
            if found[key]?.subject == nil { found[key] = mail }
        }
        func walk(_ value: JSON) {
            switch value {
            case .array(let all): all.forEach(walk)
            case .object(let object):
                if let id = value["threadId"].string {
                    let mail = MentionedMail(threadId: id, from: value["from"].string, subject: value["subject"].string, date: value["date"].string)
                    add(id, mail)
                    if let card = value["cardRef"].string { add(card, mail) }
                }
                value["threadIds"].strings.forEach { add($0, MentionedMail(threadId: $0)) }
                object.values.forEach(walk)
            default: break
            }
        }
        for call in messages.flatMap(\.tools) where call.output["error"] == .null { walk(call.output) }
        return found.filter { !ambiguous.contains($0.key) }
    }

    /// Splits a reply into Markdown and the emails it points at. References the tools never returned are left out.
    public static func pieces(_ text: String, mentioned: [String: MentionedMail]) -> [Piece] {
        var result: [Piece] = []
        func markdown(_ text: Substring) {
            // Other markup is meant for the web app. An unfinished tag is still on its way.
            let plain = text.replacing(/(?i)<\/?(emails|email|email-detail|rule-suggestions?)\b[^>]*>/, with: "").replacing(/<\/?[a-zA-Z][^>\n]*$/, with: "")
                .trimmingCharacters(in: .newlines)
            if !plain.trimmingCharacters(in: .whitespaces).isEmpty { result.append(.markdown(plain)) }
        }
        var start = text.startIndex
        for match in text.matches(of: /(?is)<email(?:-detail)?\s([^>]*)>(.*?)<\/email(?:-detail)?\s*>/) {
            markdown(text[start..<match.range.lowerBound] + match.2)
            if let id = match.1.firstMatch(of: /(?i)(?:threadid|id)\s*=\s*["'“”]([^"'“”]+)["'“”]/), let mail = mentioned[String(id.1)] { result.append(.mail(mail)) }
            start = match.range.upperBound
        }
        markdown(text[start...])
        return result
    }

    // MARK: Markdown

    public enum Block: Hashable, Sendable {
        case heading(String), paragraph(String), item(marker: String, depth: Int, String), quote(String), code(String), table([[String]]), rule
    }

    /// The parts of Markdown that chat replies use. Emphasis and links inside a line are left to the text view.
    public static func blocks(_ markdown: String) -> [Block] {
        var result: [Block] = [], paragraph: [String] = [], code: [String]?, table: [[String]] = []
        func close() {
            if !paragraph.isEmpty { result.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
            if !table.isEmpty { result.append(.table(table)); table = [] }
        }
        for line in markdown.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if let lines = code { result.append(.code(lines.joined(separator: "\n"))); code = nil } else { close(); code = [] }
            } else if code != nil {
                code?.append(line)
            } else if trimmed.isEmpty {
                close()
            } else if let match = trimmed.wholeMatch(of: /#{1,6}\s+(.*?)\s*#*/) {
                close()
                result.append(.heading(String(match.1)))
            } else if trimmed.wholeMatch(of: /(-\s*){3,}|(\*\s*){3,}|_{3,}/) != nil {
                close()
                result.append(.rule)
            } else if let match = line.wholeMatch(of: /(\s*)([-*+]|\d{1,3}[.)])\s+(.*)/) {
                close()
                let marker = match.2.first!.isNumber ? String(match.2) : "•"
                result.append(.item(marker: marker, depth: min(match.1.count / 2, 4), String(match.3)))
            } else if trimmed.hasPrefix(">") {
                close()
                result.append(.quote(trimmed.drop { $0 == ">" || $0 == " " }.description))
            } else if trimmed.hasPrefix("|"), trimmed.hasSuffix("|"), trimmed.count > 1 {
                if !paragraph.isEmpty { close() }
                let cells = trimmed.dropFirst().dropLast().components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                if !cells.allSatisfy({ $0.wholeMatch(of: /:?-+:?/) != nil }) { table.append(cells) }
            } else {
                if !table.isEmpty { close() }
                paragraph.append(trimmed)
            }
        }
        if let code { result.append(.code(code.joined(separator: "\n"))) }
        close()
        return result
    }
}

// MARK: - Calls

public struct ChatSummary: Decodable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String?
    public var updatedAt: String
    public var date: Date? { try? Date(updatedAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
}

/// Why a rule acted on a message.
public struct RuleRun: Decodable, Hashable, Sendable, Identifiable {
    public struct Rule: Decodable, Hashable, Sendable {
        public var id, name: String
        /// Set for the rules that every Inbox Zero has.
        public var systemType: String?
        public var enabled: Bool?
    }
    public struct Action: Decodable, Hashable, Sendable { public var type: String; public var label: String? }
    public var id, status: String
    public var reason: String?
    public var rule: Rule?
    public var actionItems: [Action]
}

public struct SenderProfile: Decodable, Hashable, Sendable {
    public struct Context: Decodable, Hashable, Sendable {
        public struct Company: Decodable, Hashable, Sendable { public var name: String; public var description, industry, employeeCount, funding: String? }
        public var role: String?
        public var company: Company?
        public var sources: [String]
        public var confidence: String
    }
    public var status: String
    public var reason: String?
    public var context: Context?
}

/// Progress of a cleanup that runs on the server.
public struct CleanupJob: Decodable, Hashable, Sendable {
    public var status: String
    public var actedCount, failedCount: Int
    public var error: String?
}

extension MailService {
    /// The usual reason for a failed AI call is the model behind the server, not the mailbox.
    private func ai<T>(_ call: () async throws -> T) async throws -> T {
        do { return try await call() } catch MailError.paused { throw MailError.server("The AI on your server did not answer. Try again in a moment.") }
    }

    /// Asks the assistant. Returning means the server has the message; the stream then gives the reply as it grows.
    public func ask(_ texts: [String], chat: String, view: JSON?, handled: [String: [String]], account: String) async throws -> AsyncThrowingStream<ChatMessage, any Error> {
        var body: [String: JSON] = [
            "id": .string(chat), "supportsInlineEmailCards": .bool(true),
            "message": .object(["id": .string(UUID().uuidString.lowercased()), "role": .string("user"),
                                "parts": .array(texts.map { .object(["type": .string("text"), "text": .string($0)]) })]),
        ]
        body["mailView"] = view
        // What the user already did with the emails in the last reply, so the assistant does not do it again.
        let done = handled.filter { !$0.value.isEmpty }.map { JSON.object(["type": .string($0.key), "threadIds": .strings($0.value.suffix(200))]) }
        if !done.isEmpty { body["inlineActions"] = .array(done) }
        let data = try JSONEncoder().encode(body)
        let bytes = try await ai { try await server.stream("/api/chat", account: account, body: data) }
        return AsyncThrowingStream { continuation in
            let task = Task {
                var reply = ReplyBuilder(), line = Data()
                do {
                    // Split by hand: the system's line reader also breaks at characters that are legal inside JSON.
                    for try await byte in bytes {
                        guard byte == UInt8(ascii: "\n") else { line.append(byte); continue }
                        defer { line.removeAll(keepingCapacity: true) }
                        guard line.starts(with: Data("data: ".utf8)), let piece = try? JSONDecoder().decode(JSON.self, from: line.dropFirst(6)) else { continue }
                        if piece["type"].string == "error" { throw MailError.server(piece["errorText"].string ?? "The assistant stopped with an error.") }
                        if reply.add(piece) { continuation.yield(reply.message) }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func stopReply(_ id: String, chat: String, account: String) async throws {
        _ = try await server.data("POST", "/api/chat/\(chat.urlPath)/stop", account: account, body: Server.json(["activeStreamId": id]))
    }

    public func chats(account: String) async throws -> [ChatSummary] {
        struct Answer: Decodable { var chats: [ChatSummary] }
        let answer: Answer = try await server.get("/api/chats", account: account)
        return answer.chats
    }

    /// A stored chat, and whether the server is still writing a reply in it.
    public func chat(_ id: String, account: String) async throws -> (messages: [ChatMessage], busy: Bool) {
        let chat: JSON = try await server.get("/api/chats/\(id.urlPath)", account: account)
        return (chat["messages"].array.compactMap(ChatMessage.init(stored:)), chat["activeStreamId"].string != nil)
    }

    public func renameChat(_ id: String, _ name: String, account: String) async throws {
        _ = try await server.data("PATCH", "/api/chats/\(id.urlPath)", account: account, body: Server.json(["name": String(name.prefix(200))]))
    }

    public func deleteChat(_ id: String, account: String) async throws {
        _ = try await server.data("DELETE", "/api/chats/\(id.urlPath)", account: account)
    }

    /// Carries out what the assistant prepared, with the user's own text when they changed it.
    public func confirm(_ call: ToolCall, action: String, text: String?, message: String, chat: String, account: String) async throws -> JSON {
        var body: [String: Any] = ["chatId": chat, "chatMessageId": message, "toolCallId": call.id, "actionType": action]
        body["contentOverride"] = text
        let result: JSON = try await server.send("POST", "/api/chat/confirm-email-action", account: account, body: Server.json(body))
        await wake(account)
        return result
    }

    public func cleanup(_ id: String, account: String) async throws -> CleanupJob {
        try await server.get("/api/user/bulk-inbox-action/\(id.urlPath)", account: account)
    }

    /// Translates texts in order. The language is a tag such as "fi".
    public func translate(_ texts: [String], to language: String, account: String) async throws -> [String] {
        struct Answer: Decodable { var translations: [String] }
        var result: [String] = []
        for start in stride(from: 0, to: texts.count, by: 20) {
            let part = Array(texts[start..<min(start + 20, texts.count)])
            let answer: Answer = try await ai { try await server.send("POST", "/api/ai/translate", account: account, body: Server.json(["texts": part, "targetLanguage": language])) }
            guard answer.translations.count == part.count else { throw MailError.server("The translation came back incomplete. Try again.") }
            result += answer.translations
        }
        return result
    }

    /// A short continuation of the text before the cursor.
    public func continueWriting(_ text: String, account: String) async throws -> String {
        let data = try await ai { try await server.data("POST", "/api/ai/compose-autocomplete", account: account, body: Server.json(["prompt": String(text.suffix(4000))])) }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The rules that acted on these messages, by message id.
    public func ruleRuns(for messages: [Message]) async throws -> [String: [RuleRun]] {
        try await sorting(of: messages).mapValues { $0.filter { $0.rule != nil } }.filter { !$0.value.isEmpty }
    }

    /// The rules of a mailbox that are on.
    public func rules(account: String) async throws -> [RuleRun.Rule] {
        let all: [RuleRun.Rule] = try await server.get("/api/user/rules", account: account)
        return all.filter { $0.enabled != false }
    }

    /// What came of sorting these messages, by message id. A message that no rule fits has a run without a rule, and one that has
    /// not been sorted has none.
    public func sorting(of messages: [Message]) async throws -> [String: [RuleRun]] {
        guard let account = messages.first?.accountId else { return [:] }
        struct Answer: Decodable { var rulesMap: [String: [RuleRun]] }
        let answer: Answer = try await server.get("/api/user/executed-rules/batch", account: account,
                                                  query: ["messageIds": messages.suffix(50).map(\.id).joined(separator: ",")])
        return answer.rulesMap
    }

    /// Asks the server to research the sender on the public web.
    public func profile(of message: Message) async throws -> SenderProfile {
        try await ai { try await server.get("/api/user/public-contact-context/\(message.id.urlPath)", account: message.accountId) }
    }
}
