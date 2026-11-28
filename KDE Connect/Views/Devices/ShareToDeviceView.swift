/*
 * SPDX-FileCopyrightText: 2026 Albert Vaca Cintora <albertvaka@gmail.com>
 *
 * SPDX-License-Identifier: GPL-2.0-only OR GPL-3.0-only OR LicenseRef-KDE-Accepted-GPL
 */

#if !os(macOS)

import SwiftUI

/// Files handed over by the Share Extension, waiting for the user to pick a device.
struct PendingShare: Identifiable {
    let batchDirectory: URL
    let files: [URL]
    
    var id: URL { batchDirectory }
    
    init?(url: URL) {
        guard let batchDirectory = ShareExtensionInbox.batchDirectory(from: url) else {
            return nil
        }
        self.init(batchDirectory: batchDirectory)
    }

    init?(batchDirectory: URL) {
        guard ShareExtensionInbox.isPending(batchDirectory) else { return nil }
        let files = ShareExtensionInbox.files(inBatch: batchDirectory)
        guard !files.isEmpty else {
            ShareExtensionInbox.removeBatch(batchDirectory)
            return nil
        }
        self.batchDirectory = batchDirectory
        self.files = files
    }
}

struct ShareToDeviceView: View {
    let share: PendingShare
    @ObservedObject var viewModel: ConnectedDevicesViewModel = connectedDevicesViewModel
    @Environment(\.dismiss) private var dismiss
    
    /// Connected devices that accept files.
    private var deviceIds: [String] {
        viewModel.connectedDevices.keys.sorted().filter { deviceId in
            guard let device = backgroundService._devices[deviceId] else { return false }
            return device._pluginsEnableStatus[.share] as? Bool == true
                && device._plugins[.share] is Share
        }
    }
    
    var body: some View {
        NavigationView {
            List {
                Section {
                    if deviceIds.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Waiting for a device to connect…")
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 8)
                    } else {
                        ForEach(deviceIds, id: \.self) { deviceId in
                            Button {
                                send(to: deviceId)
                            } label: {
                                Label {
                                    Text(viewModel.connectedDevices[deviceId] ?? deviceId)
                                } icon: {
                                    Image(systemName: backgroundService._devices[deviceId]?
                                        ._deviceInfo.type.sfSymbolName ?? "wifi")
                                }
                                .foregroundColor(.primary)
                            }
                        }
                    }
                } header: {
                    Text("Send \(share.files.count) file(s) to")
                } footer: {
                    Text("Only connected devices with the Share plugin enabled are shown. If a device is missing, pull down or tap Refresh Discovery.")
                }
            }
            .refreshable {
                refreshDiscovery()
            }
            .onAppear {
                // Connections are dropped while the app is in the background,
                // so try to reconnect right away instead of waiting for devices to announce themselves.
                refreshDiscovery()
            }
            .navigationTitle("Share")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        ShareExtensionInbox.removeBatch(share.batchDirectory)
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(action: refreshDiscovery) {
                        Label("Refresh Discovery", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
    
    private func refreshDiscovery() {
        backgroundService.refreshDiscovery()
    }
    
    private func send(to deviceId: String) {
        guard let sharePlugin = backgroundService._devices[deviceId]?._plugins[.share] as? Share else {
            notificationHapticsGenerator.notificationOccurred(.error)
            return
        }
        // The files are left in place: they are read while being sent,
        // and removed later by ShareExtensionInbox.removeStaleBatches().
        sharePlugin.prepAndInitFileSend(fileURLs: share.files)
        ShareExtensionInbox.markBatchHandled(share.batchDirectory)
        notificationHapticsGenerator.notificationOccurred(.success)
        dismiss()
    }
}

#endif
