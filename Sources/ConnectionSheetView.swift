// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// Modular pairing & connection sheet: Bonjour/mDNS discovery, QR code scan, and manual LAN setup.
struct ConnectionSheetView: View {
    @ObservedObject var sync: OrbitSyncManager
    @ObservedObject var discovery: StudioDiscoveryManager

    @ObservedObject var link: StudioLink

    @Environment(\.dismiss) private var dismiss
    @State private var isSyncingClock = false
    @State private var showAdvancedPin = false
    @AppStorage("orbitscan.staySignedIn") private var staySignedIn = false
    @State private var hasSavedToken = false

    private var trimmedHubURL: String {
        link.hubURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var pinValidation: CertPinValidation {
        ConnectionValidation.validateCertPin(link.certPin)
    }

    private var statusDotColor: Color {
        if sync.wantsConnection { return .orange }
        if !sync.statusMessage.isEmpty && sync.statusMessage != "Disconnected" { return .red }
        return .gray
    }

    var body: some View {
        NavigationStack {
            Form {
                if !sync.isConnected {
                    statusSection
                }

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
                        link.openScanner()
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
                                link.connect(to: server.urlString, keepToken: staySignedIn)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(server.name)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundColor(.primary)
                                            if server.authRequired == true {
                                                Image(systemName: "lock.fill")
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                                    .accessibilityLabel("Requires API token")
                                            }
                                        }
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
                        .submitLabel(.go)
                        .onSubmit {
                            if !trimmedHubURL.isEmpty { link.connect(keepToken: staySignedIn) }
                        }
                } header: {
                    Text("Manual Connection")
                } footer: {
                    Text("The first connection asks you to confirm the Mac's certificate.\n\nTip: Plugging in USB-C to your Mac also connects automatically if Wi-Fi is slow or isolated.")
                }

                tokenSection

                // 4. Primary Connect / Disconnect Action
                Section {
                    Button {
                        link.connect(keepToken: staySignedIn)
                    } label: {
                        HStack {
                            Spacer()
                            Text(sync.isConnected ? "Reconnect & Sync Clock" : "Connect to OrbitScan Studio")
                                .font(.headline)
                            Spacer()
                        }
                    }
                    .disabled(trimmedHubURL.isEmpty)

                    if sync.wantsConnection {
                        Button("Disconnect", role: .destructive) {
                            sync.disconnect()
                        }
                    }
                } footer: {
                    Text("Status: \(sync.statusMessage)")
                }

                // 5. Advanced TLS Certificate Pin
                advancedPinSection

                // 6. Persisted TOFU LAN TLS Certificates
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

                if !sync.connectionLog.isEmpty {
                    Section {
                        DisclosureGroup("Recent connection events") {
                            ForEach(Array(sync.connectionLog.reversed().enumerated()), id: \.offset) { _, line in
                                Text(line).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    } footer: {
                        Text("Shows why the connection to Studio ended. It stays on this iPhone.")
                    }
                }
            }
            .navigationTitle("Studio Connection")
            .navigationBarTitleDisplayMode(.inline)
            .studioListStyle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 7) {
                        StudioBrandMark(size: 22)
                        Text("Studio Connection").font(.subheadline.weight(.bold)).foregroundStyle(StudioTheme.text)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !sync.isConnected || link.hasPendingManualEdits {
                        Button("Connect") {
                            link.connect(keepToken: staySignedIn)
                        }
                        .disabled(trimmedHubURL.isEmpty)
                    } else {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .onAppear {
                showAdvancedPin = !link.certPin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                discovery.startBrowsing()
            }
            .onChange(of: discovery.servers, initial: true) { _, servers in
                sync.mergeDiscoveredServersIfTrusted(servers)
            }
            .onChange(of: savedTokenKey, initial: true) { hasSavedToken = sync.hasSavedToken(forURL: link.hubURL) }
            .onDisappear {
                discovery.stopBrowsing()
            }
        }
        .tint(StudioTheme.cyan)
    }

    private var statusSection: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 10, height: 10)
                    .padding(.top, 5)
                VStack(alignment: .leading, spacing: 4) {
                    Text(sync.statusMessage)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    if !trimmedHubURL.isEmpty {
                        Text(trimmedHubURL)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            switch pinValidation {
            case .invalid:
                Label("Invalid TLS Pin set — blocking connection", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                Button("Clear TLS Pin", role: .destructive) {
                    link.certPin = ""
                }
            case .valid:
                Label("TLS Pin active", systemImage: "lock.shield.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button("Clear TLS Pin", role: .destructive) {
                    link.certPin = ""
                }
            case .empty:
                EmptyView()
            }
        } header: {
            Text("Connection Status")
        }
    }

    private var advancedPinSection: some View {
        Section {
            DisclosureGroup("Advanced: TLS Certificate Pin", isExpanded: $showAdvancedPin) {
                TextField("64-char SHA-256 hex (leave blank normally)", text: $link.certPin)
                    .font(.system(.footnote, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                switch pinValidation {
                case .invalid(let hexCount):
                    Text("Not a valid SHA-256 pin (\(hexCount)/64 hex chars). Leave this blank unless pinning a certificate — API tokens go in API Token above.")
                        .font(.caption)
                        .foregroundStyle(.red)
                case .valid:
                    Label("Valid 64-character SHA-256 certificate pin", systemImage: "checkmark.shield.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                case .empty:
                    EmptyView()
                }

                if !link.certPin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Clear Pin", role: .destructive) {
                        link.certPin = ""
                    }
                }
            }
        } footer: {
            Text("Leave blank for normal local pairing. Only set this when you want to pin a specific 64-character SHA-256 certificate fingerprint.")
        }
    }

    /// Looking in the Keychain is slow, so only when the answer can have changed.
    private var savedTokenKey: [String] {
        [link.hubURL, "\(sync.savedTokenRevision)", "\(sync.studioReady)"]
    }

    private var tokenSection: some View {
        Section {
            if sync.authRequired && !sync.studioReady {
                Label("This Studio requires an API token.", systemImage: "key.fill").foregroundStyle(.orange)
            }
            SecureField("API Token (ORBITSCAN_API_TOKEN)", text: $link.manualToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(.password)
                .submitLabel(.go)
                .onSubmit {
                    if !trimmedHubURL.isEmpty { link.connect(keepToken: staySignedIn) }
                }
            PasteButton(payloadType: String.self) { texts in
                DispatchQueue.main.async {
                    link.manualToken = (texts.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            Toggle("Stay signed in on this iPhone", isOn: $staySignedIn)
            if hasSavedToken {
                Label("Saved in Keychain for this Studio", systemImage: "checkmark.shield.fill").foregroundStyle(.green)
                Button("Forget Saved Token", role: .destructive) { sync.forgetSavedToken(forURL: link.hubURL) }
            }
        } header: {
            Text("API Token (Optional)")
        } footer: {
            Text("Only needed when ORBITSCAN_API_TOKEN is set on your Mac. Sent only to this Studio over HTTPS after its certificate is verified.")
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

/// Explicit confirmation sheet shown after scanning a QR code before switching Studio hosts,
/// trusting Studio's public key, or redeeming a single-use 1-scan pairing code.
struct StudioPairingConfirmSheetView: View {
    let payload: PairingPayload
    let currentHubURL: String
    let currentCertPin: String
    var existingTrustedKey: String? = nil
    let onConfirm: (_ keepSignIn: Bool) -> Void
    let onCancel: () -> Void

    @AppStorage("orbitscan.staySignedIn") private var staySignedIn = false

    private var isHostChange: Bool {
        let cur = currentHubURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !cur.isEmpty && cur != payload.hubBaseURL.lowercased()
    }

    private var isPinChange: Bool {
        if let newKey = payload.publicKeySHA256, !newKey.isEmpty,
           let existing = existingTrustedKey, !existing.isEmpty,
           existing != newKey {
            return true
        }
        guard payload.publicKeySHA256 == nil,
              let newPin = payload.certPinSHA256, !newPin.isEmpty else { return false }
        let curPin = OrbitSyncManager.normalizedPin(currentCertPin)
        return !curPin.isEmpty && curPin != newPin
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        Image(systemName: isPinChange ? "exclamationmark.shield.fill" : (payload.hasVerifiedPublicKey ? "checkmark.shield.fill" : "qrcode.viewfinder"))
                            .font(.system(size: 34))
                            .foregroundColor(isPinChange ? .red : (payload.hasVerifiedPublicKey ? .green : .cyan))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(payload.hasPairCode ? "One-Scan Studio Pairing" : "Confirm Studio Pairing")
                                .font(.headline)
                            Text(
                                isPinChange
                                    ? "Studio identity key changed — confirm before trusting"
                                    : (payload.hasVerifiedPublicKey
                                        ? "Studio identity key is verified by this QR code"
                                        : "Review the scanned local server before connecting")
                            )
                            .font(.caption)
                            .foregroundColor(isPinChange ? .red : .secondary)
                        }
                    }

                    if payload.hasVerifiedPublicKey || payload.hasPairCode {
                        VStack(alignment: .leading, spacing: 8) {
                            if payload.hasVerifiedPublicKey {
                                Label(
                                    "Verified Studio Public Key — skips extra certificate prompt and survives Wi-Fi / USB-C switches",
                                    systemImage: "checkmark.shield.fill"
                                )
                                .font(.footnote.weight(.medium))
                                .foregroundColor(.green)
                            }
                            if payload.hasPairCode {
                                Label(
                                    "One-scan sign-in included — redeems only after TLS verifies Studio's key",
                                    systemImage: "key.fill"
                                )
                                .font(.footnote.weight(.medium))
                                .foregroundColor(.cyan)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.green.opacity(0.12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.green.opacity(0.4), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Studio Hub", value: payload.hubBaseURL)

                        if !payload.alternateBaseURLs.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Alternate Local Addresses")
                                    .font(.caption.bold())
                                    .foregroundColor(.secondary)
                                ForEach(payload.alternateBaseURLs, id: \.self) { alt in
                                    Text(alt)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                            }
                        }

                        if let pk = payload.formattedPublicKey {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Verified Studio Public Key (SHA-256)")
                                    .font(.caption.bold())
                                    .foregroundColor(.green)
                                Text(pk)
                                    .font(.system(.caption2, design: .monospaced))
                                    .textSelection(.enabled)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        } else if let pin = payload.formattedPin {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Embedded TLS SHA-256 Pin")
                                    .font(.caption.bold())
                                    .foregroundColor(.orange)
                                Text(pin)
                                    .font(.system(.caption2, design: .monospaced))
                                    .textSelection(.enabled)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                    if payload.hasPairCode {
                        Toggle("Stay signed in on this iPhone", isOn: $staySignedIn)
                            .font(.subheadline)
                            .padding(12)
                            .background(Color.white.opacity(0.04))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    if isHostChange {
                        Label(
                            "This QR code switches from \(currentHubURL) to \(payload.hubBaseURL).",
                            systemImage: "exclamationmark.shield"
                        )
                        .font(.footnote)
                        .foregroundColor(.orange)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    if isPinChange {
                        Label(
                            "This QR code replaces your previously trusted Studio identity key or TLS certificate pin. Only continue if you regenerated Studio's certificate.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.footnote)
                        .foregroundColor(.red)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    HStack(spacing: 12) {
                        Button("Cancel", role: .cancel, action: onCancel)
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity)

                        Button(payload.hasPairCode ? "Pair & Connect" : "Apply & Connect") {
                            onConfirm(staySignedIn)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding()
            }
            .navigationTitle("Confirm QR Pairing")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }
}
