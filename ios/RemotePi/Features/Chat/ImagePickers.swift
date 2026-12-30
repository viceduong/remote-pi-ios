import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Camera / photo-library picker (UIImagePickerController) — works on iOS 15.
/// `sourceType` selects camera vs library. Delivers one downscaled attachment.
struct SystemImagePicker: UIViewControllerRepresentable {
    let sourceType: UIImagePickerController.SourceType
    let onPick: (ImageAttachment) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = sourceType
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let parent: SystemImagePicker
        init(_ parent: SystemImagePicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage,
               let attachment = ImageEncoder.attachment(from: image) {
                parent.onPick(attachment)
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}

/// Files picker (UIDocumentPickerViewController) for image files — iOS 15.
/// Allows multiple; each readable image becomes a downscaled attachment.
struct ImageDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([ImageAttachment]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.image], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let parent: ImageDocumentPicker
        init(_ parent: ImageDocumentPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            var attachments: [ImageAttachment] = []
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), let image = UIImage(data: data),
                   let attachment = ImageEncoder.attachment(from: image) {
                    attachments.append(attachment)
                }
            }
            if !attachments.isEmpty { parent.onPick(attachments) }
            parent.dismiss()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.dismiss()
        }
    }
}

/// §17b: pick arbitrary files (any type) from the Files app. Copies each in and
/// delivers FileAttachments (bytes read now, uploaded at send time).
struct AnyDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([FileAttachment]) -> Void
    /// Called with a human reason when a pick produced no attachment, so the
    /// composer can surface why instead of appearing to do nothing.
    var onFail: ((String) -> Void)?
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let parent: AnyDocumentPicker
        init(_ parent: AnyDocumentPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            var files: [FileAttachment] = []
            var reasons: [String] = []
            for url in urls {
                let r = FileAttachmentLoader.loadResult(from: url)
                if let a = r.attachment { files.append(a) }
                else { reasons.append(r.reason ?? "unknown") }
            }
            if !files.isEmpty { parent.onPick(files) }
            if files.isEmpty && !reasons.isEmpty { parent.onFail?(reasons.joined(separator: ", ")) }
            parent.dismiss()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.dismiss()
        }
    }
}
