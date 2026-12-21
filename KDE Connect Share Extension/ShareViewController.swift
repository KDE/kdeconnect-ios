/*
 * SPDX-FileCopyrightText: 2026 Albert Vaca Cintora <albertvaka@gmail.com>
 *
 * SPDX-License-Identifier: GPL-2.0-only OR GPL-3.0-only OR LicenseRef-KDE-Accepted-GPL
 */

// Makes KDE Connect show up in the system share sheet (e.g. when sharing
// photos from the Photos app). The shared items are copied into the App Group
// container and the app is opened to choose the device to send them to.

import UIKit
import UniformTypeIdentifiers
import os

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let logger = Logger(subsystem: "org.kde.kdeconnect.ShareExtension", category: "Share")
    private let spinner = UIActivityIndicatorView(style: .large)
    private let messageLabel = UILabel()
    private var started = false
    
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        
        spinner.startAnimating()
        messageLabel.text = NSLocalizedString("Preparing files…", comment: "")
        messageLabel.textAlignment = .center
        messageLabel.numberOfLines = 0
        messageLabel.font = .preferredFont(forTextStyle: .body)
        
        let stack = UIStackView(arrangedSubviews: [spinner, messageLabel])
        stack.axis = .vertical
        stack.spacing = 16
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
        ])
        
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .cancel, target: self, action: #selector(cancel)
        )
    }
    
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task { await importAndHandOff() }
    }
    
    @objc private func cancel() {
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }
    
    @MainActor
    private func importAndHandOff() async {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
        
        let batch: URL
        do {
            batch = try ShareExtensionInbox.createBatchDirectory()
        } catch {
            logger.fault("Can't create share inbox: \(error.localizedDescription, privacy: .public)")
            showError(NSLocalizedString("KDE Connect can't access its shared storage.", comment: ""))
            return
        }
        
        var copied = 0
        for (index, provider) in providers.enumerated() {
            // One sub-folder per item so files with the same name don't clash
            let itemDirectory = batch.appendingPathComponent(String(index), isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: itemDirectory, withIntermediateDirectories: true)
                try await copy(provider, into: itemDirectory)
                copied += 1
            } catch {
                logger.error("Skipping shared item \(index): \(error.localizedDescription, privacy: .public)")
            }
        }
        
        guard copied > 0, let url = ShareExtensionInbox.openAppURL(forBatch: batch) else {
            ShareExtensionInbox.removeBatch(batch)
            showError(NSLocalizedString("None of the shared items could be read.", comment: ""))
            return
        }
        
        do {
            try ShareExtensionInbox.markBatchReady(batch)
        } catch {
            ShareExtensionInbox.removeBatch(batch)
            logger.error("Can't save pending share: \(error.localizedDescription, privacy: .public)")
            showError(NSLocalizedString("KDE Connect can't access its shared storage.", comment: ""))
            return
        }

        if openContainingApp(url) {
            extensionContext?.completeRequest(returningItems: nil)
        } else {
            showError(NSLocalizedString("Open KDE Connect to choose the device to send the files to.", comment: ""))
        }
    }
    
    // MARK: - Copying shared items
    
    /// Picks the best data type the item offers, preferring the original file.
    private func preferredTypeIdentifier(of provider: NSItemProvider) -> String? {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        // Directories (e.g. Live Photo bundles) can't be sent; their still image is offered too.
        return (types.first { $0.conforms(to: .data) && !$0.conforms(to: .directory) }
                ?? types.first { $0.conforms(to: .item) && !$0.conforms(to: .directory) })?
            .identifier
    }
    
    private func copy(_ provider: NSItemProvider, into directory: URL) async throws {
        guard let typeIdentifier = preferredTypeIdentifier(of: provider) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let fallbackName = fileName(for: provider, typeIdentifier: typeIdentifier)
        
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // The temporary file is deleted once this handler returns, so copy it right away.
                _ = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
                    do {
                        guard let url = url else {
                            throw error ?? CocoaError(.fileReadUnknown)
                        }
                        if Self.isBplist(url) && provider.canLoadObject(ofClass: UIImage.self) {
                            throw ShareError.imageWasBplist
                        }
                        var name = url.lastPathComponent.isEmpty ? fallbackName : url.lastPathComponent
                        if (name as NSString).pathExtension.isEmpty,
                           let ext = UTType(typeIdentifier)?.preferredFilenameExtension {
                            name += ".\(ext)"
                        }
                        try FileManager.default.copyItem(at: url, to: directory.appendingPathComponent(name))
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } catch ShareError.imageWasBplist {
            // Apps that share an image object instead of an image file can give us the
            // object saved as a binary plist. Load the image from it and save it as PNG.
            logger.info("Shared image is a bplist, loading it as a UIImage instead")
            let image = try await loadImage(provider, typeIdentifier: typeIdentifier)
            guard let data = image.pngData() else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let name = (fallbackName as NSString).deletingPathExtension + ".png"
            try data.write(to: directory.appendingPathComponent(name))
        }
    }
    
    private enum ShareError: Error {
        case imageWasBplist
    }
    
    private static func isBplist(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return handle.readData(ofLength: 6) == Data("bplist".utf8)
    }
    
    /// Loads the shared UIImage, unarchiving it from the raw data if it can't be loaded directly.
    private func loadImage(_ provider: NSItemProvider, typeIdentifier: String) async throws -> UIImage {
        do {
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UIImage, Error>) in
                _ = provider.loadObject(ofClass: UIImage.self) { object, error in
                    if let image = object as? UIImage {
                        continuation.resume(returning: image)
                    } else {
                        continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile))
                    }
                }
            }
        } catch {
            let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                _ = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, dataError in
                    if let data = data {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(throwing: dataError ?? error)
                    }
                }
            }
            guard let image = try? NSKeyedUnarchiver.unarchivedObject(ofClass: UIImage.self, from: data) else {
                throw error
            }
            return image
        }
    }
    
    private func fileName(for provider: NSItemProvider, typeIdentifier: String) -> String {
        let base = provider.suggestedName ?? "Shared"
        guard let ext = UTType(typeIdentifier)?.preferredFilenameExtension,
              (base as NSString).pathExtension.isEmpty
        else {
            return base
        }
        return "\(base).\(ext)"
    }
    
    // MARK: - Opening the app
    
    /// Extensions can't use UIApplication.shared, so find the application
    /// object in the responder chain instead. This is the same approach used
    /// by other App Store apps (e.g. LocalSend, through the share_handler plugin),
    /// including the split between iOS 18+ and older versions.
    private func openContainingApp(_ url: URL) -> Bool {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                if #available(iOS 18.0, *) {
                    application.open(url, options: [:], completionHandler: nil)
                } else {
                    // Before iOS 18 only the deprecated openURL: works from an extension.
                    // It's not visible to Swift, so call it by name.
                    let openURL = NSSelectorFromString("openURL:")
                    guard application.responds(to: openURL) else { return false }
                    application.perform(openURL, with: url)
                }
                return true
            }
            responder = current.next
        }
        logger.error("Couldn't find UIApplication in the responder chain")
        return false
    }
    
    // MARK: - Errors
    
    private func showError(_ message: String) {
        spinner.stopAnimating()
        spinner.isHidden = true
        messageLabel.text = message
        navigationItem.leftBarButtonItem = nil
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self, action: #selector(done)
        )
        if navigationController == nil {
            // No navigation bar to hold the button; close on tap instead.
            view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(done)))
        }
    }
    
    @objc private func done() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}
