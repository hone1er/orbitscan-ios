// SPDX-License-Identifier: MPL-2.0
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
    @Published var isConnected = false
    @Published var isAuthenticating = false
    @Published var authRequired = false
    @Published var rttMs: Double = 0
    @Published var clockOffsetMs: Double = 0
    @Published var shotsUploaded = 0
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

    var onScheduledShutter: ((String, Double) -> Void)?
    var onRemoteTorchChange: ((Bool) -> Void)?

    private static let trustedCertsStorageKey = "org.orbitscan.ios.trustedLocalCerts.v1"

    private var _pinnedCertSHA256: String = ""
    private var urlSession: URLSession!
    private var wsTask: URLSessionWebSocketTask?
    private var syncSamples: [(rtt: Double, offset: Double)] = []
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
        let snapshot = trustedLocalCerts
        lock.unlock()

        UserDefaults.standard.set(snapshot, forKey: Self.trustedCertsStorageKey)
        pendingCertTrust = nil
        statusMessage = "Trusted \(pending.host) · Reconnecting…"

        let retry = retryActionAfterTrust
        retryActionAfterTrust = nil
        retry?()
    }

    func rejectPendingCertificate() {
        pendingCertTrust = nil
        retryActionAfterTrust = nil
        statusMessage = "Certificate rejected"
    }

    func revokeTrustedCertificate(forHost host: String) {
        lock.lock()
        trustedLocalCerts.removeValue(forKey: host.lowercased())
        let snapshot = trustedLocalCerts
        lock.unlock()
        UserDefaults.standard.set(snapshot, forKey: Self.trustedCertsStorageKey)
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

    private func authenticateIfNeeded(base: String, completion: @escaping (Bool, String?) -> Void) {
        guard base.lowercased().hasPrefix("https://"),
              let configURL = URL(string: "\(base)/api/config/public") else {
            completion(false, "HTTPS Studio URL required")
            return
        }
        DispatchQueue.main.async {
            self.isAuthenticating = true
        }

        urlSession.dataTask(with: configURL) { [weak self] data, _, err in
            guard let self = self else { return }
            if let err = err {
                DispatchQueue.main.async { self.isAuthenticating = false }
                completion(false, "Studio unreachable: \(err.localizedDescription)")
                return
            }

            var needsAuth = false
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let reqAuth = obj["auth_required"] as? Bool {
                needsAuth = reqAuth
            }
            DispatchQueue.main.async {
                self.authRequired = needsAuth
            }

            let trimmedToken = self.apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !needsAuth && trimmedToken.isEmpty {
                DispatchQueue.main.async { self.isAuthenticating = false }
                completion(true, nil)
                return
            }

            if needsAuth && trimmedToken.isEmpty {
                DispatchQueue.main.async { self.isAuthenticating = false }
                completion(false, "Enter Studio API Token")
                return
            }

            guard let authURL = URL(string: "\(base)/api/auth/session") else {
                DispatchQueue.main.async { self.isAuthenticating = false }
                completion(false, "Invalid auth URL")
                return
            }

            var authReq = URLRequest(url: authURL)
            authReq.httpMethod = "POST"
            authReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            authReq.httpBody = try? JSONSerialization.data(withJSONObject: ["token": trimmedToken])

            self.urlSession.dataTask(with: authReq) { _, authResp, authErr in
                DispatchQueue.main.async { self.isAuthenticating = false }
                if let authErr = authErr {
                    completion(false, "Auth error: \(authErr.localizedDescription)")
                    return
                }
                if let http = authResp as? HTTPURLResponse, http.statusCode == 200 {
                    completion(true, nil)
                } else {
                    completion(false, "Invalid API Token (401)")
                }
            }.resume()
        }.resume()
    }

    // MARK: - WebSocket Hub Sync

    func connectToHub(resolution: String? = nil) {
        if let res = resolution {
            lastReportedResolution = res
        }
        guard let base = validatedHTTPSBaseURL() else {
            DispatchQueue.main.async {
                self.statusMessage = "HTTPS Studio URL required (https://…)"
            }
            return
        }
        guard let encodedSession = Self.encodedSessionPathSegment(sessionId) else {
            DispatchQueue.main.async {
                self.statusMessage = "Select or enter a valid Session ID"
            }
            return
        }

        retryActionAfterTrust = { [weak self] in
            self?.connectToHub(resolution: self?.lastReportedResolution)
        }

        disconnect(updateStatus: false)
        DispatchQueue.main.async {
            self.statusMessage = "Connecting to Studio…"
        }

        authenticateIfNeeded(base: base) { [weak self] authOk, authErr in
            guard let self = self else { return }
            guard authOk else {
                DispatchQueue.main.async {
                    self.isConnected = false
                    if self.pendingCertTrust == nil {
                        self.statusMessage = authErr ?? "Auth failed"
                    }
                }
                return
            }

            // Strictly wss:// (never cleartext ws://)
            let wsBase = "wss://" + base.dropFirst("https://".count)
            let devName = UIDevice.current.name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "iPhone"
            guard let url = URL(string: "\(wsBase)/ws/\(encodedSession)?role=single&device_name=\(devName)") else {
                DispatchQueue.main.async { self.statusMessage = "Invalid WebSocket URL" }
                return
            }

            var request = URLRequest(url: url)
            self.applyAuthHeader(&request)
            self.wsTask = self.urlSession.webSocketTask(with: request)
            self.wsTask?.resume()

            DispatchQueue.main.async {
                self.isConnected = true
                self.statusMessage = "Connected · Syncing clock…"
            }

            self.receiveLoop()
            self.runClockSyncBurst()
            self.sendStatus(resolution: self.lastReportedResolution)
        }
    }

    func disconnect(updateStatus: Bool = true) {
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        if updateStatus {
            DispatchQueue.main.async {
                self.isConnected = false
                self.statusMessage = "Disconnected"
            }
        }
    }

    func runClockSyncBurst() {
        syncSamples.removeAll()
        for i in 0..<8 {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(i * 80)) { [weak self] in
                let nowMs = Date().timeIntervalSince1970 * 1000.0
                self?.sendJSON(["type": "clock_ping", "t0": nowMs])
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
        ])
    }

    // MARK: - Uploads (48MP HEIF + LiDAR Depth + Motion Telemetry)

    func uploadCapture(
        payload: CapturedPhotoPayload,
        shotId: String,
        skewMs: Double
    ) {
        uploadCapture(
            imageData: payload.imageData,
            fileExtension: payload.fileExtension,
            mimeType: payload.mimeType,
            depthBin: payload.depthBin,
            depthMeta: payload.depthMeta,
            motionMeta: payload.motionMeta,
            cameraMeta: payload.cameraMeta,
            shotId: shotId,
            skewMs: skewMs
        )
    }

    func uploadCapture(
        imageData: Data,
        fileExtension: String = "heic",
        mimeType: String = "image/heic",
        depthBin: Data?,
        depthMeta: String?,
        motionMeta: String? = nil,
        cameraMeta: String? = nil,
        shotId: String,
        skewMs: Double
    ) {
        guard let base = validatedHTTPSBaseURL(),
              let encodedSession = Self.encodedSessionPathSegment(sessionId),
              let url = URL(string: "\(base)/api/sessions/\(encodedSession)/upload") else {
            DispatchQueue.main.async {
                self.statusMessage = "Upload blocked: valid HTTPS URL & Session ID required"
            }
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        applyAuthHeader(&req)

        let boundary = "OrbitScan-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        func appendFile(_ name: String, filename: String, mime: String, data: Data) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: \(mime)\r\n\r\n".data(using: .utf8)!)
            body.append(data)
            body.append("\r\n".data(using: .utf8)!)
        }

        appendField("camera_role", "single")
        appendField("pair_id", shotId)
        appendField("device_name", "\(UIDevice.current.name) (Native)")
        appendField("capture_skew_ms", String(format: "%.2f", skewMs))
        if let mMeta = motionMeta {
            appendField("motion_meta", mMeta)
        }
        if let cMeta = cameraMeta {
            appendField("camera_meta", cMeta)
        }
        appendFile("file", filename: "\(shotId).\(fileExtension)", mime: mimeType, data: imageData)
        if let dBin = depthBin, let dMeta = depthMeta {
            appendField("depth_meta", dMeta)
            appendFile("depth_file", filename: "\(shotId)_depth.bin", mime: "application/octet-stream", data: dBin)
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        DispatchQueue.main.async {
            self.statusMessage = "Uploading \(shotId)…"
        }

        urlSession.dataTask(with: req) { [weak self] _, resp, err in
            guard let self = self else { return }
            DispatchQueue.main.async {
                if let err = err {
                    self.statusMessage = "Upload error: \(err.localizedDescription)"
                } else if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                    self.shotsUploaded += 1
                    self.statusMessage = "Uploaded \(shotId) (\(self.shotsUploaded) total)"
                } else if let http = resp as? HTTPURLResponse {
                    self.statusMessage = "Upload HTTP \(http.statusCode)"
                }
            }
        }.resume()
    }

    func uploadFocusBracket(images: [Data], shotId: String) {
        guard !images.isEmpty,
              let base = validatedHTTPSBaseURL(),
              let encodedSession = Self.encodedSessionPathSegment(sessionId),
              let url = URL(string: "\(base)/api/sessions/\(encodedSession)/upload-focus-bracket") else {
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        applyAuthHeader(&req)

        let boundary = "OrbitScanBracket-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        func appendFile(_ name: String, filename: String, mime: String, data: Data) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: \(mime)\r\n\r\n".data(using: .utf8)!)
            body.append(data)
            body.append("\r\n".data(using: .utf8)!)
        }

        appendField("camera_role", "single")
        appendField("pair_id", shotId)
        appendField("device_name", "\(UIDevice.current.name) (48MP Focus Stack)")
        appendField("align", "true")
        for (idx, imgData) in images.enumerated() {
            appendFile("files", filename: "\(shotId)_plane_\(idx).heic", mime: "image/heic", data: imgData)
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        DispatchQueue.main.async {
            self.statusMessage = "Stacking \(images.count)× 48MP planes on Mac…"
        }

        urlSession.dataTask(with: req) { [weak self] _, resp, err in
            guard let self = self else { return }
            DispatchQueue.main.async {
                if let err = err {
                    self.statusMessage = "Stack upload error: \(err.localizedDescription)"
                } else if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                    self.shotsUploaded += 1
                    self.statusMessage = "Focus-Stacked \(shotId) (\(self.shotsUploaded) total)"
                } else if let http = resp as? HTTPURLResponse {
                    self.statusMessage = "Stack upload HTTP \(http.statusCode)"
                }
            }
        }.resume()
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

    private func receiveLoop() {
        wsTask?.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(.string(let text)):
                self.handleMessage(text)
                self.receiveLoop()
            case .failure:
                DispatchQueue.main.async {
                    self.isConnected = false
                    if self.pendingCertTrust == nil {
                        self.statusMessage = "Disconnected"
                    }
                }
            default:
                self.receiveLoop()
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
            syncSamples.append((rtt, offset))
            if syncSamples.count >= 4 {
                let best = syncSamples.sorted { $0.rtt < $1.rtt }.prefix(4)
                let avgRtt = best.map(\.rtt).reduce(0, +) / Double(best.count)
                let avgOff = best.map(\.offset).reduce(0, +) / Double(best.count)
                DispatchQueue.main.async {
                    self.rttMs = avgRtt
                    self.clockOffsetMs = avgOff
                    self.statusMessage = String(format: "Synced · RTT %.1f ms", avgRtt)
                }
            }
        } else if type == "fire_shutter",
                  let shotId = msg["pair_id"] as? String,
                  let fireAtServerMs = msg["fire_at_server_ms"] as? Double {
            let targetLocalMs = fireAtServerMs - clockOffsetMs
            let delaySec = max(0.0, (targetLocalMs - Date().timeIntervalSince1970 * 1000.0) / 1000.0)
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delaySec) { [weak self] in
                guard let self = self else { return }
                let actualServerMs = Date().timeIntervalSince1970 * 1000.0 + self.clockOffsetMs
                self.onScheduledShutter?(shotId, actualServerMs - fireAtServerMs)
            }
        } else if type == "set_torch", let enabled = msg["enabled"] as? Bool {
            DispatchQueue.main.async {
                self.onRemoteTorchChange?(enabled)
            }
        } else if type == "frame_added", let frameCount = msg["frame_count"] as? Int {
            DispatchQueue.main.async {
                self.sessionFrameCount = frameCount
            }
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

    private static func leafCertificateDetails(trust: SecTrust) -> (sha256: String, commonName: String)? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        let der = SecCertificateCopyData(leaf) as Data
        let digest = SHA256.hash(data: der)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let summary = (SecCertificateCopySubjectSummary(leaf) as String?) ?? "OrbitScan Studio Local Certificate"
        return (hex, summary)
    }
}

extension OrbitSyncManager: URLSessionDelegate {
    /// Strict local-network TLS trust:
    /// 1. If the user configured an explicit SHA-256 leaf pin, enforce exact match.
    /// 2. If the certificate chains to a system-trusted CA, allow standard verification.
    /// 3. For self-signed certificates on verified local LAN / `.local` hosts only, check user-approved TOFU pin;
    ///    if unseen or changed, cancel and prompt the user with exact SHA-256 fingerprint(s).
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
            if let actual = leafDetails?.sha256, actual == expectedPin {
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

        let existingPin = lookupTrustedFingerprint(forHost: host)
        if let approvedPin = existingPin, approvedPin == details.sha256 {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        // Not yet trusted or fingerprint changed — cancel this request and prompt the user
        DispatchQueue.main.async {
            if self.pendingCertTrust?.host != host || self.pendingCertTrust?.sha256 != details.sha256 {
                self.pendingCertTrust = PendingCertificateTrust(
                    host: host,
                    sha256: details.sha256,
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
