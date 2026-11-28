/*
 * SPDX-FileCopyrightText: 2026 Albert Vaca Cintora <albertvaka@gmail.com>
 *
 * SPDX-License-Identifier: GPL-2.0-only OR GPL-3.0-only OR LicenseRef-KDE-Accepted-GPL
 */

// Shared between the app and the Share Extension.
//
// The Share Extension can't talk to other devices itself: the connections live
// in the app. Instead it copies the shared files into a "batch" folder in the
// App Group container, then marks it ready and opens the app with a URL naming it.
// The app also checks for ready batches when opened manually.
// The app then lets the user pick a device and sends the files.

import Foundation

enum ShareExtensionInbox {
    /// Set with the KDECONNECT_APP_GROUP build setting, which fills in
    /// the entitlements and the KDEConnectAppGroup key in Info.plist.
    static let appGroupIdentifier = Bundle.main.object(forInfoDictionaryKey: "KDEConnectAppGroup") as? String
    static let urlScheme = "kdeconnect"
    static let shareHost = "share"
    private static let batchQueryItem = "batch"
    private static let pendingMarkerName = ".pending"
    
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

    /// Publish only after copying finishes, so the app never imports a partial batch.
    static func markBatchReady(_ batchDirectory: URL) throws {
        try Data().write(to: pendingMarker(inBatch: batchDirectory), options: .atomic)
    }

    static func isPending(_ batchDirectory: URL) -> Bool {
        FileManager.default.fileExists(atPath: pendingMarker(inBatch: batchDirectory).path)
    }

    /// Stop offering a batch without removing files that may still be sending.
    static func markBatchHandled(_ batchDirectory: URL) {
        try? FileManager.default.removeItem(at: pendingMarker(inBatch: batchDirectory))
    }

    static func pendingBatchDirectories(in root: URL? = rootDirectory) -> [URL] {
        guard let root,
              let batches = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey]
              )
        else {
            return []
        }
        return batches
            .filter {
                UUID(uuidString: $0.lastPathComponent) != nil
                    && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                    && isPending($0)
            }
            .sorted { $0.path < $1.path }
    }

    private static func pendingMarker(inBatch batchDirectory: URL) -> URL {
        batchDirectory.appendingPathComponent(pendingMarkerName)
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
    
    /// All shared regular files inside a batch folder, excluding handoff metadata.
    static func files(inBatch batchDirectory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: batchDirectory,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else {
            return []
        }
        var files: [URL] = []
        for case let file as URL in enumerator {
            if enumerator.level == 1 && file.lastPathComponent == pendingMarkerName {
                continue
            }
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                files.append(file)
            }
        }
        return files.sorted { $0.path < $1.path }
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
