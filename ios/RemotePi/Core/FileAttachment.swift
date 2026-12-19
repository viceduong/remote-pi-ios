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
    /// Per-file byte cap mirroring the server's 25 MB limit.
    static let maxBytes = 25 * 1024 * 1024

    /// Read a security-scoped file URL into a FileAttachment, or nil if it is
    /// unreadable or over the size cap.
    static func load(from url: URL) -> FileAttachment? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= maxBytes else { return nil }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return FileAttachment(name: url.lastPathComponent, mimeType: mime, data: data)
    }
}
