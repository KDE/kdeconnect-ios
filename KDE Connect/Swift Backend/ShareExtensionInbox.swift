/*
 * SPDX-FileCopyrightText: 2026 Albert Vaca Cintora <albertvaka@gmail.com>
 *
 * SPDX-License-Identifier: GPL-2.0-only OR GPL-3.0-only OR LicenseRef-KDE-Accepted-GPL
 */

// Shared between the app and the Share Extension.
//
// The Share Extension can't talk to other devices itself: the connections live
// in the app. Instead it copies the shared files into a "batch" folder in the
// App Group container, then opens the app with a URL that names that batch.
// The app then lets the user pick a device and sends the files.

import Foundation

enum ShareExtensionInbox {
    /// Set with the KDECONNECT_APP_GROUP build setting, which fills in
    /// the entitlements and the KDEConnectAppGroup key in Info.plist.
    static let appGroupIdentifier = Bundle.main.object(forInfoDictionaryKey: "KDEConnectAppGroup") as? String
    static let urlScheme = "kdeconnect"
    static let shareHost = "share"
    private static let batchQueryItem = "batch"
    
    /// Folder that holds one sub-folder per pending share.
    static var rootDirectory: URL? {
        guard let appGroupIdentifier else { return nil }
        return FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
            .appendingPathComponent("OutgoingShares", isDirectory: true)
    }
    
    /// Creates an empty folder for a new share and returns it.
    static func createBatchDirectory() throws -> URL {
        guard let root = rootDirectory else {
            throw CocoaError(.fileNoSuchFile)
        }
        let batch = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: true)
        return batch
    }
    
    /// URL that opens the app and asks it to send the files in `batchDirectory`.
    static func openAppURL(forBatch batchDirectory: URL) -> URL? {
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = shareHost
        components.queryItems = [URLQueryItem(name: batchQueryItem, value: batchDirectory.lastPathComponent)]
        return components.url
    }
    
    /// Returns the batch folder named by a URL from `openAppURL(forBatch:)`,
    /// or `nil` if the URL isn't a valid share request.
    static func batchDirectory(from url: URL) -> URL? {
        guard url.scheme == urlScheme,
              url.host == shareHost,
              let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == batchQueryItem })?.value,
              // Only accept names we generate, so the URL can't point outside the inbox
              UUID(uuidString: name) != nil,
              let root = rootDirectory
        else {
            return nil
        }
        let batch = root.appendingPathComponent(name, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: batch.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            return nil
        }
        return batch
    }
    
    /// All regular files inside a batch folder.
    static func files(inBatch batchDirectory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: batchDirectory,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else {
            return []
        }
        return enumerator
            .compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.path < $1.path }
    }
    
    static func removeBatch(_ batchDirectory: URL) {
        try? FileManager.default.removeItem(at: batchDirectory)
    }
    
    /// Deletes shares that were never sent, or that finished sending long ago.
    /// Files are read while they are being sent, so recent batches are kept.
    static func removeStaleBatches(olderThan age: TimeInterval = 24 * 60 * 60) {
        guard let root = rootDirectory,
              let batches = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.creationDateKey]
              )
        else {
            return
        }
        let cutoff = Date().addingTimeInterval(-age)
        for batch in batches {
            let created = try? batch.resourceValues(forKeys: [.creationDateKey]).creationDate
            if created ?? .distantPast < cutoff {
                removeBatch(batch)
            }
        }
    }
}
