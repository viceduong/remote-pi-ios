import UIKit

/// Presents a UIKit text-input alert. SwiftUI's `.alert { TextField }` is
/// iOS 16+ — on iOS 15 the field is silently dropped — so renaming (and any
/// other single-field prompt) uses UIAlertController directly.
enum TextPrompt {
    @MainActor
    static func present(title: String, message: String? = nil, initial: String,
                        placeholder: String = "", confirm: String = "Save",
                        onConfirm: @escaping (String) -> Void) {
        guard let presenter = topViewController() else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addTextField { tf in
            tf.text = initial
            tf.placeholder = placeholder
            tf.clearButtonMode = .whileEditing
            tf.autocapitalizationType = .sentences
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: confirm, style: .default) { _ in
            onConfirm(alert.textFields?.first?.text ?? "")
        })
        presenter.present(alert, animated: true)
    }

    @MainActor
    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.keyWindow?.rootViewController
            ?? scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}
