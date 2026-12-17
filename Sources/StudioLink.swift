// SPDX-License-Identifier: MPL-2.0
import Combine
import SwiftUI

/// Finding, trusting and signing in to Studio. The project list and the camera share it.
final class StudioLink: ObservableObject {
    enum Sheet: Identifiable {
        case connection
        case scanner
        case confirm(PairingPayload)
        case trust(PendingCertificateTrust)
        case signIn(SignInRequest)

        var id: String {
            switch self {
            case .connection: return "connection"
            case .scanner: return "scanner"
            case .confirm(let payload): return "confirm-\(payload.id)"
            case .trust(let pending): return "trust-\(pending.id)"
            case .signIn(let request): return "sign-in-\(request.id)"
            }
        }
    }

    @Published var sheet: Sheet?
    @Published var hubURL: String { didSet { defaults.set(hubURL, forKey: "orbitscan.hubURL") } }
    @Published var certPin: String { didSet { defaults.set(certPin, forKey: "orbitscan.certPinSHA256") } }

    let sync: OrbitSyncManager
    private let defaults = UserDefaults.standard
    private var watchers: Set<AnyCancellable> = []

    init(sync: OrbitSyncManager) {
        self.sync = sync
        hubURL = defaults.string(forKey: "orbitscan.hubURL") ?? "https://orbitscan-studio.local:8443"
        certPin = defaults.string(forKey: "orbitscan.certPinSHA256") ?? ""
        sync.hubBaseURL = hubURL
        sync.pinnedCertSHA256 = certPin
        sync.sessionId = defaults.string(forKey: "orbitscan.sessionId") ?? ""
        sync.onProjectChange = { [defaults] in defaults.set($0, forKey: "orbitscan.sessionId") }

        sync.$pendingCertTrust.sink { [weak self] pending in
            if let pending {
                self?.sheet = .trust(pending)
            } else if case .trust = self?.sheet {
                self?.sheet = nil
            }
        }.store(in: &watchers)
        sync.$signInRequest.compactMap { $0 }
            .sink { [weak self] in self?.sheet = .signIn($0) }.store(in: &watchers)
    }

    /// The user closed the sheet without answering.
    func dismissed() {
        switch sheet {
        case .trust: sync.rejectPendingCertificate()
        case .signIn: sync.signInRequest = nil
        default: break
        }
        sheet = nil
    }

    func connect(to url: String? = nil) {
        if let url { hubURL = url }
        sync.hubBaseURL = hubURL.trimmingCharacters(in: .whitespacesAndNewlines)
        sync.pinnedCertSHA256 = certPin.trimmingCharacters(in: .whitespacesAndNewlines)
        sheet = nil
        sync.connectToHub()
    }

    func scanned(_ code: String) {
        guard let payload = PairingPayload.parse(code) else {
            sync.statusMessage = "That is not an OrbitScan Studio code"
            sheet = .connection
            return
        }
        sheet = .confirm(payload)
    }

    func pair(_ payload: PairingPayload) {
        let before = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        hubURL = payload.hubBaseURL
        if let pin = payload.certPinSHA256, !pin.isEmpty {
            certPin = pin
        } else if before != payload.hubBaseURL.lowercased() {
            certPin = ""
        }
        if let session = payload.sessionId, !session.isEmpty {
            sync.sessionId = session
            sync.onProjectChange?(session)
        }
        // A bench QR code has no scan in it: Studio says which project is open.
        connect()
    }
}

extension View {
    /// Show questions about the connection. Goes on the root view, so they appear on every screen.
    func studioSheets(_ link: StudioLink, discovery: StudioDiscoveryManager) -> some View {
        modifier(StudioSheets(link: link, discovery: discovery))
    }
}

private struct StudioSheets: ViewModifier {
    @ObservedObject var link: StudioLink
    let discovery: StudioDiscoveryManager

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { link.sheet },
            set: { if $0 == nil { link.dismissed() } }
        )) { sheet in
            switch sheet {
            case .connection:
                ConnectionSheetView(sync: link.sync, discovery: discovery, link: link)
            case .scanner:
                QRScannerSheetView(onCodeScanned: link.scanned)
            case .confirm(let payload):
                QRPairingConfirmSheetView(
                    payload: payload,
                    currentHubURL: link.hubURL,
                    currentCertPin: link.certPin,
                    onConfirm: { link.pair(payload) },
                    onCancel: { link.sheet = nil }
                )
            case .trust(let pending):
                CertificateTrustSheetView(
                    pending: pending,
                    onTrust: { link.sync.approvePendingCertificate() },
                    onReject: { link.sync.rejectPendingCertificate() }
                )
            case .signIn(let request):
                SignInSheet(request: request) { token, keep in
                    link.sheet = nil
                    link.sync.signIn(token: token, keep: keep, for: request)
                }
            }
        }
    }
}

/// Asks for Studio's API token, only when Studio wants one.
struct SignInSheet: View {
    let request: SignInRequest
    let onSignIn: (_ token: String, _ keep: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @AppStorage("orbitscan.staySignedIn") private var keep = false
    @FocusState private var typing: Bool

    private var cleaned: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("API token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($typing)
                        .submitLabel(.go)
                        .onSubmit(signIn)
                    PasteButton(payloadType: String.self) { token = $0.first ?? "" }
                } header: {
                    Text(request.message).textCase(nil)
                } footer: {
                    Text("It is the value of ORBITSCAN_API_TOKEN on the Mac that runs Studio. If both devices use the same Apple Account, you can copy it there and paste it here.")
                }
                Section {
                    Toggle("Stay signed in on this iPhone", isOn: $keep)
                } footer: {
                    Text(keep
                         ? "The token is kept in this iPhone's Keychain, for this Studio only. Revoking its certificate in the connection menu removes it."
                         : "The token is forgotten when the app closes, and you are asked for it again.")
                }
            }
            .navigationTitle("Sign In to Studio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sign In", action: signIn).disabled(cleaned.isEmpty)
                }
            }
            .onAppear { typing = true }
        }
    }

    private func signIn() {
        guard !cleaned.isEmpty else { return }
        onSignIn(cleaned, keep)
    }
}
