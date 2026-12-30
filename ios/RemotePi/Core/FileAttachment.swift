import Foundation
import UniformTypeIdentifiers

/// A picked non-image file held in the composer (§17b). Unlike an image, the
/// bytes are not inlined into the prompt — they are streamed to the server via
/// POST /files, which returns a temp path the prompt then references. Kept here
/// until the message is actually sent.
struct FileAttachment: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let mimeType: String
    let data: Data

    static func == (lhs: FileAttachment, rhs: FileAttachment) -> Bool { lhs.id == rhs.id }

    /// Human-ish size for the composer chip ("12 KB", "3.4 MB").
    var sizeLabel: String {
        let bytes = Double(data.count)
        if bytes >= 1_048_576 { return String(format: "%.1f MB", bytes / 1_048_576) }
        if bytes >= 1024 { return String(format: "%.0f KB", bytes / 1024) }
        return "\(data.count) B"
    }
}

enum FileAttachmentLoader {
    /// Per-file byte cap mirroring the server's upload route limit (256 MB).
    static let maxBytes = 256 * 1024 * 1024

    /// Read a picked file URL into a FileAttachment, or nil if unreadable or
    /// over the size cap. Uses a coordinated read: a Files-provider / iCloud
    /// item may be a placeholder that a plain `Data(contentsOf:)` reads as
    /// empty (or throws), which silently produced no attachment. NSFileCoordinator
    /// materializes it first. Security-scoped access is started when the URL
    /// grants it (a plain asCopy temp URL does not, and that is fine).
    static func load(from url: URL) -> FileAttachment? {
        loadResult(from: url).attachment
    }

    /// Full result: the attachment on success, else a reason string. The picker
    /// surfaces the reason as an error chip so a failed pick is never silent.
    static func loadResult(from url: URL) -> (attachment: FileAttachment?, reason: String?) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var data: Data?
        var readError: Error?
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { readURL in
            do { data = try Data(contentsOf: readURL, options: .mappedIfSafe) }
            catch { readError = error }
        }
        if let coordError { return (nil, "coordinate: \(coordError.code)") }
        if let readError { return (nil, "read: \((readError as NSError).code)") }
        guard let bytes = data else { return (nil, "no data") }
        if bytes.isEmpty { return (nil, "empty file") }
        if bytes.count > maxBytes { return (nil, "too big (\(bytes.count / 1_048_576)MB)") }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return (FileAttachment(name: url.lastPathComponent, mimeType: mime, data: bytes), nil)
    }
}
