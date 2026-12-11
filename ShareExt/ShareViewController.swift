import AppKit
import SwiftUI

/// Principal class of the "Add to Immich" Share menu entry. Hosts the SwiftUI
/// sheet and hands the shared providers to `ShareModel`.
final class ShareViewController: NSViewController {
    private var model: ShareModel?

    override func loadView() {
        let model = ShareModel(
            providers: (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
                .flatMap { $0.attachments ?? [] },
            finish: { [weak self] in self?.extensionContext?.completeRequest(returningItems: nil) },
            cancel: { [weak self] in
                self?.extensionContext?.cancelRequest(
                    withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            })
        self.model = model
        let host = NSHostingView(rootView: ShareView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 360, height: 240)
        view = host
        preferredContentSize = host.frame.size
    }
}
