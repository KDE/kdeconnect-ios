/*
 * SPDX-FileCopyrightText: 2021 Lucas Wang <lucas.wang@tuta.io>
 *
 * SPDX-License-Identifier: GPL-2.0-only OR GPL-3.0-only OR LicenseRef-KDE-Accepted-GPL
 */

// Original header below:
//
//  KDE_Connect_App.swift
//  KDE Connect
//
//  Created by Lucas Wang on 2021-06-17.
//

#if !os(macOS)
import UIKit
#else
import UserNotifications
#endif
import SwiftUI

// Intentional naming
// swiftlint:disable:next type_name
@main struct KDE_Connect_App: App {
    @ObservedObject var kdeConnectSettingsForTopLevel: KdeConnectSettings = .shared
#if !os(macOS)
    @StateObject var alertManager: AlertManager = AlertManager()
    @State var pendingShare: PendingShare?
#else
    @StateObject var inAppNotificationManager: InAppNotificationManager
    @StateObject var notificationManager: NotificationManager
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State var grantedNotificationPermission: Bool = false
    @State var showingHelpWindow: Bool = false
    
    init() {
        let inAppNotificationManager = InAppNotificationManager()
        let notificationManager = NotificationManager(inAppNotificationManager)
        _inAppNotificationManager = StateObject(wrappedValue: inAppNotificationManager)
        _notificationManager = StateObject(wrappedValue: notificationManager)
    }
    
    func requestNotification() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, error in
            if error == nil {
                self.grantedNotificationPermission = true
            } else {
                self.grantedNotificationPermission = false
            }
        }
    }
#endif
    
    var body: some Scene {
#if !os(macOS)
        WindowGroup {
            ProtectedDataGate {
                MainTabView()
                    .preferredColorScheme(kdeConnectSettingsForTopLevel.chosenTheme)
                    .onAppear {
#if DEBUG
                        if ProcessInfo.processInfo.arguments.contains("setupScreenshotDevices") {
                            UIPreview.setupFakeDevices()
                        }
#endif
                        backgroundService.startDiscovery()
                        motionManager.gyroUpdateInterval = 0.025
                        ShareExtensionInbox.removeStaleBatches()
                        recoverPendingShare()
                    
                        UIApplication.shared.isIdleTimerDisabled = true
                    }
                    .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                        // None of the links are kept alive in background
                        backgroundService.refreshDiscovery()
                        recoverPendingShare()
                    }
                    .onReceive(NotificationCenter.default
                        .publisher(for: UIApplication
                            .didEnterBackgroundNotification)
                    ) { _ in
                        // Aggressively terminate the socket is the best way
                        // to prevent weird broken pipe/invalid socket issue
                        backgroundService.stopDiscovery()
                    }
                    .environmentObject(KdeConnectSettings.shared)
                    .environmentObject(connectedDevicesViewModel)
                    .environmentObject(alertManager)
                    .alert(
                        alertManager.currentAlert.title,
                        isPresented: $alertManager.alertPresent,
                        actions: alertManager.currentAlert.buttons,
                        message: alertManager.currentAlert.content
                    )
                    .onOpenURL { url in
                        // Files shared from other apps through the Share Extension
                        if pendingShare == nil, let share = PendingShare(url: url) {
                            pendingShare = share
                        }
                    }
                    .sheet(item: $pendingShare, onDismiss: recoverPendingShare) { share in
                        ShareToDeviceView(share: share)
                            .interactiveDismissDisabled()
                    }
            }
        }
#else
        WindowGroup("Connect", id: "connect") {
            MainView(grantedNotificationPermission: self.$grantedNotificationPermission, showingHelpWindow: self.$showingHelpWindow)
                .preferredColorScheme(kdeConnectSettingsForTopLevel.chosenTheme)
                .onAppear {
                    NSApplication.shared.applicationIconImage = NSImage(named: (kdeConnectSettingsForTopLevel.appIcon.rawValue ?? "AppIcon"))
                    requestNotification()
                    backgroundService.startDiscovery()
                }
                .environmentObject(notificationManager)
                .environmentObject(inAppNotificationManager)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willUpdateNotification)) { _ in
                    requestNotification()
                }
        }
        .commands {
            CommandMenu("Devices") {
                Button("Refresh Discovery") {
                    MainView.mainViewSingleton?.refreshDiscoveryAndList()
                }
                Button("Show Received Files in Finder") {
                    let fileManager = FileManager.default
                    do {
                        // see Share plugin
                        let documentDirectory = try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
                        NSWorkspace.shared.open(documentDirectory)
                    } catch {
                        print("Error showing received files in Finder \(error)")
                    }
                }
            }
        }
        .windowStyle(.hiddenTitleBar)
    
        WindowGroup("Help", id: "help") {
            HelpView(showingHelpWindow: self.$showingHelpWindow)
                .preferredColorScheme(kdeConnectSettingsForTopLevel.chosenTheme)
        }
        .windowStyle(.hiddenTitleBar)
        
        Settings {
            SettingsView(grantedNotificationPermission: self.$grantedNotificationPermission)
                .preferredColorScheme(kdeConnectSettingsForTopLevel.chosenTheme)
                .environmentObject(kdeConnectSettingsForTopLevel)
        }
#endif
    }

#if !os(macOS)
    private func recoverPendingShare() {
        guard pendingShare == nil else { return }
        for batch in ShareExtensionInbox.pendingBatchDirectories() {
            if let share = PendingShare(batchDirectory: batch) {
                pendingShare = share
                return
            }
        }
    }
#endif
}

#if !os(macOS)
private struct ProtectedDataGate<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var isUnlocked = UIApplication.shared.isProtectedDataAvailable
    
    var body: some View {
        if isUnlocked {
            content()
        } else {
            Color(.systemBackground)
                .ignoresSafeArea()
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                    isUnlocked = true
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    isUnlocked = UIApplication.shared.isProtectedDataAvailable
                }
        }
    }
}
#endif
