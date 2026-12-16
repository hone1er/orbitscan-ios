// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// Modular pairing & connection sheet: Bonjour/mDNS discovery, QR code scan, and manual LAN setup.
struct ConnectionSheetView: View {
    @ObservedObject var sync: OrbitSyncManager
    @ObservedObject var discovery: StudioDiscoveryManager

    @Binding var hubURL: String
    @Binding var sessionId: String
    @Binding var certPinSHA256: String
    @Binding var apiToken: String

    let currentResolution: String
    let onOpenQRScanner: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                // 1. Quick QR Code Pairing
                Section {
                    Button {
                        onOpenQRScanner()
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
                                hubURL = server.urlString
                                applyFieldsToSync()
                                sync.fetchSessions()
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
                                    if hubURL == server.urlString {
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

                // 3. Manual LAN Server & Session Picker
                Section {
                    TextField("Hub URL (e.g. https://orbitscan-studio.local:8443)", text: $hubURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    SecureField(
                        sync.authRequired ? "API Token (required)" : "API Token (optional)",
                        text: $apiToken
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    TextField("TLS Leaf SHA-256 Pin (optional)", text: $certPinSHA256)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        applyFieldsToSync()
                        sync.fetchSessions()
                    } label: {
                        HStack {
                            Label("Load Active Studio Sessions", systemImage: "tray.full")
                            Spacer()
                            if sync.isAuthenticating {
                                ProgressView()
                            }
                        }
                    }

                    if !sync.availableSessions.isEmpty {
                        Picker("Active Session", selection: $sessionId) {
                            ForEach(sync.availableSessions) { s in
                                Text("\(s.name) (\(s.frameCount) frames)").tag(s.id)
                            }
                        }
                    }

                    TextField("Session ID", text: $sessionId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Manual LAN & Session")
                } footer: {
                    Text("Self-signed local LAN certificates require one-time SHA-256 fingerprint confirmation unless explicitly pinned.")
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
                        applyFieldsToSync()
                        sync.connectToHub(resolution: currentResolution)
                        dismiss()
                    } label: {
                        HStack {
                            Spacer()
                            Text(sync.isConnected ? "Reconnect & Sync Clock" : "Connect to OrbitScan Studio")
                                .font(.headline)
                            Spacer()
                        }
                    }
                    .disabled(hubURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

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
            .sheet(item: $sync.pendingCertTrust) { pending in
                CertificateTrustSheetView(
                    pending: pending,
                    onTrust: { sync.approvePendingCertificate() },
                    onReject: { sync.rejectPendingCertificate() }
                )
            }
        }
    }

    private func applyFieldsToSync() {
        sync.hubBaseURL = hubURL.trimmingCharacters(in: .whitespacesAndNewlines)
        sync.sessionId = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        sync.pinnedCertSHA256 = certPinSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
        sync.apiToken = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
