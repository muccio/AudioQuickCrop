import AppKit
import SwiftUI
import UniformTypeIdentifiers

final class ActionViewController: NSViewController {
    private var scopedURL: URL?
    private var isAccessingSecurityScope = false

    override func loadView() {
        self.view = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 280))
        self.preferredContentSize = NSSize(width: 540, height: 280)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        Task { @MainActor in
            guard let url = await extractAudioURL() else {
                cancelExtension()
                return
            }
            scopedURL = url
            isAccessingSecurityScope = url.startAccessingSecurityScopedResource()
            embedCropView(for: url)
        }
    }

    @MainActor
    private func embedCropView(for url: URL) {
        let cropView = CropView(
            sourceURL: url,
            onComplete: { [weak self] in
                self?.completeExtension()
            },
            onCancel: { [weak self] in
                self?.cancelExtension()
            }
        )
        let hosting = NSHostingController(rootView: cropView)
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)

        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func releaseSecurityScope() {
        if isAccessingSecurityScope, let scopedURL {
            scopedURL.stopAccessingSecurityScopedResource()
            isAccessingSecurityScope = false
        }
    }

    private func completeExtension() {
        releaseSecurityScope()
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    private func cancelExtension() {
        releaseSecurityScope()
        let error = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        extensionContext?.cancelRequest(withError: error)
    }

    private func extractAudioURL() async -> URL? {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            return nil
        }

        for item in items {
            guard let attachments = item.attachments else { continue }
            for provider in attachments {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                   let url = await loadURL(from: provider, typeIdentifier: UTType.fileURL.identifier) {
                    return url
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.audio.identifier),
                   let url = await loadURL(from: provider, typeIdentifier: UTType.audio.identifier) {
                    return url
                }
            }
        }
        return nil
    }

    private func loadURL(from provider: NSItemProvider, typeIdentifier: String) async -> URL? {
        if let directURL: URL = await withCheckedContinuation({ continuation in
            provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let nsurl = item as? NSURL, let url = nsurl as URL? {
                    continuation.resume(returning: url)
                } else if let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let str = item as? String, let url = URL(string: str), url.isFileURL {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }) {
            return directURL
        }

        return await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { tempURL, _ in
                guard let tempURL else {
                    continuation.resume(returning: nil)
                    return
                }
                let copyDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("AudioQuickCrop-\(UUID().uuidString)", isDirectory: true)
                let dst = copyDir.appendingPathComponent(tempURL.lastPathComponent)
                do {
                    try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: tempURL, to: dst)
                    continuation.resume(returning: dst)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
