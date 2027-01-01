#if os(macOS)
import CoreServices
#endif
import Foundation
import NollaCore
import UniformTypeIdentifiers

/// Files from mail on their way to Quick Look or to disk.
enum Preview {
    private static var folder: URL { FileManager.default.temporaryDirectory.appending(path: "NollaPreview") }

    /// Pages, drawings and files that hold a link can fetch from the network when shown, so they are only saved.
    private static let onlySaved = [UTType.html, .svg, .webArchive, .emailMessage, .internetLocation, .internetShortcut, .executable, .application, .diskImage]
        + ["public.xhtml", "org.ietf.mhtml"].compactMap { UTType($0) }

    static func canShow(_ name: String) -> Bool {
        // An ending that the system does not know gets a type made up for it, which says nothing about the file.
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension), !type.isDynamic else { return false }
        return !onlySaved.contains { type.conforms(to: $0) }
    }

    static func file(_ data: Data, name: String) throws -> URL {
        let place = folder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = place.appending(path: name)
        try write(data, to: url)
        return url
    }

    /// Marks the file as downloaded, so Gatekeeper checks it before it runs.
    static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        #if os(macOS)
        var url = url, values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Nolla", kLSQuarantineTypeKey as String: kLSQuarantineTypeEmailAttachment]
        try url.setResourceValues(values)
        #endif
    }

    static func removeOldFiles() { try? FileManager.default.removeItem(at: folder) }

    /// The name comes from the sender: it must not reach outside the folder it is saved in.
    static func safeName(_ name: String) -> String {
        // Characters nobody sees can turn a name around, so that "fdp.app" reads as "ppa.pdf".
        let seen = String(String.UnicodeScalarView(name.unicodeScalars.filter { $0.properties.generalCategory != .format }))
        let safe = seen.replacing(/[\/:\x00-\x1F]/, with: "-").trimmingCharacters(in: ["."])
        return safe.isEmpty ? "attachment" : safe
    }

    /// A free name in a folder, so saving several files never replaces one.
    static func free(_ name: String, in folder: URL) -> URL {
        let base = (name as NSString).deletingPathExtension, ending = (name as NSString).pathExtension
        for number in 1... {
            let try_ = number == 1 ? name : "\(base) \(number)" + (ending.isEmpty ? "" : ".\(ending)")
            let url = folder.appending(path: try_)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return folder.appending(path: name)
    }
}
