import UIKit
import UniformTypeIdentifiers

/// Takes what is shared, hands it to the app and opens it. The message is written there, where the mail and the accounts are.
final class ShareController: UIViewController {
    private let wheel = UIActivityIndicatorView(style: .large)
    private var started = false

    override func viewDidLoad() {
        super.viewDidLoad()
        wheel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wheel)
        NSLayoutConstraint.activate([wheel.centerXAnchor.constraint(equalTo: view.centerXAnchor), wheel.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        wheel.startAnimating()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task {
            do {
                guard let folder = SharedMail.folder else { throw CocoaError(.fileNoSuchFile) }
                let mail = try await collect(in: folder)
                try mail.save(in: folder)
                if await openApp() { finish() } else { say("Open Nolla to write the message.", nil) }
            } catch { say("This Could Not Be Shared", error.localizedDescription) }
        }
    }

    private func collect(in folder: URL) async throws -> SharedMail {
        var mail = SharedMail(), texts: [String] = [], whole = false
        // What was copied before something failed is of no use.
        defer { if !whole { mail.remove(from: folder) } }
        func add(_ text: String?) {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, !texts.contains(text) else { return }
            texts.append(text)
        }
        for item in extensionContext?.inputItems as? [NSExtensionItem] ?? [] {
            if mail.subject.isEmpty { mail.subject = item.attributedTitle?.string ?? "" }
            let given = item.attributedContentText?.string
            var isPage = false
            for provider in item.attachments ?? [] {
                func has(_ type: UTType) -> Bool { provider.hasItemConformingToTypeIdentifier(type.identifier) }
                if !has(.fileURL), has(.url) {
                    isPage = true
                    add(try await load(provider, .url) { ($0 as? URL)?.absoluteString })
                } else if !has(.fileURL), has(.plainText) {
                    add(try await load(provider, .plainText) { $0 as? String ?? ($0 as? Data).flatMap { String(data: $0, encoding: .utf8) } })
                } else if let type = provider.registeredTypeIdentifiers.first(where: { UTType($0) == .jpeg }) ?? provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true && UTType($0) != .fileURL }) {
                    // The file is gone when the closure ends, so it is copied inside.
                    mail = try await copy(provider, type, into: mail, folder)
                } else { throw CocoaError(.fileReadUnsupportedScheme) }
            }
            // A browser gives the name of the page here.
            if isPage, mail.subject.isEmpty { mail.subject = given ?? "" } else { add(given) }
        }
        mail.text = texts.joined(separator: "\n\n")
        guard !mail.text.isEmpty || !mail.files.isEmpty else { throw CocoaError(.fileReadUnsupportedScheme) }
        whole = true
        return mail
    }

    private func load(_ provider: NSItemProvider, _ type: UTType, _ read: @escaping @Sendable (Any?) -> String?) async throws -> String? {
        try await withCheckedThrowingContinuation { done in
            provider.loadItem(forTypeIdentifier: type.identifier) { item, error in
                if let error { done.resume(throwing: error) } else { done.resume(returning: read(item)) }
            }
        }
    }

    private func copy(_ provider: NSItemProvider, _ type: String, into mail: SharedMail, _ folder: URL) async throws -> SharedMail {
        let given = provider.suggestedName
        return try await withCheckedThrowingContinuation { done in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { file, error in
                guard let file else { return done.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
                var mail = mail
                done.resume(with: Result { try mail.add(file, name: given ?? file.lastPathComponent, in: folder); return mail })
            }
        }
    }

    /// An extension has no app object of its own, but the one it lives in stands in its responder chain.
    private func openApp() async -> Bool {
        var responder: UIResponder? = self
        while let now = responder {
            if let app = now as? UIApplication { return await app.open(SharedMail.link) }
            responder = now.next
        }
        return false
    }

    private func say(_ title: String, _ text: String?) {
        wheel.stopAnimating()
        let alert = UIAlertController(title: title, message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in self?.finish() })
        present(alert, animated: true)
    }

    private func finish() { extensionContext?.completeRequest(returningItems: nil) }
}
