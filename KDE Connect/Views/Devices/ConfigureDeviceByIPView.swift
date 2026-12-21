/*
 * SPDX-FileCopyrightText: 2021 Lucas Wang <lucas.wang@tuta.io>
 *
 * SPDX-License-Identifier: GPL-2.0-only OR GPL-3.0-only OR LicenseRef-KDE-Accepted-GPL
 */

// Original header below:
//
//  ConfigureDeviceByIPView.swift
//  KDE Connect Test
//
//  Created by Lucas Wang on 2021-09-03.
//

#if !os(macOS)

import SwiftUI

struct ConfigureDeviceByIPView: View {
    @ObservedObject var kdeConnectSettingsForIPConfig: KdeConnectSettings = .shared
    @FocusState var focusedAddressID: UUID?
    
    final class DirectIPAddress: ObservableObject, Identifiable {
        let id = UUID()
        @Published var ip: String
        
        init(ip: String) {
            self.ip = ip
        }
    }
    
    private struct DirectIPRow: View {
        @ObservedObject var address: DirectIPAddress
        
        var body: some View {
            TextField("Device IP", text: $address.ip)
        }
    }
    
    @State var directIPs: [DirectIPAddress] = []

    var body: some View {
        List {
            Section(header: Text("Direct Handshake Devices"), footer: Text("Add the local IP addresses of other devices here if they're having trouble appearing in the automatic discovery.")) {
                ForEach(directIPs) { address in
                    DirectIPRow(address: address)
                        .focused($focusedAddressID, equals: address.id)
                        .onSubmit {
                            withAnimation {
                                filterAddresses()
                            }
                        }
                }
                .onDelete(perform: deleteAddress)
            }
        }
        .navigationTitle("Configure Devices By IP")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if let emptyIP = directIPs.first(where: { $0.ip.isEmpty }) {
                        focusedAddressID = emptyIP.id
                    } else {
                        let newAddress = DirectIPAddress(ip: "")
                        withAnimation {
                            directIPs.append(newAddress)
                        }
                        focusedAddressID = newAddress.id
                    }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .onDisappear(perform: filterAddresses)
        .onAppear {
            directIPs = kdeConnectSettingsForIPConfig.directIPs.map { DirectIPAddress(ip: $0) }
            filterAddresses()
        }
    }
    
    func deleteAddress(at offsets: IndexSet) {
        directIPs.remove(atOffsets: offsets)
        saveAddresses()
    }
    
    func filterAddresses() {
        directIPs.removeAll { $0.ip.isEmpty }
        saveAddresses()
    }
    
    func saveAddresses() {
        kdeConnectSettingsForIPConfig.directIPs = directIPs.map(\.ip)
    }
}

// struct ConfigureDeviceByIPView_Previews: PreviewProvider {
//     static var previews: some View {
//         ConfigureDeviceByIPView()
//     }
// }

#endif
