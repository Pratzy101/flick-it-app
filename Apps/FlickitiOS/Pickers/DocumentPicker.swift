import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Files picker. `asCopy: true` gives the app its own copy, so no security-scoped access is
/// needed while streaming; the copy is moved into the outgoing folder and deleted after use.
struct DocumentPicker: UIViewControllerRepresentable {
    let onOutcome: (PickerOutcome) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {
        context.coordinator.onOutcome = onOutcome
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onOutcome: onOutcome)
    }

    /// UIKit calls the delegate on the main thread; the SDK marks it main-actor.
    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onOutcome: (PickerOutcome) -> Void

        init(onOutcome: @escaping (PickerOutcome) -> Void) {
            self.onOutcome = onOutcome
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                onOutcome(.cancelled)
                return
            }
            let id = UUID()
            onOutcome(.loading(id))
            Task {
                do {
                    let staged = try await ItemLoader.loadDocument(at: url)
                    self.onOutcome(.picked(id, staged))
                } catch {
                    self.onOutcome(.failed(id, error.localizedDescription))
                }
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onOutcome(.cancelled)
        }
    }
}
