// SPDX-License-Identifier: MPL-2.0
import Combine
import CryptoKit
import Foundation
import Network
import Security
import UIKit

/// Self-signed local LAN TLS certificate awaiting explicit user confirmation (TOFU).
struct PendingCertificateTrust: Identifiable, Equatable {
    let id = UUID()
    let host: String
    let sha256: String
    /// SHA-256 of the Studio's public key, which stays the same when its certificate is reissued.
    let publicKeySHA256: String
    let commonName: String
    /// Non-nil when this host was previously trusted with a different SHA-256 fingerprint (cert rotation or MITM).
    let previousSha256: String?

    var isCertificateChange: Bool {
        previousSha256 != nil
    }

    var formattedFingerprint: String {
        Self.formatSHA256(sha256)
    }

    var formattedPreviousFingerprint: String? {
        previousSha256.map(Self.formatSHA256)
    }

    static func formatSHA256(_ hex: String) -> String {
        stride(from: 0, to: hex.count, by: 2).compactMap { idx -> String? in
            let start = hex.index(hex.startIndex, offsetBy: idx)
            let end = hex.index(start, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            return String(hex[start..<end]).uppercased()
        }.joined(separator: ":")
    }
}

/// Studio wants its API token. `studio` is the identity the typed token is for; it is never sent to another one.
struct SignInRequest: Identifiable, Equatable {
    let id = UUID()
    let studio: String
    let message: String
}

/// What a scanned code turned out to be, so the scanner can say why one was refused.
enum PairingParseResult: Equatable {
    case valid(PairingPayload)
    case needsHTTPS(host: String)
    case unsupportedHost(host: String)
    case notOrbitScan
}

/// Parsed and strictly validated result from scanning an OrbitScan Studio QR code (`/api/qr` or `/api/bench-qr`).
/// Only `https://` URLs targeting a verified local LAN / `.local` host (and optional valid 64-hex SHA-256 pin) are accepted.
struct PairingPayload: Identifiable, Equatable {
    let id = UUID()
    let hubBaseURL: String
    let host: String
    let sessionId: String?
    let certPinSHA256: String?

    var formattedPin: String? {
        certPinSHA256.map(PendingCertificateTrust.formatSHA256)
    }

    static func parse(_ raw: String) -> PairingPayload? {
        guard case .valid(let payload) = parseDetailed(raw) else { return nil }
        return payload
    }

    static func parseDetailed(_ raw: String) -> PairingParseResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .notOrbitScan }

        // 1. JSON pairing payload: {"hub":"https://...","session":"...","pin":"..."}
        if trimmed.hasPrefix("{") {
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawHub = (obj["hub"] as? String) ?? (obj["url"] as? String) else {
                return .notOrbitScan
            }
            let rawSession = (obj["session"] as? String) ?? (obj["session_id"] as? String)
            let rawPin = (obj["pin"] as? String) ?? (obj["sha256"] as? String)
            return validateAndBuild(rawHub: rawHub, rawSession: rawSession, rawPin: rawPin)
        }

        guard let components = URLComponents(string: trimmed) else { return .notOrbitScan }
        let scheme = (components.scheme ?? "").lowercased()
        let items = components.queryItems ?? []
        let rawSession = items.first(where: { $0.name == "session" || $0.name == "session_id" })?.value
        let rawPin = items.first(where: { $0.name == "pin" || $0.name == "sha256" })?.value

        // 2. Custom scheme: orbitscan://pair?hub=https://...&session=...&pin=...
        if scheme == "orbitscan" {
            guard let rawHub = items.first(where: { $0.name == "hub" || $0.name == "url" })?.value else {
                return .notOrbitScan
            }
            return validateAndBuild(rawHub: rawHub, rawSession: rawSession, rawPin: rawPin)
        }

        // 3. Direct OrbitScan Studio QR URL: https://<lan-host>:8443/phone?session=<id>
        return validateAndBuild(rawHub: trimmed, rawSession: rawSession, rawPin: rawPin)
    }

    private static func validateAndBuild(
        rawHub: String,
        rawSession: String?,
        rawPin: String?
    ) -> PairingParseResult {
        let cleanedHub = rawHub.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: cleanedHub),
              let scheme = comps.scheme?.lowercased(), scheme == "https" || scheme == "http",
              comps.user == nil,
              comps.password == nil,
              let host = comps.host,
              !host.isEmpty else {
            return .notOrbitScan
        }
        // First the host: for a website, "requires HTTPS" would be the wrong advice.
        guard OrbitSyncManager.isLocalLANHost(host) else { return .unsupportedHost(host: host) }
        guard scheme == "https" else { return .needsHTTPS(host: host) }

        if let port = comps.port, !(1...65535).contains(port) {
            return .notOrbitScan
        }

        // Validate optional certificate pin: if supplied, must be exact 64 hex chars (SHA-256)
        var validatedPin: String?
        if let rawPinStr = rawPin?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPinStr.isEmpty {
            let normalized = OrbitSyncManager.normalizedPin(rawPinStr)
            guard normalized.count == 64 else { return .notOrbitScan }
            validatedPin = normalized
        }

        var validatedSession: String?
        if let rawSess = rawSession?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSess.isEmpty {
            guard OrbitSyncManager.encodedSessionPathSegment(rawSess) != nil else { return .notOrbitScan }
            validatedSession = rawSess
        }

        let formattedHost = host.contains(":") ? "[\(host)]" : host
        let portPart = comps.port.map { ":\($0)" } ?? ""
        let normalizedBase = "https://\(formattedHost)\(portPart)"

        return .valid(PairingPayload(
            hubBaseURL: normalizedBase,
            host: host,
            sessionId: validatedSession,
            certPinSHA256: validatedPin
        ))
    }
}

/// Synchronizes auth, sessions, remote shutter triggers, clock offset, and 48MP + LiDAR uploads
/// with OrbitScan Studio over HTTPS + WSS with strict local-network TLS certificate trust.
final class OrbitSyncManager: NSObject, ObservableObject {
    @Published private(set) var isConnected = false
    /// Studio answers and has let this iPhone in. Unlike `isConnected` this does not need an open project.
    @Published private(set) var studioReady = false
    /// Studio is reachable, but no project is open there.
    @Published private(set) var needsProject = false
    /// True from the moment the user connects until they disconnect, including while reconnecting.
    @Published private(set) var wantsConnection = false
    /// Studio asked this iPhone for a live camera view.
    @Published private(set) var liveViewEnabled = false
    /// False for older Studio versions, which have no live view.
    @Published private(set) var studioSupportsLiveView = false
    @Published private(set) var studioScanName: String?
    /// Something the user must know about a photo that was not taken or not saved.
    @Published var captureProblem: String?
    /// Studio wants its API token before it lets this iPhone in.
    @Published var signInRequest: SignInRequest?
    /// The Studio that answered last wants an API token.
    @Published private(set) var authRequired = false
    /// Goes up whenever a token is saved in or removed from the Keychain, so screens look again.
    @Published private(set) var savedTokenRevision = 0
    @Published var rttMs: Double = 0
    @Published var clockOffsetMs: Double = 0
    @Published var sessionFrameCount = 0
    @Published var statusMessage = "Disconnected"
    @Published var pendingCertTrust: PendingCertificateTrust?
    @Published private(set) var trustedLocalCerts: [String: String] = [:]

    var hubBaseURL: String = "https://orbitscan-studio.local:8443"
    /// The project open in Studio. Studio decides which one; this remembers the last for photos taken while away.
    var sessionId: String = ""
    var onProjectChange: ((String) -> Void)?
    /// Optional ORBITSCAN_API_TOKEN, exchanged via `/api/auth/session` and sent via `X-OrbitScan-Token`.
    /// It belongs to one Studio, whatever address that one is reached on. Any other never gets to see it.
    private var apiToken = ""
    private var tokenStudio = ""
    /// The user wants this token kept, once Studio has accepted it.
    private var keepToken = false
    /// Typed before connecting, when the Studio's identity is not known yet. Meant for this address only, and
    /// used only after the certificate there was verified.
    private var pendingToken: (token: String, host: String, keep: Bool)?

    /// Optional explicit SHA-256 hex fingerprint (64 hex chars) to pin the Studio TLS leaf cert (thread-safe).
    var pinnedCertSHA256: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _pinnedCertSHA256
        }
        set {
            lock.lock()
            _pinnedCertSHA256 = newValue
            lock.unlock()
        }
    }

    var onScheduledShutter: ((String, Double, CaptureTarget) -> Void)?
    var onRemoteTorchChange: ((Bool) -> Void)?
    /// The zoom as the user reads it: 1 is the main camera's full view.
    var onRemoteZoomChange: ((Double) -> Void)?
    /// Every message Studio sends about the open project, on the main thread.
    let studioEvents = PassthroughSubject<(type: String, message: JSON), Never>()

    /// Photos saved on this iPhone that Studio has not confirmed yet.
    private(set) var uploads: UploadQueue!

    private static let trustedCertsStorageKey = "org.orbitscan.ios.trustedLocalCerts.v1"
    private static let trustedKeysStorageKey = "org.orbitscan.ios.trustedStudioKeys.v1"
    private static let addressesStorageKey = "org.orbitscan.ios.studioAddresses.v1"
    private static let autoConnectStorageKey = "org.orbitscan.ios.autoConnect.v1"
    private static let reconnectDelays: [Double] = [0.3, 1, 2, 3, 5]

    private var _pinnedCertSHA256: String = ""
    private var urlSession: URLSession!
    private var wsTask: URLSessionWebSocketTask?
    private var syncSamples: [(rtt: Double, offset: Double)] = []
    /// host -> SHA-256 of the Studio public key the user approved. Studio keeps its key when its certificate is
    /// reissued (USB-C plugged in, new Wi-Fi address), so one approval covers every address of the same Mac.
    private var trustedKeys: [String: String] = [:]
    /// host -> public key seen in the latest accepted TLS handshake.
    private var seenKeys: [String: String] = [:]
    /// Only the address the user chose may raise a trust prompt; other known addresses are tried silently.
    private var promptHost = ""
    /// Fatal TLS failure captured during the current handshake attempt so `startAttempt()` can stop retrying and surface it.
    private var fatalTLSError: (host: String, message: String)?

    // Connection state below is used only on the main thread.
    private var activeBase: String?
    private var knownAddresses: [String] = []
    private var lastTargetHost: String?
    private var connectionAttempt = 0
    private var failedAttempts = 0
    private var reconnectWork: DispatchWorkItem?
    private var heartbeat: Timer?
    private var lastMessageAt = Date.distantPast
    private var liveFrameInFlight = false
    private var announcedClockSync = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var pendingCountObserver: AnyCancellable?
    private let pathMonitor = NWPathMonitor()
    private var retryActionAfterTrust: (() -> Void)?
    private var lastReportedResolution: String = "--"
    private var lastTorchEnabled = false
    private var lastTorchAvailable = false
    private var lastZoomFactor = 1.0
    private var lastZoomStops: [Double] = []
    private var cameraStateWork: DispatchWorkItem?
    private let lock = NSLock()

    override init() {
        super.init()
        if let stored = UserDefaults.standard.dictionary(forKey: Self.trustedCertsStorageKey) as? [String: String] {
            trustedLocalCerts = stored
        }
        // Strictly ephemeral session so auth cookies and cached responses never persist to disk.
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 20
        urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)

        trustedKeys = UserDefaults.standard.dictionary(forKey: Self.trustedKeysStorageKey) as? [String: String] ?? [:]
        knownAddresses = UserDefaults.standard.stringArray(forKey: Self.addressesStorageKey) ?? []

        uploads = UploadQueue(directory: UploadQueue.defaultDirectory(), urlSession: urlSession)
        uploads.destination = { [weak self] item in self?.uploadDestination(for: item) ?? .hold(nil) }
        uploads.onUploaded = { [weak self] item in
            guard let self else { return }
            let left = self.uploads.items.count
            self.statusMessage = left == 0 ? "Saved on Mac: \(item.shotId)" : "Saved on Mac: \(item.shotId) · \(left) waiting"
        }
        pendingCountObserver = uploads.$items.map(\.count).removeDuplicates().dropFirst()
            .sink { [weak self] count in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.sendStatus(resolution: self.lastReportedResolution)
                    if count == 0 { self.endBackgroundTask() }
                }
            }

        uploads.onSignInNeeded = { [weak self] in
            guard let self, self.isConnected else { return }
            self.connectionLost()
        }

        pathMonitor.pathUpdateHandler = { [weak self] _ in self?.networkChanged() }
        pathMonitor.start(queue: .main)
    }

    /// Strict HTTPS-only base URL validator (blocks cleartext `http://` / `ws://` and credentials in URL).
    private func validatedHTTPSBaseURL() -> String? {
        let trimmed = hubBaseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let comps = URLComponents(string: trimmed),
              (comps.scheme ?? "").lowercased() == "https",
              comps.user == nil,
              comps.password == nil,
              let host = comps.host,
              !host.isEmpty else {
            return nil
        }
        if let port = comps.port, !(1...65535).contains(port) {
            return nil
        }
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        let portPart = comps.port.map { ":\($0)" } ?? ""
        return "https://\(formattedHost)\(portPart)"
    }

    /// Percent-encode a single session path segment while rejecting traversal/slashes.
    static func encodedSessionPathSegment(_ raw: String) -> String? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              cleaned != ".",
              cleaned != "..",
              !cleaned.contains("/"),
              !cleaned.contains("\\") else {
            return nil
        }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return cleaned.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    // MARK: - Certificate Trust Management (TOFU for local LAN Studio servers)

    func approvePendingCertificate() {
        guard let pending = pendingCertTrust else { return }
        lock.lock()
        trustedLocalCerts[pending.host.lowercased()] = pending.sha256.lowercased()
        trustedKeys[pending.host.lowercased()] = pending.publicKeySHA256
        let keys = trustedKeys
        let snapshot = trustedLocalCerts
        lock.unlock()

        UserDefaults.standard.set(snapshot, forKey: Self.trustedCertsStorageKey)
        UserDefaults.standard.set(keys, forKey: Self.trustedKeysStorageKey)
        pendingCertTrust = nil
        statusMessage = "Trusted \(pending.host) · Reconnecting…"

        let retry = retryActionAfterTrust
        retryActionAfterTrust = nil
        retry?()
    }

    func rejectPendingCertificate() {
        pendingCertTrust = nil
        retryActionAfterTrust = nil
        disconnect()
        statusMessage = "Certificate rejected"
    }

    func revokeTrustedCertificate(forHost host: String) {
        lock.lock()
        // The same Mac may be trusted under several addresses: forget all of them.
        let key = trustedKeys[host.lowercased()]
        if let key {
            TokenStore.delete(studio: key)
            if tokenStudio == key { (apiToken, keepToken) = ("", false) }
            savedTokenRevision += 1
        }
        let hosts = trustedKeys.filter { $0.value == key }.map(\.key) + [host.lowercased()]
        for name in hosts {
            trustedLocalCerts.removeValue(forKey: name)
            trustedKeys.removeValue(forKey: name)
            seenKeys.removeValue(forKey: name)
        }
        let snapshot = trustedLocalCerts
        let keys = trustedKeys
        lock.unlock()
        UserDefaults.standard.set(snapshot, forKey: Self.trustedCertsStorageKey)
        UserDefaults.standard.set(keys, forKey: Self.trustedKeysStorageKey)

        // Stop talking to it now, and make the next connection check the certificate again.
        if wantsConnection, hosts.contains(currentStudioHost) {
            disconnect()
            statusMessage = "Studio is no longer trusted. Disconnected."
        }
        uploads.resume(restart: true)
        urlSession.reset {}
    }

    /// True when the user already approved this Studio's key, under this address or another one.
    /// Certificates approved by older app versions are matched by fingerprint and upgraded to the key.
    private func isApproved(host: String, certSHA256: String, keySHA256: String) -> Bool {
        let name = host.lowercased()
        lock.lock()
        defer { lock.unlock() }
        guard trustedLocalCerts[name] == certSHA256 || trustedKeys.values.contains(keySHA256) else { return false }
        if trustedLocalCerts[name] != certSHA256 || trustedKeys[name] != keySHA256 {
            trustedKeys[name] = keySHA256
            UserDefaults.standard.set(trustedKeys, forKey: Self.trustedKeysStorageKey)
            DispatchQueue.main.async {
                self.lock.lock()
                defer { self.lock.unlock() }
                // The user may have revoked this Studio in the meantime.
                if self.trustedKeys[name] == keySHA256 {
                    self.trustedLocalCerts[name] = certSHA256
                    UserDefaults.standard.set(self.trustedLocalCerts, forKey: Self.trustedCertsStorageKey)
                }
            }
        }
        return true
    }

    private func recordSeenKey(_ key: String, host: String) {
        lock.lock()
        seenKeys[host.lowercased()] = key
        lock.unlock()
    }

    /// The Studio key for an address: from this run's connection, else the one the user approved earlier.
    private func studioKey(host: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        return seenKeys[host.lowercased()] ?? trustedKeys[host.lowercased()] ?? ""
    }

    /// An IPv6 address has brackets in a URL, but not in a certificate challenge.
    private static func normalizedHost(_ host: String) -> String {
        host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    private static func normalizedHost(ofURL urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty else { return nil }
        return normalizedHost(host)
    }

    /// Names the Studio at an address by its key, so the same Mac is recognised over Wi-Fi and USB-C.
    private func studioIdentity(host: String) -> String {
        let name = Self.normalizedHost(host)
        let key = studioKey(host: name)
        return key.isEmpty ? "host:\(name)" : key
    }

    private func token(forHost host: String?) -> String {
        guard let host, !apiToken.isEmpty, tokenStudio == studioIdentity(host: host) else { return "" }
        return apiToken
    }

    private func lookupTrustedFingerprint(forHost host: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return trustedLocalCerts[host.lowercased()]
    }

    private func recordFatalTLSError(host: String, message: String) {
        let cleanHost = Self.normalizedHost(host)
        lock.lock()
        defer { lock.unlock() }
        if let existing = fatalTLSError, existing.host == promptHost, cleanHost != promptHost {
            return
        }
        fatalTLSError = (cleanHost, message)
    }

    private func takeFatalTLSError(forPrimaryHost primaryHost: String?) -> String? {
        lock.lock()
        defer { lock.unlock() }
        defer { fatalTLSError = nil }
        guard let fatalTLSError else { return nil }
        if let primaryHost, fatalTLSError.host == Self.normalizedHost(primaryHost) {
            return fatalTLSError.message
        }
        return fatalTLSError.message
    }

    // MARK: - Auth

    /// The user typed a token next to the address. It waits until that Studio has shown its certificate.
    func stageManualToken(_ rawToken: String, forBaseURL urlString: String, keep: Bool) {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, let host = Self.normalizedHost(ofURL: urlString) else { return }
        pendingToken = (token, host, keep)
    }

    /// The typed token is for the address it was typed for, or for the same Mac answering on another address.
    private func takePendingToken(host: String, studio: String) -> (token: String, keep: Bool)? {
        guard let staged = pendingToken else { return nil }
        let isSameMac = !studioKey(host: staged.host).isEmpty && studioIdentity(host: staged.host) == studio
        guard staged.host == host || isSameMac else { return nil }
        pendingToken = nil
        return (staged.token, staged.keep)
    }

    func hasSavedToken(forURL urlString: String) -> Bool {
        guard let host = Self.normalizedHost(ofURL: urlString) else { return false }
        return TokenStore.read(studio: studioIdentity(host: host)) != nil
    }

    func forgetSavedToken(forURL urlString: String) {
        guard let host = Self.normalizedHost(ofURL: urlString) else { return }
        let studio = studioIdentity(host: host)
        TokenStore.delete(studio: studio)
        if tokenStudio == studio { (apiToken, keepToken) = ("", false) }
        savedTokenRevision += 1
        guard wantsConnection, studioIdentity(host: currentStudioHost) == studio else { return }
        let neededToken = authRequired
        disconnect()
        // The sign-in cookie would let this iPhone back in without the token.
        urlSession.reset {}
        authRequired = neededToken
        statusMessage = "Signed out. Saved token removed."
    }

    /// Ask for the token without connecting first. Only possible for a Studio whose key is known.
    func makeManualSignInRequest(forURL urlString: String) -> SignInRequest? {
        guard let host = Self.normalizedHost(ofURL: urlString) else { return nil }
        let key = studioKey(host: host)
        return key.isEmpty ? nil : SignInRequest(studio: key, message: "This Studio is protected by an API token.")
    }

    private enum AuthResult {
        case ok
        case needsToken(SignInRequest)
        case denied(String)
        case unreachable(String)
    }

    /// Check that Studio answers at this address. Passes nil if it does not, else whether it needs a token.
    private func probe(base: String, completion: @escaping (Bool?, String?) -> Void) {
        guard base.lowercased().hasPrefix("https://"), let url = URL(string: "\(base)/api/config/public") else {
            completion(nil, "HTTPS Studio URL required")
            return
        }
        let host = Self.normalizedHost(URLComponents(string: base)?.host ?? base)
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        urlSession.dataTask(with: request) { data, response, error in
            if let error {
                completion(
                    nil,
                    ConnectionValidation.describeProbeFailure(
                        host: host,
                        statusCode: nil,
                        errorCode: (error as? URLError)?.code,
                        localizedDescription: error.localizedDescription
                    )
                )
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode
            if let status, status != 200 {
                completion(
                    nil,
                    ConnectionValidation.describeProbeFailure(
                        host: host,
                        statusCode: status,
                        errorCode: nil,
                        localizedDescription: nil
                    )
                )
                return
            }
            guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["project_name"] != nil else {
                completion(
                    nil,
                    ConnectionValidation.describeProbeFailure(
                        host: host,
                        statusCode: status ?? 200,
                        errorCode: nil,
                        localizedDescription: nil
                    )
                )
                return
            }
            completion(obj["auth_required"] as? Bool ?? false, nil)
        }.resume()
    }

    /// Main thread, right after `probe` reached this Studio.
    private func authenticate(base: String, needsAuth: Bool, completion: @escaping (AuthResult) -> Void) {
        let host = Self.normalizedHost(URLComponents(string: base)?.host ?? "")
        // The certificate was verified a moment ago, so this is the key of the Studio that answered.
        let studio = studioIdentity(host: host)
        // Never store or send a token when Studio does not ask for one.
        guard needsAuth else {
            _ = takePendingToken(host: host, studio: studio)
            completion(.ok)
            return
        }
        if let staged = takePendingToken(host: host, studio: studio) {
            apiToken = staged.token
            tokenStudio = studio
            keepToken = staged.keep
            if !staged.keep {
                TokenStore.delete(studio: studio)
                savedTokenRevision += 1
            }
        }
        if token(forHost: host).isEmpty, let kept = TokenStore.read(studio: studio) {
            apiToken = kept
            tokenStudio = studio
        }
        let token = token(forHost: host)
        guard !token.isEmpty else {
            completion(.needsToken(SignInRequest(studio: studio, message: "This Studio is protected by an API token.")))
            return
        }
        guard let url = URL(string: "\(base)/api/auth/session") else {
            completion(.denied("Invalid auth URL"))
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["token": token])
        let keep = keepToken
        urlSession.dataTask(with: request) { [weak self] _, response, error in
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200:
                if keep {
                    TokenStore.save(token, studio: studio)
                    DispatchQueue.main.async { self?.savedTokenRevision += 1 }
                }
                completion(.ok)
            case 401, 403:
                TokenStore.delete(studio: studio)
                DispatchQueue.main.async {
                    guard let self else { return }
                    // Unless the user has typed another one in the meantime.
                    if self.tokenStudio == studio, self.apiToken == token { (self.apiToken, self.keepToken) = ("", false) }
                    self.savedTokenRevision += 1
                }
                completion(.needsToken(SignInRequest(studio: studio, message: "Studio did not accept that token. Check it and try again.")))
            default: completion(.unreachable("Auth error: \(error?.localizedDescription ?? "Studio had a problem")"))
            }
        }.resume()
    }

    // MARK: - Connection (main thread)

    private func allowTrustPrompt(for base: String) {
        lock.lock()
        promptHost = Self.normalizedHost(URLComponents(string: base)?.host ?? "")
        lock.unlock()
    }

    /// Reconnect to the last Studio when the app opens, unless the user disconnected on purpose.
    func connectOnLaunch(resolution: String) {
        let allowed = UserDefaults.standard.object(forKey: Self.autoConnectStorageKey) as? Bool ?? true
        guard allowed, !wantsConnection, hasMetStudio else { return }
        connectToHub(resolution: resolution)
    }

    /// This iPhone was connected to a Studio before, so there is something to reconnect to.
    var hasMetStudio: Bool { !knownAddresses.isEmpty || !sessionId.isEmpty }

    /// Connect and stay connected: dropped connections are retried until `disconnect()`.
    func connectToHub(resolution: String? = nil) {
        if let res = resolution {
            lastReportedResolution = res
        }
        guard let base = validatedHTTPSBaseURL() else {
            stopConnecting("HTTPS Studio URL required (e.g. https://mac-name.local:8443)")
            return
        }
        if case .invalid(let hexCount) = ConnectionValidation.validateCertPin(pinnedCertSHA256) {
            stopConnecting("Invalid TLS pin (\(hexCount)/64 hex chars). Clear Advanced → TLS Certificate Pin (API tokens go in API Token).")
            return
        }
        if !knownAddresses.contains(base) {
            // A Studio we have not met at this address: don't mix it up with another Mac's addresses.
            setKnownAddresses([])
        }
        let host = Self.normalizedHost(ofURL: base)
        if let staged = pendingToken, staged.host != host { pendingToken = nil }
        if host != lastTargetHost { authRequired = false }
        lastTargetHost = host
        retryActionAfterTrust = { [weak self] in
            self?.connectToHub(resolution: self?.lastReportedResolution)
        }
        lock.lock()
        fatalTLSError = nil
        lock.unlock()
        allowTrustPrompt(for: base)
        wantsConnection = true
        UserDefaults.standard.set(true, forKey: Self.autoConnectStorageKey)
        failedAttempts = 0
        statusMessage = "Connecting to Studio…"
        startAttempt()
    }

    func disconnect() {
        wantsConnection = false
        UserDefaults.standard.set(false, forKey: Self.autoConnectStorageKey)
        closeSocket()
        pendingToken = nil
        authRequired = false
        studioReady = false
        needsProject = false
        statusMessage = "Disconnected"
    }

    /// The app came back on screen. iOS closes connections while an app is suspended.
    func appBecameActive() {
        endBackgroundTask()
        guard wantsConnection else { return }
        if isConnected {
            verifyConnection()
        } else {
            failedAttempts = 0
            startAttempt()
        }
    }

    /// Ask iOS for a little more time to finish sending. Anything left is sent when the app is next opened.
    func appEnteredBackground() {
        guard uploads.waitingCount > 0, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Send photos to Studio") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func networkChanged() {
        guard wantsConnection else { return }
        if isConnected {
            verifyConnection()
        } else if failedAttempts > 0 {
            startAttempt()
        }
    }

    /// Check a connection that may have died silently, e.g. because the USB-C cable was unplugged.
    private func verifyConnection() {
        let task = wsTask
        let askedAt = Date()
        sendPing()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.wsTask === task, self.isConnected, self.lastMessageAt < askedAt else { return }
            self.connectionLost()
        }
    }

    private func closeSocket() {
        connectionAttempt += 1
        reconnectWork?.cancel()
        heartbeat?.invalidate()
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        isConnected = false
        liveViewEnabled = false
        liveFrameInFlight = false
    }

    private func connectionLost(reason: String? = nil) {
        closeSocket()
        studioReady = false
        guard wantsConnection, pendingCertTrust == nil else { return }
        let delay = Self.reconnectDelays[min(failedAttempts, Self.reconnectDelays.count - 1)]
        failedAttempts += 1
        let waiting = uploads.waitingCount
        let detail = reason.flatMap { $0.isEmpty ? nil : $0 }
        if waiting == 0 {
            statusMessage = detail.map { "Reconnecting… \($0)" } ?? "Reconnecting to Studio…"
        } else {
            let suffix = detail.map { " (\($0))" } ?? ""
            statusMessage = "Reconnecting… \(waiting) photo\(waiting == 1 ? "" : "s") safe on this iPhone\(suffix)"
        }
        let retry = DispatchWorkItem { [weak self] in self?.startAttempt() }
        reconnectWork = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
    }

    /// Stop trying: retrying cannot help until the user changes something.
    private func stopConnecting(_ message: String) {
        closeSocket()
        studioReady = false
        wantsConnection = false
        statusMessage = message
    }

    private func startAttempt() {
        closeSocket()
        guard wantsConnection, pendingCertTrust == nil, let primary = validatedHTTPSBaseURL() else { return }
        lock.lock()
        fatalTLSError = nil
        lock.unlock()
        let attempt = connectionAttempt
        var bases = [primary]
        bases += knownAddresses.filter { $0 != primary }

        // Try every known address at once (Wi-Fi, USB-C, .local) and use the first that answers.
        var remaining = bases.count
        var settled = false
        var primaryError: String?
        var anyError: String?
        for base in bases {
            probe(base: base) { [weak self] needsAuth, errorMessage in
                DispatchQueue.main.async {
                    guard let self, self.connectionAttempt == attempt, !settled else { return }
                    remaining -= 1
                    if let needsAuth {
                        settled = true
                        self.openSession(base: base, needsAuth: needsAuth, attempt: attempt)
                    } else {
                        if let errorMessage, !errorMessage.isEmpty {
                            if base == primary {
                                primaryError = errorMessage
                            } else if anyError == nil {
                                anyError = errorMessage
                            }
                        }
                        if remaining == 0 {
                            guard self.pendingCertTrust == nil else { return }
                            let primaryHost = Self.normalizedHost(ofURL: primary)
                            if let fatal = self.takeFatalTLSError(forPrimaryHost: primaryHost) {
                                self.stopConnecting(fatal)
                                return
                            }
                            self.connectionLost(reason: primaryError ?? anyError)
                        }
                    }
                }
            }
        }
    }

    private func openSession(base: String, needsAuth: Bool, attempt: Int) {
        authRequired = needsAuth
        authenticate(base: base, needsAuth: needsAuth) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.connectionAttempt == attempt else { return }
                switch result {
                case .ok: self.joinOpenProject(base: base, attempt: attempt)
                case .needsToken(let request):
                    self.stopConnecting("Not signed in to Studio")
                    self.signInRequest = request
                case .denied(let message): self.stopConnecting(message)
                case .unreachable(let message): self.connectionLost(reason: message)
                }
            }
        }
    }

    /// Ask Studio which project is open and join it. Photos already taken keep the project they were taken for.
    private func joinOpenProject(base: String, attempt: Int) {
        guard let url = URL(string: "\(base)/api/projects/current") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        applyAuthHeader(&request)
        urlSession.dataTask(with: request) { [weak self] data, response, error in
            let reply = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let status = (response as? HTTPURLResponse)?.statusCode
            DispatchQueue.main.async {
                guard let self, self.connectionAttempt == attempt else { return }
                switch status {
                case 200:
                    self.activeBase = base
                    self.studioReady = true
                    if let id = reply?["id"] as? String {
                        self.setProject(id)
                        self.checkScanThenOpenSocket(base: base, attempt: attempt)
                    } else {
                        self.waitForProject(base: base, attempt: attempt)
                    }
                case 404: // Studio from before projects: stay with the scan from the QR code
                    self.checkScanThenOpenSocket(base: base, attempt: attempt)
                case 401, 403:
                    self.connectionLost(reason: "Studio refused session (HTTP \(status ?? 401))")
                default:
                    let reason = error?.localizedDescription ?? status.map { "Studio returned HTTP \($0)" }
                    self.connectionLost(reason: reason)
                }
            }
        }.resume()
    }

    /// Connected, but there is nothing to join yet. The user opens or starts a project in the app.
    private func waitForProject(base: String, attempt: Int) {
        failedAttempts = 0
        if !needsProject {
            needsProject = true
            studioScanName = nil
            sessionFrameCount = 0
            statusMessage = "Connected. No project is open."
        }
        if !sessionId.isEmpty {
            sessionId = ""
            onProjectChange?("")
        }
        // Keep looking: one may be opened on the Mac, or Studio may go away.
        let check = DispatchWorkItem { [weak self] in self?.joinOpenProject(base: base, attempt: attempt) }
        reconnectWork = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: check)
    }

    /// The user typed the API token.
    func signIn(token: String, keep: Bool, for request: SignInRequest) {
        pendingToken = nil
        keepToken = keep
        if !keep {
            TokenStore.delete(studio: request.studio)
            savedTokenRevision += 1
        }
        apiToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        tokenStudio = request.studio
        signInRequest = nil
        connectToHub()
    }

    /// The app opened or started a project itself. Studio also says so, but the app should not have to wait for that.
    func projectChangedHere(_ id: String, name: String?) {
        guard id != sessionId else { return }
        setProject(id)
        studioScanName = name
        rejoin()
    }

    /// The app opened, started or deleted a project itself: join what is open now without waiting for a retry.
    func rejoin() {
        guard wantsConnection else { return }
        failedAttempts = 0
        startAttempt()
    }

    private func setProject(_ id: String) {
        guard id != sessionId, Self.encodedSessionPathSegment(id) != nil else { return }
        sessionId = id
        sessionFrameCount = 0
        onProjectChange?(id)
    }

    /// Another project was opened on the Mac while connected.
    private func projectOpened(_ id: String, name: String?) {
        guard id != sessionId else {
            studioScanName = name
            return
        }
        setProject(id)
        guard wantsConnection, sessionId == id else { return }
        failedAttempts = 0
        startAttempt()
    }

    /// Make sure the scan still exists, so a deleted one is explained instead of retried forever.
    private func checkScanThenOpenSocket(base: String, attempt: Int) {
        guard let session = Self.encodedSessionPathSegment(sessionId),
              let url = URL(string: "\(base)/api/sessions/\(session)") else {
            waitForProject(base: base, attempt: attempt)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        applyAuthHeader(&request)
        urlSession.dataTask(with: request) { [weak self] _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            DispatchQueue.main.async {
                guard let self, self.connectionAttempt == attempt else { return }
                switch status {
                case 200: self.openSocket(base: base, session: session)
                case 404: self.waitForProject(base: base, attempt: attempt)
                case 401, 403:
                    self.connectionLost(reason: "Studio refused session (HTTP \(status ?? 401))")
                default:
                    let reason = error?.localizedDescription ?? status.map { "Studio returned HTTP \($0)" }
                    self.connectionLost(reason: reason)
                }
            }
        }.resume()
    }

    private func openSocket(base: String, session: String) {
        // Strictly wss:// (never cleartext ws://)
        let devName = UIDevice.current.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "iPhone"
        let wsBase = "wss://" + base.dropFirst("https://".count)
        guard let url = URL(string: "\(wsBase)/ws/\(session)?role=single&device_name=\(devName)") else {
            stopConnecting("Invalid WebSocket URL")
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        applyAuthHeader(&request)
        let task = urlSession.webSocketTask(with: request)
        // Studio sends the whole project after a change. With many photos that is more than the default 1 MB,
        // which would close the connection.
        task.maximumMessageSize = 32 * 1024 * 1024
        wsTask = task
        activeBase = base
        task.resume()
        receive(on: task)
    }

    /// Called only once the connection is really open.
    fileprivate func socketOpened(_ task: URLSessionWebSocketTask) {
        guard task === wsTask else { return }
        isConnected = true
        studioReady = true
        needsProject = false
        failedAttempts = 0
        lastMessageAt = Date()
        announcedClockSync = false
        studioSupportsLiveView = false
        studioScanName = nil
        statusMessage = "Connected · Syncing clock…"
        sendJSON(["type": "hello", "supports_live_view": true])
        sendStatus(resolution: lastReportedResolution)
        runClockSyncBurst()
        uploads.resume(restart: true)

        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, self.isConnected else { return }
            if Date().timeIntervalSince(self.lastMessageAt) > 15 {
                self.connectionLost()
            } else {
                self.sendPing()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer
    }

    private func sendPing() {
        sendJSON(["type": "clock_ping", "t0": Date().timeIntervalSince1970 * 1000.0])
    }

    private func setKnownAddresses(_ addresses: [String]) {
        knownAddresses = addresses
        UserDefaults.standard.set(addresses, forKey: Self.addressesStorageKey)
    }

    /// Studio told us every address it can be reached on. Keep only valid local HTTPS ones.
    private func learnAddresses(_ raw: [String]) {
        let valid = raw.prefix(8).compactMap { PairingPayload.parse($0)?.hubBaseURL }
        // Keep earlier addresses too: the USB-C one is needed again when the cable goes back in.
        let others = [validatedHTTPSBaseURL(), activeBase].compactMap { $0 } + knownAddresses
        var merged: [String] = []
        for address in valid + others where !merged.contains(address) {
            merged.append(address)
        }
        setKnownAddresses(Array(merged.prefix(8)))
    }

    // MARK: - Live View

    /// Send a small preview picture. Skipped while the previous one is still being sent, so it never builds up a delay.
    func sendLiveFrame(_ jpeg: Data) {
        guard isConnected, liveViewEnabled, !liveFrameInFlight, let task = wsTask else { return }
        liveFrameInFlight = true
        task.send(.data(jpeg)) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.wsTask === task else { return }
                self.liveFrameInFlight = false
            }
        }
    }

    func setLiveView(enabled: Bool) {
        sendJSON(["type": "set_live_view", "enabled": enabled])
    }

    // MARK: - Clock Sync & Status

    func runClockSyncBurst() {
        syncSamples.removeAll()
        for i in 0..<8 {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(i * 80)) { [weak self] in
                self?.sendPing()
            }
        }
    }

    /// Ask Studio to schedule a synchronized shutter trigger (compatible with Manual Lazy Susan & AutoRig).
    func triggerCapture(leadMs: Int = 90) {
        sendJSON(["type": "trigger_capture", "lead_ms": leadMs])
    }

    /// The camera is on screen, so a photo asked for by Studio can be taken.
    var cameraIsOpen = false {
        didSet {
            guard cameraIsOpen != oldValue else { return }
            if !cameraIsOpen {
                // Nothing to control any more, and closing the camera turns its light off.
                cameraStateWork?.cancel()
                cameraStateWork = nil
                (lastTorchEnabled, lastTorchAvailable, lastZoomStops) = (false, false, [])
            }
            sendStatus(resolution: lastReportedResolution)
        }
    }

    func sendStatus(resolution: String) {
        lastReportedResolution = resolution
        sendJSON([
            "type": "device_status",
            "device_name": "\(UIDevice.current.name) (Native 48MP)",
            "rtt_ms": round(rttMs * 10) / 10,
            "clock_offset_ms": round(clockOffsetMs * 10) / 10,
            "resolution": resolution,
            "ready": cameraIsOpen,
            "pending_uploads": uploads.waitingCount,
            "torch_enabled": lastTorchEnabled,
            "torch_available": lastTorchAvailable,
            "zoom_factor": Self.twoDecimals(lastZoomFactor),
            "zoom_stops": lastZoomStops.map(Self.twoDecimals),
        ])
    }

    private static func twoDecimals(_ value: Double) -> Double { (value * 100).rounded() / 100 }

    /// Tell Studio how the light and zoom are set. Pinching changes the zoom many times a second, so the
    /// newest state goes out about seven times a second at most.
    func sendCameraState(
        resolution: String, torchEnabled: Bool, torchAvailable: Bool, zoomFactor: Double, zoomStops: [Double]
    ) {
        lastReportedResolution = resolution
        lastTorchEnabled = torchEnabled
        lastTorchAvailable = torchAvailable
        if zoomFactor.isFinite { lastZoomFactor = zoomFactor }
        lastZoomStops = zoomStops.filter(\.isFinite)
        guard cameraStateWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.cameraStateWork = nil
            self.sendStatus(resolution: self.lastReportedResolution)
        }
        cameraStateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    // MARK: - Uploads (48MP HEIF + LiDAR Depth + Motion Telemetry)

    /// Save a photo on this iPhone, then send it to the Mac as soon as it can be reached.
    func uploadCapture(payload: CapturedPhotoPayload, shotId: String, skewMs: Double, target: CaptureTarget) {
        var fields = [
            "camera_role": "single",
            "pair_id": shotId,
            "device_name": "\(UIDevice.current.name) (Native)",
            "capture_skew_ms": String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), skewMs),
        ]
        fields["motion_meta"] = payload.motionMeta
        fields["camera_meta"] = payload.cameraMeta
        var files = [UploadAttachment(
            field: "file",
            filename: "\(shotId).\(payload.fileExtension)",
            mimeType: payload.mimeType,
            data: payload.imageData
        )]
        if let depthBin = payload.depthBin, let depthMeta = payload.depthMeta {
            fields["depth_meta"] = depthMeta
            files.append(UploadAttachment(
                field: "depth_file",
                filename: "\(shotId)_depth.bin",
                mimeType: "application/octet-stream",
                data: depthBin
            ))
        }
        save(kind: .photo, shotId: shotId, target: target, fields: fields, files: files)
    }

    /// A photo from the Photos app. It waits and sends like one taken here.
    func uploadImported(_ data: Data, fileExtension: String, mimeType: String, target: CaptureTarget) {
        let name = "import_\(UUID().uuidString.prefix(8).lowercased())"
        let fields = ["camera_role": "single", "pair_id": name, "device_name": "\(UIDevice.current.name) (Photos)"]
        let file = UploadAttachment(field: "file", filename: "\(name).\(fileExtension)", mimeType: mimeType, data: data)
        save(kind: .photo, shotId: name, target: target, fields: fields, files: [file])
    }

    func uploadFocusBracket(images: [Data], shotId: String, target: CaptureTarget) {
        let fields = [
            "camera_role": "single",
            "pair_id": shotId,
            "device_name": "\(UIDevice.current.name) (48MP Focus Stack)",
            "align": "true",
        ]
        let files = images.enumerated().map { index, data in
            UploadAttachment(
                field: "files",
                filename: "\(shotId)_plane_\(index).heic",
                mimeType: "image/heic",
                data: data
            )
        }
        save(kind: .focusStack, shotId: shotId, target: target, fields: fields, files: files)
    }

    /// The scan and Mac that are open now. Take this when the shutter is pressed, not when the photo is ready:
    /// a focus stack takes seconds, and the user may have opened another scan by then.
    func captureTarget() -> CaptureTarget {
        captureTarget(sessionId: sessionId)
    }

    func captureTarget(sessionId: String) -> CaptureTarget {
        let host = currentStudioHost
        return CaptureTarget(sessionId: sessionId, studioKey: studioKey(host: host), studioHost: host)
    }

    private func save(
        kind: PendingUpload.Kind,
        shotId: String,
        target: CaptureTarget,
        fields: [String: String],
        files: [UploadAttachment]
    ) {
        DispatchQueue.main.async {
            self.uploads.add(
                kind: kind,
                shotId: shotId,
                target: target,
                fields: fields,
                attachments: files
            ) { error in
                if let error {
                    self.captureProblem = "This photo was not saved. Free up some iPhone storage, then take it again.\n\n\(error.localizedDescription)"
                } else if self.isConnected {
                    self.statusMessage = "Sending \(shotId)…"
                } else {
                    self.statusMessage = "\(shotId) is safe on this iPhone. It will send when Studio is back."
                }
            }
        }
    }

    private var currentStudioHost: String {
        URLComponents(string: activeBase ?? hubBaseURL)?.host?.lowercased() ?? ""
    }


    /// Called on the upload queue's thread.
    private func uploadDestination(for item: PendingUpload) -> UploadQueue.Destination {
        DispatchQueue.main.sync {
            guard isConnected, let base = activeBase else { return .hold("Waiting for Studio") }
            let host = currentStudioHost
            guard CaptureTarget.isSameStudio(
                itemKey: item.studioKey, itemHost: item.studioHost, key: studioKey(host: host), host: host
            ) else { return .wrongStudio }
            let endpoint = item.kind == .photo ? "upload" : "upload-focus-bracket"
            guard let session = Self.encodedSessionPathSegment(item.sessionId),
                  let url = URL(string: "\(base)/api/sessions/\(session)/\(endpoint)") else {
                return .hold("Saved scan is not valid")
            }
            var request = URLRequest(url: url)
            applyAuthHeader(&request)
            return .send(request)
        }
    }

    // MARK: - Requests to Studio

    enum StudioError: LocalizedError {
        case notConnected
        case refused(Int, String)

        var errorDescription: String? {
            switch self {
            case .notConnected: return "Studio is not connected."
            case .refused(_, let message): return message
            }
        }
    }

    /// Ask Studio for something, with the same certificate checks and sign-in as the rest of the connection.
    @MainActor
    func request(_ method: String, _ path: String, body: [String: Any]? = nil, timeout: TimeInterval = 20) async throws -> Data {
        let request = try studioRequest(method, path, body: body, timeout: timeout)
        let (data, response) = try await urlSession.data(for: request)
        try check(response, body: data)
        return data
    }

    /// Download a file to a temporary place. The caller moves or deletes it.
    @MainActor
    func download(_ path: String) async throws -> URL {
        let request = try studioRequest("GET", path, body: nil, timeout: 120)
        let (file, response) = try await urlSession.download(for: request)
        do {
            try check(response, body: (try? Data(contentsOf: file, options: .mappedIfSafe)) ?? Data())
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return file
    }

    @MainActor
    private func studioRequest(_ method: String, _ path: String, body: [String: Any]?, timeout: TimeInterval) throws -> URLRequest {
        guard studioReady, let base = activeBase else { throw StudioError.notConnected }
        // Paths come from Studio's replies. Never let one point the sign-in token at another server.
        guard path.hasPrefix("/api/"), let url = URL(string: base + path) else {
            throw StudioError.refused(0, "Studio sent an address the app cannot use.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if method == "POST" {
            // Studio only accepts JSON here, even when there is nothing to say.
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body ?? [:])
        }
        applyAuthHeader(&request)
        return request
    }

    private func check(_ response: URLResponse, body: Data) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard !(200..<300).contains(status) else { return }
        throw StudioError.refused(status, JSON(data: body)["detail"].string ?? "Studio could not do this (error \(status)).")
    }

    // MARK: - Private WS & Helpers

    /// Main thread.
    private func applyAuthHeader(_ request: inout URLRequest) {
        guard authRequired, let scheme = request.url?.scheme?.lowercased(),
              scheme == "https" || scheme == "wss" else {
            return
        }
        let token = token(forHost: request.url?.host)
        if !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-OrbitScan-Token")
        }
    }

    private func sendJSON(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else { return }
        wsTask?.send(.string(text)) { _ in }
    }

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                DispatchQueue.main.async {
                    if self.wsTask === task { self.lastMessageAt = Date() }
                }
                if case .string(let text) = message { self.handleMessage(text) }
                self.receive(on: task)
            case .failure:
                DispatchQueue.main.async {
                    guard self.wsTask === task else { return }
                    self.connectionLost()
                }
            }
        }
    }

    private func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = msg["type"] as? String else { return }
        DispatchQueue.main.async { self.studioEvents.send((type, JSON(msg))) }

        if type == "clock_pong",
           let t0 = msg["t0"] as? Double,
           let serverMs = msg["server_time_ms"] as? Double {
            let t1 = Date().timeIntervalSince1970 * 1000.0
            let rtt = t1 - t0
            let offset = serverMs - (t1 - rtt / 2.0)
            DispatchQueue.main.async {
                self.addClockSample(rtt: rtt, offset: offset)
            }
        } else if type == "studio_hello" || type == "studio_addresses" {
            DispatchQueue.main.async {
                self.learnAddresses(msg["addresses"] as? [String] ?? [])
                guard type == "studio_hello" else { return }
                self.studioSupportsLiveView = true
                self.studioScanName = msg["session_name"] as? String
                self.sessionFrameCount = msg["frame_count"] as? Int ?? 0
            }
        } else if type == "project_opened", let id = msg["session_id"] as? String {
            DispatchQueue.main.async { self.projectOpened(id, name: msg["session_name"] as? String) }
        } else if type == "set_live_view", let enabled = msg["enabled"] as? Bool {
            DispatchQueue.main.async {
                self.liveViewEnabled = enabled && self.isConnected
            }
        } else if type == "fire_shutter",
                  let shotId = msg["pair_id"] as? String,
                  let fireAtServerMs = msg["fire_at_server_ms"] as? Double {
            // Remember which scan this shot is for before waiting for the shutter moment.
            let target = DispatchQueue.main.sync { self.captureTarget() }
            let targetLocalMs = fireAtServerMs - clockOffsetMs
            let delaySec = max(0.0, (targetLocalMs - Date().timeIntervalSince1970 * 1000.0) / 1000.0)
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delaySec) { [weak self] in
                guard let self = self else { return }
                let actualServerMs = Date().timeIntervalSince1970 * 1000.0 + self.clockOffsetMs
                self.onScheduledShutter?(shotId, actualServerMs - fireAtServerMs, target)
            }
        } else if type == "set_torch", let enabled = msg["enabled"] as? Bool {
            DispatchQueue.main.async {
                self.onRemoteTorchChange?(enabled)
            }
        } else if type == "set_zoom", let zoom = msg["zoom"] as? Double, zoom.isFinite, zoom >= 0.25, zoom <= 20 {
            DispatchQueue.main.async {
                self.onRemoteZoomChange?(zoom)
            }
        } else if type == "frame_added", let frameCount = msg["frame_count"] as? Int {
            DispatchQueue.main.async {
                self.sessionFrameCount = frameCount
            }
        } else if type == "session_updated", let frames = (msg["session"] as? [String: Any])?["frames"] as? [Any] {
            DispatchQueue.main.async {
                self.sessionFrameCount = frames.count
            }
        }
    }

    private func addClockSample(rtt: Double, offset: Double) {
        syncSamples.append((rtt, offset))
        if syncSamples.count > 16 { syncSamples.removeFirst() }
        guard syncSamples.count >= 4 else { return }
        let best = syncSamples.sorted { $0.rtt < $1.rtt }.prefix(4)
        rttMs = best.map(\.rtt).reduce(0, +) / Double(best.count)
        clockOffsetMs = best.map(\.offset).reduce(0, +) / Double(best.count)
        if !announcedClockSync {
            announcedClockSync = true
            statusMessage = studioScanName.map { "Connected to \($0)" } ?? "Connected to Studio"
            sendStatus(resolution: lastReportedResolution)
        }
    }

    // MARK: - Strict Local LAN / mDNS Host Classification

    /// Returns true ONLY for exact `localhost`, valid `.local` mDNS hostnames, or parsed RFC 1918 / loopback /
    /// link-local / RFC 4193 IPv4 & IPv6 literals — zero string-prefix matching on DNS hostnames.
    static func isLocalLANHost(_ host: String) -> Bool {
        var clean = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if clean.hasPrefix("[") && clean.hasSuffix("]") {
            clean = String(clean.dropFirst().dropLast())
        }
        if clean.hasSuffix(".") {
            clean = String(clean.dropLast())
        }
        guard !clean.isEmpty else { return false }

        if clean == "localhost" {
            return true
        }

        if clean.hasSuffix(".local") {
            let prefix = clean.dropLast(".local".count)
            guard !prefix.isEmpty,
                  !prefix.hasPrefix("."),
                  !prefix.hasSuffix("."),
                  !prefix.contains("..") else {
                return false
            }
            let validChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-.")
            return prefix.unicodeScalars.allSatisfy { validChars.contains($0) }
        }

        if let ipv4 = IPv4Address(clean) {
            return isLocalIPv4Bytes(ipv4.rawValue)
        }

        let ipv6Candidate: String
        if let pct = clean.firstIndex(of: "%") {
            ipv6Candidate = String(clean[..<pct])
        } else {
            ipv6Candidate = clean
        }

        if let ipv6 = IPv6Address(ipv6Candidate) {
            let bytes = [UInt8](ipv6.rawValue)
            guard bytes.count == 16 else { return false }

            // Loopback ::1
            if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
                return true
            }
            // Unique Local Address fc00::/7
            if (bytes[0] & 0xFE) == 0xFC {
                return true
            }
            // Link-Local fe80::/10
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
                return true
            }
            // IPv4-mapped IPv6 ::ffff:a.b.c.d
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                return isLocalIPv4Bytes(Data(bytes[12..<16]))
            }
            return false
        }

        return false
    }

    private static func isLocalIPv4Bytes(_ raw: Data) -> Bool {
        let bytes = [UInt8](raw)
        guard bytes.count == 4 else { return false }
        let b0 = bytes[0]
        let b1 = bytes[1]
        if b0 == 127 { return true }                          // Loopback (/8)
        if b0 == 10 { return true }                           // RFC 1918 private (/8)
        if b0 == 172 && (16...31).contains(b1) { return true } // RFC 1918 private (/12)
        if b0 == 192 && b1 == 168 { return true }             // RFC 1918 private (/16)
        if b0 == 169 && b1 == 254 { return true }             // Link-local (/16)
        return false
    }

    static func normalizedPin(_ raw: String) -> String {
        ConnectionValidation.normalizeHexPin(raw)
    }

    private static func leafCertificateDetails(trust: SecTrust) -> (sha256: String, keySHA256: String, commonName: String)? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              let key = SecCertificateCopyKey(leaf),
              let keyData = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
            return nil
        }
        let keyHex = SHA256.hash(data: keyData).map { String(format: "%02x", $0) }.joined()
        let der = SecCertificateCopyData(leaf) as Data
        let digest = SHA256.hash(data: der)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let summary = (SecCertificateCopySubjectSummary(leaf) as String?) ?? "OrbitScan Studio Local Certificate"
        return (hex, keyHex, summary)
    }
}

extension OrbitSyncManager: URLSessionWebSocketDelegate {
    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        DispatchQueue.main.async { self.socketOpened(webSocketTask) }
    }

    /// Strict local-network TLS trust:
    /// 1. If the user configured an explicit SHA-256 leaf pin, enforce exact match.
    /// 2. If the certificate chains to a system-trusted CA, allow standard verification.
    /// 3. For self-signed certificates on verified local LAN / `.local` hosts only, accept a Studio whose public key
    ///    (or exact certificate) the user approved; otherwise cancel and prompt with exact SHA-256 fingerprint(s).
    /// 4. Never accept untrusted certificates for public/non-LAN hosts.
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let host = challenge.protectionSpace.host
        let normalizedHost = Self.normalizedHost(host)
        let leafDetails = Self.leafCertificateDetails(trust: trust)

        // 1. Explicit SHA-256 pin check (thread-safe read)
        switch ConnectionValidation.validateCertPin(pinnedCertSHA256) {
        case .invalid(let hexCount):
            let msg = "Invalid TLS pin (\(hexCount)/64 hex chars). Clear Advanced → TLS Certificate Pin (API tokens go in API Token)."
            recordFatalTLSError(host: normalizedHost, message: msg)
            DispatchQueue.main.async {
                self.statusMessage = msg
            }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        case .valid(let expectedPin):
            if let actual = leafDetails, actual.sha256 == expectedPin {
                recordSeenKey(actual.keySHA256, host: normalizedHost)
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                let msg = "TLS certificate pin mismatch for \(host). Clear Advanced → TLS Certificate Pin or re-scan Studio's QR code."
                recordFatalTLSError(host: normalizedHost, message: msg)
                DispatchQueue.main.async {
                    self.statusMessage = msg
                }
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        case .empty:
            break
        }

        // 2. Standard system CA evaluation (e.g., Let's Encrypt or user-installed local CA)
        var evalError: CFError?
        if SecTrustEvaluateWithError(trust, &evalError) {
            if let key = leafDetails?.keySHA256 { recordSeenKey(key, host: normalizedHost) }
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        // 3. Self-signed certificate on verified local LAN / mDNS host: require explicit TOFU approval
        guard Self.isLocalLANHost(host), let details = leafDetails else {
            let msg = ConnectionValidation.untrustedHostMessage(for: host)
            recordFatalTLSError(host: normalizedHost, message: msg)
            DispatchQueue.main.async {
                self.statusMessage = msg
            }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        if isApproved(host: normalizedHost, certSHA256: details.sha256, keySHA256: details.keySHA256) {
            recordSeenKey(details.keySHA256, host: normalizedHost)
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        lock.lock()
        let mayPrompt = normalizedHost == promptHost
        lock.unlock()
        guard mayPrompt else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let existingPin = lookupTrustedFingerprint(forHost: normalizedHost)

        // Not yet trusted or fingerprint changed — cancel this request and prompt the user
        DispatchQueue.main.async {
            if self.pendingCertTrust?.host != normalizedHost || self.pendingCertTrust?.sha256 != details.sha256 {
                self.pendingCertTrust = PendingCertificateTrust(
                    host: normalizedHost,
                    sha256: details.sha256,
                    publicKeySHA256: details.keySHA256,
                    commonName: details.commonName,
                    previousSha256: existingPin
                )
            }
            self.statusMessage = existingPin != nil
                ? "WARNING: TLS certificate changed for \(normalizedHost)"
                : "Verify TLS certificate for \(normalizedHost)"
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
