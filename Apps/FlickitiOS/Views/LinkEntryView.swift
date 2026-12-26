import SwiftUI

/// Type or paste a web link. Only http and https with a host get through.
/// Shown in a sheet inside a NavigationStack (the caller provides it).
struct LinkEntryView: View {
    let onNext: (URL) -> Void
    let onCancel: () -> Void

    @State private var draft = LinkDraft()
    @FocusState private var isFocused: Bool

    init(onNext: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
        self.onNext = onNext
        self.onCancel = onCancel
    }

    var body: some View {
        Form {
            Section {
                TextField("example.com", text: $draft.text)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .focused($isFocused)
                    .onSubmit(next)
                    .accessibilityLabel(Text("Link"))
                pasteButton
            } footer: {
                if showsError {
                    Text("Enter an http or https link, like https://apple.com.")
                        .foregroundStyle(.red)
                } else {
                    Text("Links open as a new tab in your Mac's default browser.")
                }
            }
        }
        .navigationTitle("Send a Link")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: onCancel)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Next", action: next)
                    .disabled(parsed == nil)
            }
        }
        .onAppear { isFocused = true }
    }

    /// PasteButton reads the clipboard only when tapped, so iOS shows no paste prompt.
    private var pasteButton: some View {
        let draft = self.draft
        return PasteButton(payloadType: URL.self) { @Sendable urls in
            // Explicitly @Sendable: don't assume which thread the paste is delivered on.
            guard let text = urls.first?.absoluteString else { return }
            Task { @MainActor in
                draft.text = text
            }
        }
        .buttonBorderShape(.capsule)
        .labelStyle(.titleAndIcon)
    }

    private var parsed: URL? {
        LinkValidator.parse(draft.text)
    }

    private var showsError: Bool {
        !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && parsed == nil
    }

    private func next() {
        guard let url = parsed else { return }
        onNext(url)
    }
}

@MainActor
@Observable
final class LinkDraft {
    var text = ""
}
