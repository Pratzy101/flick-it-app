import PhotosUI
import SwiftUI

/// What a picker reports back. Shared by `PhotoPicker` and `DocumentPicker`.
/// `loading` comes first so the caller can close the picker and show progress; the later result
/// carries the same ID so a cancelled load can be recognised and discarded.
enum PickerOutcome {
    case cancelled
    case loading(UUID)
    case picked(UUID, StagedItem)
    case failed(UUID, String)
}

/// The system photo picker. Runs out of process, so it needs no Photos library permission.
/// `.current` asks for the asset as stored, so photos and videos are sent as originals.
struct PhotoPicker: UIViewControllerRepresentable {
    let onOutcome: (PickerOutcome) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {
        context.coordinator.onOutcome = onOutcome
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onOutcome: onOutcome)
    }

    /// PhotosUI calls the delegate on the main thread; the SDK marks it main-actor.
    @MainActor
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var onOutcome: (PickerOutcome) -> Void

        init(onOutcome: @escaping (PickerOutcome) -> Void) {
            self.onOutcome = onOutcome
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider else {
                onOutcome(.cancelled)
                return
            }
            let id = UUID()
            onOutcome(.loading(id))
            Task {
                do {
                    // Copies the original file out of the provider; never reads it into memory.
                    let staged = try await ItemLoader.loadMedia(from: provider)
                    self.onOutcome(.picked(id, staged))
                } catch {
                    self.onOutcome(.failed(id, error.localizedDescription))
                }
            }
        }
    }
}
