// SPDX-License-Identifier: MPL-2.0
import Combine
import SwiftUI

/// Finding, trusting and signing in to Studio. The project list and the camera share it.
final class StudioLink: ObservableObject {
    enum Sheet: Identifiable, Equatable {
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

        var isTrust: Bool { if case .trust = self { true } else { false } }
        var isSignIn: Bool { if case .signIn = self { true } else { false } }
    }

    /// The sheet on screen. Change it only through the functions below: iOS drops a sheet that is set while
    /// another one is still closing.
    @Published private(set) var presentedSheet: Sheet?
    /// The QR scanner has the lens, or is about to get it or give it back.
    @Published private(set) var isScannerActive = false
    /// Runs before the scanner opens, to free the lens. It must call the closure it is given.
    var beforeOpenScanner: ((@escaping () -> Void) -> Void)?
    /// What the user is typing. Never saved from here, and forgotten once Studio lets this iPhone in.
    @Published var manualToken = ""
    @Published var hubURL: String { didSet { defaults.set(hubURL, forKey: "orbitscan.hubURL") } }
    @Published var certPin: String { didSet { defaults.set(certPin, forKey: "orbitscan.certPinSHA256") } }

    let sync: OrbitSyncManager
    private let defaults = UserDefaults.standard
    private var watchers: Set<AnyCancellable> = []
    private var queue = SheetQueue<Sheet>()
    private var dismissalCheck: DispatchWorkItem?

    init(sync: OrbitSyncManager) {
        self.sync = sync
        hubURL = defaults.string(forKey: "orbitscan.hubURL") ?? "https://orbitscan-studio.local:8443"
        certPin = defaults.string(forKey: "orbitscan.certPinSHA256") ?? ""
        sync.hubBaseURL = hubURL
        sync.pinnedCertSHA256 = certPin
        sync.sessionId = defaults.string(forKey: "orbitscan.sessionId") ?? ""
        sync.onProjectChange = { [defaults] in defaults.set($0, forKey: "orbitscan.sessionId") }

        sync.$pendingCertTrust.sink { [weak self] pending in
            self?.change {
                if let pending { $0.present(.trust(pending)) } else { $0.dismissIf(\.isTrust) }
            }
        }.store(in: &watchers)
        sync.$signInRequest.sink { [weak self] request in
            self?.change {
                if let request { $0.present(.signIn(request)) } else { $0.dismissIf(\.isSignIn) }
            }
        }.store(in: &watchers)
        sync.$studioReady.filter { $0 }
            .sink { [weak self] _ in self?.manualToken = "" }.store(in: &watchers)
    }

    // MARK: - Sheets

    func openConnection() { change { $0.present(.connection) } }

    func openScanner() {
        let open = { [weak self] in self?.change { $0.present(.scanner) } ?? () }
        if let beforeOpenScanner { beforeOpenScanner(open) } else { open() }
    }

    /// Ask for the token right away when it is known which Studio it is for, else show where to type it.
    func openSignInOrConnection() {
        guard let request = sync.makeManualSignInRequest(forURL: hubURL) else { return openConnection() }
        setAddress()
        sync.signInRequest = request
    }

    func dismissSheet() { change { $0.dismiss() } }

    /// SwiftUI closed the sheet: the user swiped it away, or tapped Done or Cancel.
    func bindingClearedByUser() {
        var closed: Sheet?
        change { closed = $0.userDismissed() }
        switch closed {
        case .trust: sync.rejectPendingCertificate()
        case .signIn: sync.signInRequest = nil
        default: break
        }
    }

    func sheetDidDismiss() { change { $0.didDismiss() } }

    private func change(_ update: (inout SheetQueue<Sheet>) -> Void) {
        let wasDismissing = queue.isDismissing
        update(&queue)
        syncQueueState()
        guard queue.isDismissing != wasDismissing else { return }
        dismissalCheck?.cancel()
        dismissalCheck = nil
        guard queue.isDismissing else { return }
        // SwiftUI says nothing when a sheet is closed before it was really shown, for example because another
        // sheet was still open. Without this, no sheet would ever open again.
        let check = DispatchWorkItem { [weak self] in self?.sheetDidDismiss() }
        dismissalCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: check)
    }

    private func syncQueueState() {
        if presentedSheet != queue.presented { presentedSheet = queue.presented }
        // The scanner keeps the lens until it has left the screen.
        let usesLens = queue.isActive { $0 == .scanner } || (queue.isDismissing && isScannerActive)
        if isScannerActive != usesLens { isScannerActive = usesLens }
    }

    // MARK: - Connecting

    /// True when manual fields contain edits that have not been applied by tapping Connect yet.
    var hasPendingManualEdits: Bool {
        !manualToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || ConnectionValidation.normalizeHubURLInput(hubURL) != sync.hubBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            || certPin.trimmingCharacters(in: .whitespacesAndNewlines) != sync.pinnedCertSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func setAddress() {
        let normalizedURL = ConnectionValidation.normalizeHubURLInput(hubURL)
        if hubURL != normalizedURL { hubURL = normalizedURL }
        sync.hubBaseURL = normalizedURL
        sync.pinnedCertSHA256 = certPin.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Without `keepToken`, a typed token is kept or not as the user chose the last time.
    func connect(to url: String? = nil, keepToken: Bool? = nil) {
        if let url {
            // A token typed for another Studio must never be sent when switching hosts.
            if ConnectionValidation.isDifferentHost(hubURL, url) {
                manualToken = ""
            }
            hubURL = url
        }
        setAddress()
        if !manualToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let keep = keepToken ?? defaults.bool(forKey: "orbitscan.staySignedIn")
            sync.stageManualToken(manualToken, forBaseURL: hubURL, keep: keep)
        }
        dismissSheet()
        sync.connectToHub()
    }

    /// Anything but a valid code leaves the scanner open, to say why and try again.
    func scanned(_ code: String) -> PairingParseResult {
        let result = PairingPayload.parseDetailed(code)
        if case .valid(let payload) = result { change { $0.present(.confirm(payload)) } }
        return result
    }

    func pair(_ payload: PairingPayload, keepSignIn: Bool? = nil) {
        let before = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // A token typed for another address is not for the Studio of this code.
        if before != payload.hubBaseURL.lowercased() { manualToken = "" }
        hubURL = payload.hubBaseURL
        if let pk = payload.publicKeySHA256, !pk.isEmpty {
            let altHosts = payload.alternateBaseURLs.compactMap { ConnectionValidation.normalizedHost(ofHubURL: $0) }
            sync.trustPublicKeyFromQR(pk, hosts: [payload.host] + altHosts)
            // Clear any stale leaf cert pin so pairing uses public-key trust (survives USB-C/Wi-Fi cert reissues).
            certPin = ""
        } else if let pin = payload.certPinSHA256, !pin.isEmpty {
            certPin = pin
        } else if before != payload.hubBaseURL.lowercased() {
            certPin = ""
        }
        sync.mergeKnownAddressesFromQR(
            primary: payload.hubBaseURL,
            alternates: payload.alternateBaseURLs,
            publicKeySHA256: payload.publicKeySHA256
        )
        if let pairCode = payload.pairCode, let pk = payload.publicKeySHA256 {
            let keep = keepSignIn ?? defaults.bool(forKey: "orbitscan.staySignedIn")
            sync.stagePairCode(pairCode, expectedPublicKeySHA256: pk, keep: keep)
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
            get: { link.presentedSheet },
            set: { if $0 == nil { link.bindingClearedByUser() } }
        ), onDismiss: { link.sheetDidDismiss() }) { sheet in
            switch sheet {
            case .connection:
                ConnectionSheetView(sync: link.sync, discovery: discovery, link: link)
            case .scanner:
                QRScannerSheetView(onCodeScanned: link.scanned)
            case .confirm(let payload):
                StudioPairingConfirmSheetView(
                    payload: payload,
                    currentHubURL: link.hubURL,
                    currentCertPin: link.certPin,
                    existingTrustedKey: link.sync.trustedPublicKey(forHost: URL(string: payload.hubBaseURL)?.host ?? ""),
                    onConfirm: { keep in link.pair(payload, keepSignIn: keep) },
                    onCancel: { link.dismissSheet() }
                )
            case .trust(let pending):
                CertificateTrustSheetView(
                    pending: pending,
                    onTrust: { link.sync.approvePendingCertificate() },
                    onReject: { link.sync.rejectPendingCertificate() }
                )
            case .signIn(let request):
                SignInSheet(request: request) { token, keep in
                    link.dismissSheet()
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
