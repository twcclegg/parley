import Foundation

/// A file to hand Claude, such as a zip downloaded on the phone. It goes to the server as it
/// is, and Claude gets its path there.
public struct FileAttachment: Sendable, Equatable, Hashable, Identifiable {
    public let id: UUID
    /// The file's name, as it'll be saved on the server.
    public let name: String
    public let size: Int
    /// The app's own copy, read when sending.
    public let url: URL

    public init(id: UUID = UUID(), name: String, size: Int, url: URL) {
        self.id = id
        self.name = Self.safeName(name)
        self.size = size
        self.url = url
    }

    /// A name that can't climb out of the upload folder or hide itself.
    public static func safeName(_ name: String) -> String {
        var safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\0", with: "")
        while safe.hasPrefix(".") { safe.removeFirst() }
        safe = safe.trimmingCharacters(in: .whitespacesAndNewlines)
        return safe.isEmpty ? "file" : safe
    }
}
