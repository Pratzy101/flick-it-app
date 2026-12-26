import FlickCore
import SwiftUI
import UIKit

/// Entry point for Share → Flick-it. Hosts SwiftUI and sends straight from the extension.
final class ShareViewController: UIViewController {
    private let model = SenderModel(context: .shareExtension)

    override func viewDidLoad() {
        super.viewDidLoad()
        // A share sheet swiped away mid-send leaves its copies behind; clear leftovers first.
        OutgoingFiles.removeAll()
        let extensionItems = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let providers = extensionItems.flatMap { $0.attachments ?? [] }
        // Some apps share text only as the item's own content, with no attachment.
        let fallbackText = extensionItems
            .compactMap { $0.attributedContentText?.string }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let root = BatchFlickView(
            model: model,
            providers: providers,
            fallbackText: fallbackText,
            finish: { [weak self] in self?.finish() },
            cancel: { [weak self] in self?.cancel() }
        )
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)
        model.startDiscovery()
    }

    private func finish() {
        model.stopDiscovery()
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func cancel() {
        model.stopDiscovery()
        extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }
}
