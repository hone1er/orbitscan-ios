// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// Modular pairing & connection sheet: Bonjour/mDNS discovery, QR code scan, and manual LAN setup.
struct ConnectionSheetView: View {
    @ObservedObject var sync: OrbitSyncManager
    @ObservedObject var discovery: StudioDiscoveryManager

    @ObservedObject var link: StudioLink

    @Environment(\.dismiss) private var dismiss
    @State private var isSyncingClock = false

    var body: some View {
        NavigationStack {
            Form {
                if sync.isConnected {
                    Section {
                        LabeledContent("Project", value: sync.studioScanName ?? "—")
                        LabeledContent("Delay", value: String(format: "%.0f ms", sync.rttMs))
                    } footer: {
                        Text("Photos go to the project that is open. Opening another one, here or on your Mac, changes it on both.")
                    }

                    if sync.cameraIsOpen { Section {
                        Button {
                            syncClock()
                        } label: {
                            Label(
                                isSyncingClock ? "Syncing…" : "Re-Sync Shutter Clock", systemImage: "clock.arrow.2.circlepath"
                            )
                        }
                        .disabled(isSyncingClock)
                        Button {
                            sync.triggerCapture(leadMs: 90)
                            dismiss()
                        } label: {
                            Label("Trigger Synced Studio Shot", systemImage: "bolt.horizontal.circle.fill")
                        }
                    } header: {
                        Text("Rig & Shutter Sync")
                    } footer: {
                        Text("A synced shot fires every camera connected to Studio at the same moment.")
                    } }
                }

                // 1. Quick QR Code Pairing
                Section {
                    Button {
                        link.sheet = .scanner
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.title2)
                                .foregroundColor(.cyan)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Scan OrbitScan Studio QR Code")
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                Text("Instant pairing from Studio's Connect modal or Bench QR sticker")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.bold())
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("Fast Pairing")
                }

                // 2. Bonjour / mDNS Auto-Discovery
                Section {
                    if discovery.servers.isEmpty {
                        HStack(spacing: 10) {
                            if discovery.isSearching {
                                ProgressView()
                            } else {
                                Image(systemName: "bonjour")
                                    .foregroundColor(.secondary)
                            }
                            Text(discovery.statusNote)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    } else {
                        ForEach(discovery.servers) { server in
                            Button {
                                link.connect(to: server.urlString)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(server.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundColor(.primary)
                                        Text("\(server.urlString) · \(server.serviceType)")
                                            .font(.caption.monospaced())
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if link.hubURL == server.urlString {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(.cyan)
                                    }
                                }
                            }
                        }
                    }

                    Button {
                        discovery.startBrowsing()
                    } label: {
                        Label("Refresh Local Network", systemImage: "arrow.clockwise")
                    }
                } header: {
                    Text("Discovered Macs (Bonjour / mDNS)")
                }

                // 3. Manual LAN Server
                Section {
                    TextField("Hub URL (e.g. https://orbitscan-studio.local:8443)", text: $link.hubURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("TLS Leaf SHA-256 Pin (optional)", text: $link.certPin)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Manual Connection")
                } footer: {
                    Text("The first connection asks you to confirm the Mac's certificate. If Studio is protected by an API token, the app asks for it next.\n\nTip: Plugging in USB-C to your Mac also connects automatically if Wi-Fi is slow or isolated.")
                }

                // 4. Persisted TOFU LAN TLS Certificates
                if !sync.trustedLocalCerts.isEmpty {
                    Section {
                        ForEach(sync.trustedLocalCerts.keys.sorted(), id: \.self) { host in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host)
                                        .font(.subheadline.weight(.medium))
                                    if let fp = sync.trustedLocalCerts[host] {
                                        Text("SHA-256: \(fp.prefix(16).uppercased())…")
                                            .font(.caption2.monospaced())
                                            .foregroundColor(.secondary)
                                    }
                                }
                                Spacer()
                                Button("Revoke", role: .destructive) {
                                    sync.revokeTrustedCertificate(forHost: host)
                                }
                                .font(.caption.bold())
                            }
                        }
                    } header: {
                        Text("Trusted Local Studio Certificates")
                    }
                }

                // 5. Connect / Disconnect Action
                Section {
                    Button {
                        link.connect()
                    } label: {
                        HStack {
                            Spacer()
                            Text(sync.isConnected ? "Reconnect & Sync Clock" : "Connect to OrbitScan Studio")
                                .font(.headline)
                            Spacer()
                        }
                    }
                    .disabled(link.hubURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if sync.wantsConnection {
                        Button("Disconnect", role: .destructive) {
                            sync.disconnect()
                        }
                    }
                } footer: {
                    Text("Status: \(sync.statusMessage)")
                }
            }
            .navigationTitle("Studio Connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                discovery.startBrowsing()
            }
            .onDisappear {
                discovery.stopBrowsing()
            }
        }
    }

    private func syncClock() {
        isSyncingClock = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        sync.runClockSyncBurst()
        // The burst takes a little over half a second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { isSyncingClock = false }
    }
}
