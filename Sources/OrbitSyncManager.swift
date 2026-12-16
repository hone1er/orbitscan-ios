// SPDX-License-Identifier: MPL-2.0
import Combine
import CryptoKit
import Foundation
import Network
import Security
import UIKit

/// Summary of an active scan session returned by OrbitScan Studio's `GET /api/sessions`.
struct StudioSessionSummary: Identifiable, Equatable {
    let id: String
    let name: String
    let frameCount: Int
    let matPreset: String
}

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
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. JSON pairing payload: {"hub":"https://...","session":"...","pin":"..."}
        if trimmed.hasPrefix("{") {
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawHub = (obj["hub"] as? String) ?? (obj["url"] as? String) else {
                return nil
            }
            let rawSession = (obj["session"] as? String) ?? (obj["session_id"] as? String)
            let rawPin = (obj["pin"] as? String) ?? (obj["sha256"] as? String)
            return validateAndBuild(rawHub: rawHub, rawSession: rawSession, rawPin: rawPin)
        }

        guard let components = URLComponents(string: trimmed) else { return nil }
        let scheme = (components.scheme ?? "").lowercased()

        // 2. Custom scheme: orbitscan://pair?hub=https://...&session=...&pin=...
        if scheme == "orbitscan" {
            let items = components.queryItems ?? []
            guard let rawHub = items.first(where: { $0.name == "hub" || $0.name == "url" })?.value else {
                return nil
            }
            let rawSession = items.first(where: { $0.name == "session" || $0.name == "session_id" })?.value
            let rawPin = items.first(where: { $0.name == "pin" || $0.name == "sha256" })?.value
            return validateAndBuild(rawHub: rawHub, rawSession: rawSession, rawPin: rawPin)
        }

        // 3. Direct OrbitScan Studio QR URL: https://<lan-host>:8443/phone?session=<id>
        let items = components.queryItems ?? []
        let rawSession = items.first(where: { $0.name == "session" || $0.name == "session_id" })?.value
        let rawPin = items.first(where: { $0.name == "pin" || $0.name == "sha256" })?.value
        return validateAndBuild(rawHub: trimmed, rawSession: rawSession, rawPin: rawPin)
    }

    private static func validateAndBuild(
        rawHub: String,
        rawSession: String?,
        rawPin: String?
    ) -> PairingPayload? {
        let cleanedHub = rawHub.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: cleanedHub),
              (comps.scheme ?? "").lowercased() == "https",
              comps.user == nil,
              comps.password == nil,
              let host = comps.host,
              !host.isEmpty,
              OrbitSyncManager.isLocalLANHost(host) else {
            return nil
        }

        if let port = comps.port, !(1...65535).contains(port) {
            return nil
        }

        // Validate optional certificate pin: if supplied, must be exact 64 hex chars (SHA-256)
        var validatedPin: String?
        if let rawPinStr = rawPin?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPinStr.isEmpty {
            let normalized = OrbitSyncManager.normalizedPin(rawPinStr)
            guard normalized.count == 64 else { return nil }
            validatedPin = normalized
        }

        var validatedSession: String?
        if let rawSess = rawSession?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSess.isEmpty {
            guard OrbitSyncManager.encodedSessionPathSegment(rawSess) != nil else { return nil }
            validatedSession = rawSess
        }

        let formattedHost = host.contains(":") ? "[\(host)]" : host
        let portPart = comps.port.map { ":\($0)" } ?? ""
        let normalizedBase = "https://\(formattedHost)\(portPart)"

        return PairingPayload(
            hubBaseURL: normalizedBase,
            host: host,
            sessionId: validatedSession,
            certPinSHA256: validatedPin
        )
    }
}

/// Synchronizes auth, sessions, remote shutter triggers, clock offset, and 48MP + LiDAR uploads
/// with OrbitScan Studio over HTTPS + WSS with strict local-network TLS certificate trust.
final class OrbitSyncManager: NSObject, ObservableObject {
    @Published private(set) var isConnected = false
    /// True from the moment the user connects until they disconnect, including while reconnecting.
    @Published private(set) var wantsConnection = false
    /// Studio asked this iPhone for a live camera view.
    @Published private(set) var liveViewEnabled = false
    /// False for older Studio versions, which have no live view.
    @Published private(set) var studioSupportsLiveView = false
    @Published private(set) var studioScanName: String?
    /// Something the user must know about a photo that was not taken or not saved.
    @Published var captureProblem: String?
    @Published var isAuthenticating = false
    @Published var authRequired = false
    @Published var rttMs: Double = 0
    @Published var clockOffsetMs: Double = 0
    @Published var sessionFrameCount = 0
    @Published var statusMessage = "Disconnected"
    @Published var availableSessions: [StudioSessionSummary] = []
    @Published var pendingCertTrust: PendingCertificateTrust?
    @Published private(set) var trustedLocalCerts: [String: String] = [:]

    var hubBaseURL: String = "https://orbitscan-studio.local:8443"
    var sessionId: String = ""
    /// Optional ORBITSCAN_API_TOKEN kept strictly in memory, exchanged via `/api/auth/session` and sent via `X-OrbitScan-Token`.
    var apiToken: String = ""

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

    // Connection state below is used only on the main thread.
    private var activeBase: String?
    private var knownAddresses: [String] = []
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

    private func lookupTrustedFingerprint(forHost host: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return trustedLocalCerts[host.lowercased()]
    }

    // MARK: - Auth Session & Session Discovery

    /// Probe `/api/config/public`, authenticate via `/api/auth/session` when a token is provided,
    /// and fetch active sessions from `/api/sessions`.
    func fetchSessions(completion: (([StudioSessionSummary]) -> Void)? = nil) {
        guard let base = validatedHTTPSBaseURL() else {
            DispatchQueue.main.async {
                self.statusMessage = "HTTPS Studio URL required (https://…)"
            }
            completion?([])
            return
        }

        allowTrustPrompt(for: base)
        retryActionAfterTrust = { [weak self] in
            self?.fetchSessions(completion: completion)
        }

        authenticateIfNeeded(base: base) { [weak self] authOk, authErr in
            guard let self = self else { return }
            guard authOk else {
                DispatchQueue.main.async {
                    if self.pendingCertTrust == nil {
                        self.statusMessage = authErr ?? "Authentication failed"
                    }
                }
                completion?([])
                return
            }

            guard let url = URL(string: "\(base)/api/sessions") else {
                completion?([])
                return
            }
            var req = URLRequest(url: url)
            self.applyAuthHeader(&req)

            self.urlSession.dataTask(with: req) { data, resp, err in
                if let err = err {
                    DispatchQueue.main.async {
                        if self.pendingCertTrust == nil {
                            self.statusMessage = "Session fetch error: \(err.localizedDescription)"
                        }
                    }
                    completion?([])
                    return
                }
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                      let data = data,
                      let rawList = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    DispatchQueue.main.async {
                        if let http = resp as? HTTPURLResponse, http.statusCode == 401 {
                            self.authRequired = true
                            self.statusMessage = "API Token required (401)"
                        } else {
                            self.statusMessage = "Could not load Studio sessions"
                        }
                    }
                    completion?([])
                    return
                }

                let parsed: [StudioSessionSummary] = rawList.compactMap { item in
                    guard let id = item["id"] as? String else { return nil }
                    let name = (item["name"] as? String) ?? id
                    let frameCount = (item["frame_count"] as? Int)
                        ?? ((item["frames"] as? [Any])?.count ?? 0)
                    let matPreset = (item["mat_preset"] as? String) ?? "standard"
                    return StudioSessionSummary(
                        id: id,
                        name: name,
                        frameCount: frameCount,
                        matPreset: matPreset
                    )
                }

                DispatchQueue.main.async {
                    self.availableSessions = parsed
                    if self.sessionId.isEmpty, let first = parsed.first {
                        self.sessionId = first.id
                    }
                    self.statusMessage = parsed.isEmpty
                        ? "Connected · Create a scan session in Studio"
                        : "Found \(parsed.count) Studio session(s)"
                    completion?(parsed)
                }
            }.resume()
        }
    }

    private enum AuthResult {
        case ok
        case denied(String)
        case unreachable(String)
    }

    private func authenticateIfNeeded(base: String, completion: @escaping (Bool, String?) -> Void) {
        DispatchQueue.main.async { self.isAuthenticating = true }
        let finish: (Bool, String?) -> Void = { ok, message in
            DispatchQueue.main.async { self.isAuthenticating = false }
            completion(ok, message)
        }
        probe(base: base) { [weak self] needsAuth, error in
            guard let self else { return }
            guard let needsAuth else {
                finish(false, "Studio unreachable: \(error ?? "no answer")")
                return
            }
            self.authenticate(base: base, needsAuth: needsAuth) { result in
                switch result {
                case .ok: finish(true, nil)
                case .denied(let message), .unreachable(let message): finish(false, message)
                }
            }
        }
    }

    /// Check that Studio answers at this address. Passes nil if it does not, else whether it needs a token.
    private func probe(base: String, completion: @escaping (Bool?, String?) -> Void) {
        guard base.lowercased().hasPrefix("https://"), let url = URL(string: "\(base)/api/config/public") else {
            completion(nil, "HTTPS Studio URL required")
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        urlSession.dataTask(with: request) { [weak self] data, _, error in
            guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["project_name"] != nil else {
                completion(nil, error?.localizedDescription)
                return
            }
            let needsAuth = obj["auth_required"] as? Bool ?? false
            DispatchQueue.main.async { self?.authRequired = needsAuth }
            completion(needsAuth, nil)
        }.resume()
    }

    private func authenticate(base: String, needsAuth: Bool, completion: @escaping (AuthResult) -> Void) {
        let token = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            completion(needsAuth ? .denied("Enter Studio API Token") : .ok)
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
        urlSession.dataTask(with: request) { _, response, error in
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200: completion(.ok)
            case 401, 403: completion(.denied("Invalid API Token"))
            default: completion(.unreachable("Auth error: \(error?.localizedDescription ?? "Studio had a problem")"))
            }
        }.resume()
    }

    // MARK: - Connection (main thread)

    private func allowTrustPrompt(for base: String) {
        lock.lock()
        promptHost = URLComponents(string: base)?.host?.lowercased() ?? ""
        lock.unlock()
    }

    /// Reconnect to the last Studio when the app opens, unless the user disconnected on purpose.
    func connectOnLaunch(resolution: String) {
        let allowed = UserDefaults.standard.object(forKey: Self.autoConnectStorageKey) as? Bool ?? true
        guard allowed, !wantsConnection, Self.encodedSessionPathSegment(sessionId) != nil else { return }
        connectToHub(resolution: resolution)
    }

    /// Connect and stay connected: dropped connections are retried until `disconnect()`.
    func connectToHub(resolution: String? = nil) {
        if let res = resolution {
            lastReportedResolution = res
        }
        guard let base = validatedHTTPSBaseURL() else {
            statusMessage = "HTTPS Studio URL required (https://…)"
            return
        }
        guard Self.encodedSessionPathSegment(sessionId) != nil else {
            statusMessage = "Select or enter a valid Session ID"
            return
        }
        if !knownAddresses.contains(base) {
            // A Studio we have not met at this address: don't mix it up with another Mac's addresses.
            setKnownAddresses([])
        }
        retryActionAfterTrust = { [weak self] in
            self?.connectToHub(resolution: self?.lastReportedResolution)
        }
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

    private func connectionLost() {
        closeSocket()
        guard wantsConnection, pendingCertTrust == nil else { return }
        let delay = Self.reconnectDelays[min(failedAttempts, Self.reconnectDelays.count - 1)]
        failedAttempts += 1
        let waiting = uploads.waitingCount
        statusMessage = waiting == 0
            ? "Reconnecting to Studio…"
            : "Reconnecting… \(waiting) photo\(waiting == 1 ? "" : "s") safe on this iPhone"
        let retry = DispatchWorkItem { [weak self] in self?.startAttempt() }
        reconnectWork = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
    }

    /// Stop trying: retrying cannot help until the user changes something.
    private func stopConnecting(_ message: String) {
        closeSocket()
        wantsConnection = false
        statusMessage = message
    }

    private func startAttempt() {
        closeSocket()
        guard wantsConnection, pendingCertTrust == nil, let primary = validatedHTTPSBaseURL() else { return }
        let attempt = connectionAttempt
        var bases = [primary]
        bases += knownAddresses.filter { $0 != primary }

        // Try every known address at once (Wi-Fi, USB-C, .local) and use the first that answers.
        var remaining = bases.count
        var settled = false
        for base in bases {
            probe(base: base) { [weak self] needsAuth, _ in
                DispatchQueue.main.async {
                    guard let self, self.connectionAttempt == attempt, !settled else { return }
                    remaining -= 1
                    if let needsAuth {
                        settled = true
                        self.openSession(base: base, needsAuth: needsAuth, attempt: attempt)
                    } else if remaining == 0 {
                        self.connectionLost()
                    }
                }
            }
        }
    }

    private func openSession(base: String, needsAuth: Bool, attempt: Int) {
        authenticate(base: base, needsAuth: needsAuth) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.connectionAttempt == attempt else { return }
                switch result {
                case .ok: self.checkScanThenOpenSocket(base: base, attempt: attempt)
                case .denied(let message): self.stopConnecting(message)
                case .unreachable: self.connectionLost()
                }
            }
        }
    }

    /// Make sure the scan still exists, so a deleted one is explained instead of retried forever.
    private func checkScanThenOpenSocket(base: String, attempt: Int) {
        guard let session = Self.encodedSessionPathSegment(sessionId),
              let url = URL(string: "\(base)/api/sessions/\(session)") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        applyAuthHeader(&request)
        urlSession.dataTask(with: request) { [weak self] _, response, _ in
            DispatchQueue.main.async {
                guard let self, self.connectionAttempt == attempt else { return }
                switch (response as? HTTPURLResponse)?.statusCode {
                case 200: self.openSocket(base: base, session: session)
                case 404: self.stopConnecting("This scan was deleted in Studio. Scan the new QR code.")
                default: self.connectionLost()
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
        wsTask = task
        activeBase = base
        task.resume()
        receive(on: task)
    }

    /// Called only once the connection is really open.
    fileprivate func socketOpened(_ task: URLSessionWebSocketTask) {
        guard task === wsTask else { return }
        isConnected = true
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

    func sendStatus(resolution: String) {
        lastReportedResolution = resolution
        sendJSON([
            "type": "device_status",
            "device_name": "\(UIDevice.current.name) (Native 48MP)",
            "rtt_ms": round(rttMs * 10) / 10,
            "clock_offset_ms": round(clockOffsetMs * 10) / 10,
            "resolution": resolution,
            "ready": true,
            "pending_uploads": uploads.waitingCount,
        ])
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

    // MARK: - Private WS & Helpers

    private func applyAuthHeader(_ request: inout URLRequest) {
        guard let scheme = request.url?.scheme?.lowercased(),
              scheme == "https" || scheme == "wss" else {
            return
        }
        let trimmedToken = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            request.setValue(trimmedToken, forHTTPHeaderField: "X-OrbitScan-Token")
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
        raw.lowercased().filter { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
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
        let leafDetails = Self.leafCertificateDetails(trust: trust)

        // 1. Explicit SHA-256 pin check (thread-safe read)
        let expectedPin = Self.normalizedPin(pinnedCertSHA256)
        if !expectedPin.isEmpty {
            if let actual = leafDetails, actual.sha256 == expectedPin {
                recordSeenKey(actual.keySHA256, host: host)
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                DispatchQueue.main.async {
                    self.statusMessage = "TLS pin mismatch — connection rejected"
                }
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }

        // 2. Standard system CA evaluation (e.g., Let's Encrypt or user-installed local CA)
        var evalError: CFError?
        if SecTrustEvaluateWithError(trust, &evalError) {
            if let key = leafDetails?.keySHA256 { recordSeenKey(key, host: host) }
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        // 3. Self-signed certificate on verified local LAN / mDNS host: require explicit TOFU approval
        guard Self.isLocalLANHost(host), let details = leafDetails else {
            DispatchQueue.main.async {
                self.statusMessage = "Untrusted certificate rejected (\(host))"
            }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        if isApproved(host: host, certSHA256: details.sha256, keySHA256: details.keySHA256) {
            recordSeenKey(details.keySHA256, host: host)
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        lock.lock()
        let mayPrompt = host.lowercased() == promptHost
        lock.unlock()
        guard mayPrompt else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let existingPin = lookupTrustedFingerprint(forHost: host)

        // Not yet trusted or fingerprint changed — cancel this request and prompt the user
        DispatchQueue.main.async {
            if self.pendingCertTrust?.host != host || self.pendingCertTrust?.sha256 != details.sha256 {
                self.pendingCertTrust = PendingCertificateTrust(
                    host: host,
                    sha256: details.sha256,
                    publicKeySHA256: details.keySHA256,
                    commonName: details.commonName,
                    previousSha256: existingPin
                )
            }
            self.statusMessage = existingPin != nil
                ? "WARNING: TLS certificate changed for \(host)"
                : "Verify TLS certificate for \(host)"
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
