import CryptoKit
import Foundation
import os

public enum MailError: Error, LocalizedError, Sendable {
    /// The Nolla session is gone; the user has to sign in again.
    case signedOut
    /// Google or Microsoft rejected the server's access to this mailbox.
    case reconnectAccount
    case paused(seconds: Double)
    case resetRequired
    case unsupported
    case draftGone
    /// The server refused, or could not do, what it was asked. Asking again changes nothing.
    case server(String)
    /// The server does not know this address: an older version, or a proxy whose server is away.
    case missing
    /// An answer that says nothing about the request, such as a proxy's page or a crash. It may work later.
    case noVerdict(String)

    public var errorDescription: String? {
        switch self {
        case .signedOut: "Your session has ended. Sign in again."
        case .reconnectAccount: "Inbox Zero lost access to this mailbox. Reconnect it in the web app."
        case .paused: "The mail server is busy. Try again in a moment."
        case .resetRequired: "The mailbox has to be synced again."
        case .unsupported, .missing: "The server does not support this."
        case .draftGone: "The draft is no longer in your mailbox."
        case .server(let message), .noVerdict(let message): message
        }
    }
}

/// Talks to one Inbox Zero server with the session cookie from sign-in.
public final class Server: Sendable {
    public let baseURL: URL
    private let cookie: String?
    private let session: URLSession

    public init(baseURL: URL, cookie: String?, protocolClasses: [AnyClass]? = nil) {
        self.baseURL = baseURL
        self.cookie = cookie
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 120
        if let protocolClasses { config.protocolClasses = protocolClasses }
        // The API never redirects, and following one could carry the cookie to another host.
        session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    static func json(_ object: [String: Any]) -> Data {
        // Bodies are built from strings, numbers and NSNull in this module.
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    func get<T: Decodable>(_ path: String, account: String? = nil, query: [String: String] = [:]) async throws -> T {
        try decode(try await data("GET", path, account: account, query: query))
    }

    func send<T: Decodable>(_ method: String, _ path: String, account: String? = nil, body: Data) async throws -> T {
        try decode(try await data(method, path, account: account, body: body))
    }

    /// A `/api/mail/v1` call. Adds the protocol version and a request id.
    func mail<T: Decodable>(_ path: String, method: String = "POST", account: String, _ body: [String: Any]) async throws -> T {
        var body = body
        body["protocolVersion"] = mailProtocolVersion
        body["requestId"] = UUID().uuidString
        return try await send(method, "/api/mail/v1/accounts/\(account)/\(path)", account: account, body: Self.json(body))
    }

    func data(_ method: String, _ path: String, account: String? = nil, query: [String: String] = [:],
              body: Data? = nil, headers: [String: String] = [:]) async throws -> Data {
        let (data, response) = try await session.data(for: request(method, path, account: account, query: query, body: body, headers: headers))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(status) { return data }
        throw Self.error(status: status, data: data)
    }

    /// An answer that arrives over time.
    func stream(_ path: String, account: String, body: Data) async throws -> URLSession.AsyncBytes {
        var request = request("POST", path, account: account, query: [:], body: body, headers: [:])
        // The assistant can work for minutes without a word.
        request.timeoutInterval = 800
        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(status) { return bytes }
        var data = Data()
        for try await byte in bytes.prefix(65_536) { data.append(byte) }
        throw Self.error(status: status, data: data)
    }

    private func request(_ method: String, _ path: String, account: String?, query: [String: String], body: Data?, headers: [String: String]) -> URLRequest {
        var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        parts.percentEncodedPath = path
        if !query.isEmpty {
            parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
            // URLComponents leaves "+" alone, and the server would read it as a space.
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        var request = URLRequest(url: parts.url!)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        if let account { request.setValue(account, forHTTPHeaderField: "X-Email-Account-ID") }
        request.setValue("nolla/\(Self.version)", forHTTPHeaderField: "x-inbox-zero-client")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) } catch {
            Logger.mail.error("Unexpected answer for \(String(describing: T.self)): \(error)")
            throw MailError.noVerdict("The server sent an answer this version of Nolla does not understand.")
        }
    }

    static func error(status: Int, data: Data) -> MailError {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if object?["status"] as? String == "reset_required" { return .resetRequired }
        if let error = object?["error"] as? [String: Any], let code = error["code"] as? String {
            let wait = (error["retryAfterMs"] as? Double ?? 1000) / 1000
            switch code {
            case "blocked_auth": return .reconnectAccount
            // Gmail counts by the minute, so an earlier try only uses up more of what the server needs too.
            case "throttled": return .paused(seconds: max(60, wait))
            case "unavailable": return .paused(seconds: wait)
            case "expired_position": return .resetRequired
            case "unsupported": return .unsupported
            case "unsupported_version": return .noVerdict("This server uses a newer mail protocol. Update Nolla.")
            default: return .server(error["message"] as? String ?? "The server refused the request (\(code)).")
            }
        }
        // One mailbox without permission says nothing about the session.
        if ["NO_REFRESH_TOKEN", "MICROSOFT_AUTH_EXPIRED"].contains(object?["errorCode"] as? String) { return .reconnectAccount }
        if status == 401 { return .signedOut }
        if object?["code"] as? String == "DRAFT_NOT_FOUND" { return .draftGone }
        // 502 to 504 come from a proxy whose server is away.
        if status == 429 { return .paused(seconds: 60) }
        if (502...504).contains(status) || status == 0 { return .paused(seconds: 30) }
        if status == 404, object == nil { return .missing }
        // What was sent did not pass the server's own check.
        let issues = (object?["error"] as? [String: Any])?["issues"] as? [[String: Any]]
        let message = object?["error"] as? String ?? issues?.first?["message"] as? String ?? "The server answered with status \(status)."
        // Inbox Zero marks the refusals it means.
        return object?["isKnownError"] as? Bool == true && status < 500 ? .server(message) : .noVerdict(message)
    }

    static let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

extension Logger {
    static let mail = Logger(subsystem: "com.narqulie.nolla", category: "mail")
}

// MARK: - Sign-in

/// Browser sign-in with PKCE, the flow the server offers to installed apps.
public struct SignIn: Sendable {
    public static let callbackScheme = "inboxzero"
    public let url: URL
    private let baseURL: URL
    private let verifier: String

    public init(baseURL: URL, provider: String) {
        self.baseURL = baseURL
        let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        verifier = bytes.base64URL
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        url = baseURL.appending(path: "/api/mobile-auth/browser-start")
            .appending(queryItems: [URLQueryItem(name: "provider", value: provider),
                                    URLQueryItem(name: "codeChallenge", value: challenge)])
    }

    /// Trades the code in the callback for a session cookie ("name=value").
    public func finish(callback: URL) async throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func item(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let code = item("code"), let state = item("state") else {
            throw MailError.server(item("error_description") ?? "Sign-in did not complete. Try again.")
        }
        var request = URLRequest(url: baseURL.appending(path: "/api/mobile-auth/exchange-code"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Server.json(["code": code, "state": state, "codeVerifier": verifier])
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Server.error(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
        }
        let headers = http.allHeaderFields as? [String: String] ?? [:]
        guard let cookie = HTTPCookie.cookies(withResponseHeaderFields: headers, for: baseURL)
            .first(where: { $0.name.contains("session_token") }) else {
            throw MailError.server("The server did not return a session.")
        }
        return "\(cookie.name)=\(cookie.value)"
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Keychain

/// The session lives in the Keychain, keyed by server address.
public enum Keychain {
    private static let service = "com.narqulie.nolla.session"

    private static func query(_ server: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: server.absoluteString]
    }

    public static func session(for server: URL) -> String? {
        var query = query(server)
        query[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func setSession(_ value: String?, for server: URL) throws {
        let removed = SecItemDelete(query(server) as CFDictionary)
        guard let value else {
            guard [errSecSuccess, errSecItemNotFound].contains(removed) else {
                throw MailError.server("The Keychain did not delete the session (\(removed)). Remove the entry \(service) in it yourself.")
            }
            return
        }
        var item = query(server)
        item[kSecValueData as String] = Data(value.utf8)
        #if os(iOS)
        // New mail is fetched while the iPhone is locked. The session does not travel to another device.
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw MailError.server("The Keychain refused to store the session (\(status)).")
        }
    }
}
