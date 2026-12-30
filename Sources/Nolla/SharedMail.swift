import Foundation
import UniformTypeIdentifiers

/// What another app on the iPhone hands to Nolla. The share extension writes it down, and the app opens a message with it.
nonisolated struct SharedMail: Codable, Identifiable, Equatable {
    var id = UUID()
    var subject = "", text = ""
    /// In the order they came. Each is in a folder of its own, so that two can have one name.
    var files: [String] = []

    /// The place both can reach. Nil in a build without that entitlement, and on a Mac, which has no such extension.
    static var folder: URL? {
        #if os(iOS)
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.narqulie.nolla")?.appending(path: "Shared")
        #else
        nil
        #endif
    }
    /// Opens the app. It says nothing of the mail, since any app can use it.
    static let link = URL(string: "nolla-share://open")!
    private static let list = "mail.json"

    func place(in folder: URL) -> URL { folder.appending(path: id.uuidString) }
    func urls(in folder: URL) -> [URL] { files.enumerated().map { place(in: folder).appending(path: "\($0)/\($1)") } }

    /// Takes a copy of a file, which another app can delete at once.
    mutating func add(_ file: URL, name: String, in folder: URL) throws {
        var name = (name as NSString).lastPathComponent
        // "Screenshot at 12.30" has no ending, and without the right one a photo would not be taken for a photo.
        if !file.pathExtension.isEmpty, UTType(filenameExtension: (name as NSString).pathExtension) != UTType(filenameExtension: file.pathExtension) { name += ".\(file.pathExtension)" }
        let home = place(in: folder).appending(path: "\(files.count)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: file, to: home.appending(path: name))
        files.append(name)
    }

    /// Comes last: without the list the app takes no notice of the files.
    func save(in folder: URL) throws {
        try FileManager.default.createDirectory(at: place(in: folder), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: place(in: folder).appending(path: Self.list), options: .atomic)
    }

    func remove(from folder: URL) { try? FileManager.default.removeItem(at: place(in: folder)) }

    /// The oldest that waits. What an extension left half done a day ago goes.
    static func next(in folder: URL) -> SharedMail? {
        let places = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        for place in places.sorted(by: { date($0) < date($1) }) {
            if let data = try? Data(contentsOf: place.appending(path: list)), let mail = try? JSONDecoder().decode(Self.self, from: data) { return mail }
            if date(place) < .now - 86_400 { try? FileManager.default.removeItem(at: place) }
        }
        return nil
    }
}
