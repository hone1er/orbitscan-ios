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
        ConnectionValidation.formatSHA256(hex)
    }
}

/// Studio wants its API token. `studio` is the identity the typed token is for; it is never sent to another one.
struct SignInRequest: Identifiable, Equatable {
    let id = UUID()
    let studio: String
    let message: String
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
    /// Active continuous-sweep identifier while a synchronized burst ring is running.
    @Published private(set) var activeContinuousSweepId: String?
    /// Live state of the dedicated non-project AutoRig kinematic calibration flow.
    @Published private(set) var rigCalibrationRun: RigCalibrationRunState?
    /// True while this iPhone is attached to the dedicated `/ws/_rig_calibration` channel.
    @Published private(set) var isOnCalibrationChannel = false
    /// True while Studio requested high-rate 100 Hz IMU streaming for arm vibration calibration.
    @Published private(set) var imuStreamActive = false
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
    /// Single-use QR pairing code staged ONLY alongside a required 64-hex Studio public key `pk`.
    private struct StagedPairCode {
        let code: String
        let expectedPublicKeySHA256: String
        let keep: Bool
    }
    private var stagedPairCode: StagedPairCode?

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
    /// Studio-initiated remote focus (`auto`, `platter`, `point`, or locked lens position).
    var onRemoteFocusChange: ((RemoteFocusCommand) -> Void)?
    /// Studio-initiated exposure target bias (EV stops).
    var onRemoteExposureBiasChange: ((Float) -> Void)?
    /// Continuous-sweep lifecycle hooks (invoked on the main thread).
    var onStartContinuousSweep: ((ContinuousSweepConfig, CaptureTarget) -> Void)?
    var onStopContinuousSweep: ((String, ContinuousSweepLifecycle.StopReason) -> Void)?
    /// Contract W3-B capture profile & per-shot 4-LED/TrueDepth metadata hooks.
    var onSetCaptureProfile: ((CaptureProfileCommand) -> Void)?
    var onCapturePhotoRequest: ((RemoteCaptureRequest, Double, CaptureTarget) -> Void)?
    /// Dedicated non-project calibration photo trigger (NEVER writes to UploadQueue or any project).
    var onRigCalibrationCapture: ((RemoteCaptureRequest, Double) -> Void)?
    /// Reports whether CoreMotion device motion is available for high-rate vibration calibration.
    var imuAvailableProvider: (() -> Bool)?
    /// Toggles high-rate CoreMotion IMU sampling on the single shared `CMMotionManager`.
    var onImuStreamControl: ((Bool, Int, ((ImuSample) -> Void)?) -> Void)?
    /// Every message Studio sends about the open project, on the main thread.
    let studioEvents = PassthroughSubject<(type: String, message: JSON), Never>()

    /// Photos saved on this iPhone that Studio has not confirmed yet.
    private(set) var uploads: UploadQueue!

    private static let trustedCertsStorageKey = "org.orbitscan.ios.trustedLocalCerts.v1"
    private static let trustedKeysStorageKey = "org.orbitscan.ios.trustedStudioKeys.v1"
    private static let addressesStorageKey = "org.orbitscan.ios.studioAddresses.v1"
    private static let connectedStudioKeyStorageKey = "org.orbitscan.ios.connectedStudioKey.v1"
    private static let autoConnectStorageKey = "org.orbitscan.ios.autoConnect.v1"

    private var _pinnedCertSHA256: String = ""
    private var syncedClockOffsetMs: Double = 0
    /// Thread-safe read of the latest NTP-style clock offset (ms) for camera-thread timestamps.
    var currentClockOffsetMs: Double {
        lock.lock()
        defer { lock.unlock() }
        return syncedClockOffsetMs
    }

    /// Server-clock-aligned Unix epoch milliseconds (`Int64`).
    func serverAlignedTimestampMs() -> Int64 {
        let nowSec = Date().timeIntervalSince1970
        return CalibrationIntrinsicsConverter.serverAlignedCaptureTimestampMs(
            localEpochSeconds: nowSec,
            clockOffsetMs: currentClockOffsetMs
        ) ?? Int64((nowSec * 1000.0).rounded())
    }

    private var sweepLifecycle = ContinuousSweepLifecycle()
    /// Dedicated session for WebSocket and lightweight API control calls.
    private var urlSession: URLSession!
    /// Separate session for heavy 48MP HEIF + LiDAR uploads so uploads never starve control/WS traffic.
    private var uploadURLSession: URLSession!
    private let instanceId: String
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
    private var lastUploadBase: String?
    private var authRevokedForUploads = false
    private var authSatisfiedStudioKey: String?
    private var forceFullProbe = true
    private var fastPathPending = false
    private var connectedStudioKey: String = ""
    private var knownAddresses: [String] = []
    private var lastTargetHost: String?
    private var lastNetworkSignature: NetworkPathSignature?
    private var connectionAttempt = 0
    private var failedAttempts = 0
    private var reconnectWork: DispatchWorkItem?
    private var heartbeat: Timer?
    private var lastMessageAt = Date.distantPast
    private var connectedAt: Date?
    /// The connection being checked because it went quiet.
    private weak var suspectTask: URLSessionWebSocketTask?
    private var consecutiveFastProjectSwitches = 0
    /// What happened to the connection lately, newest last, to find out why a scan was interrupted.
    @Published private(set) var connectionLog: [String] = UserDefaults.standard.stringArray(forKey: "orbitscan.connectionLog") ?? []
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
    private var lastSensorModeWire = "rear48MP"
    private var lastTrueDepthAvailable = false
    private var lastAeWbLocked = false
    private var lastFocusSupported = false
    private var lastExposureBiasSupported = false
    private var lastFocusLocked = false
    private var lastFocusBusy = false
    private var lastFocusSource = "auto"
    private var lastFocusPosition: Double?
    private var lastExposureBias = 0.0
    private var batteryObservers: [NSObjectProtocol] = []
    private var cameraStateWork: DispatchWorkItem?
    private let imuBuffer = ImuBatchBuffer()
    private var imuFlushTimer: Timer?
    private var imuWatchdog: DispatchWorkItem?
    private var imuStreamRunId = ""
    private let lock = NSLock()

    override init() {
        // Ephemeral per-launch ID so backup restores never give two phones the same ID.
        instanceId = UUID().uuidString.lowercased()
        super.init()
        if let stored = UserDefaults.standard.dictionary(forKey: Self.trustedCertsStorageKey) as? [String: String] {
            trustedLocalCerts = stored
        }
        // Strictly ephemeral sessions so auth cookies and cached responses never persist to disk.
        let controlConfig = URLSessionConfiguration.ephemeral
        controlConfig.httpCookieAcceptPolicy = .always
        controlConfig.httpShouldSetCookies = true
        controlConfig.httpMaximumConnectionsPerHost = 4
        controlConfig.timeoutIntervalForRequest = 15
        urlSession = URLSession(configuration: controlConfig, delegate: self, delegateQueue: nil)

        let uploadConfig = URLSessionConfiguration.ephemeral
        uploadConfig.httpCookieAcceptPolicy = .always
        uploadConfig.httpShouldSetCookies = true
        uploadConfig.httpCookieStorage = controlConfig.httpCookieStorage
        uploadConfig.httpMaximumConnectionsPerHost = UploadQueue.sweepMaxConcurrent
        uploadConfig.timeoutIntervalForRequest = 30
        uploadConfig.timeoutIntervalForResource = 180
        uploadURLSession = URLSession(configuration: uploadConfig, delegate: self, delegateQueue: nil)

        trustedKeys = UserDefaults.standard.dictionary(forKey: Self.trustedKeysStorageKey) as? [String: String] ?? [:]
        knownAddresses = UserDefaults.standard.stringArray(forKey: Self.addressesStorageKey) ?? []
        connectedStudioKey = UserDefaults.standard.string(forKey: Self.connectedStudioKeyStorageKey) ?? ""

        uploads = UploadQueue(directory: UploadQueue.defaultDirectory(), urlSession: uploadURLSession)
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
            guard let self, self.studioReady || self.isConnected else { return }
            self.authSatisfiedStudioKey = nil
            self.authRevokedForUploads = true
            self.forceFullProbe = true
            self.connectionLost(preserveStudioReady: false)
        }

        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let signature = NetworkPathSignature(path: path)
            let changed = NetworkPathSignature.hasMeaningfulChange(from: self.lastNetworkSignature, to: signature)
            self.lastNetworkSignature = signature
            guard changed else { return }
            self.networkChanged()
        }
        pathMonitor.start(queue: .main)
        UIDevice.current.isBatteryMonitoringEnabled = true
        let nc = NotificationCenter.default
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.isConnected else { return }
                self.sendStatus(resolution: self.lastReportedResolution)
            }
            batteryObservers.append(token)
        }
    }

    deinit {
        for token in batteryObservers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func currentBatteryFields() -> [String: Any] {
        var fields: [String: Any] = [:]
        if let pct = BatteryTelemetryFormatter.normalizedPercent(level: UIDevice.current.batteryLevel) {
            fields["battery_pct"] = pct
        }
        let rawState: String
        switch UIDevice.current.batteryState {
        case .charging: rawState = "charging"
        case .full: rawState = "full"
        case .unplugged: rawState = "unplugged"
        default: rawState = ""
        }
        if let wire = BatteryTelemetryFormatter.wireState(rawState: rawState) {
            fields["battery_state"] = wire
        }
        return fields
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
        let formattedHost = ConnectionValidation.formatHostForURL(host)
        let portPart = comps.port.map { ":\($0)" } ?? ""
        return "https://\(formattedHost)\(portPart)"
    }

    /// Percent-encode a single session path segment while rejecting traversal/slashes.
    static func encodedSessionPathSegment(_ raw: String) -> String? {
        ConnectionValidation.encodedSessionPathSegment(raw)
    }

    // MARK: - Certificate Trust Management (TOFU & QR Public-Key Pinning for local LAN Studio servers)

    /// Pre-trust a Studio public key (`pk`) scanned from Studio's QR code for the given local LAN hosts,
    /// so no second TOFU certificate modal appears and pairing survives USB-C/Wi-Fi certificate reissues.
    func trustPublicKeyFromQR(_ rawPK: String, hosts: [String]) {
        guard case .valid(let normalizedPK) = ConnectionValidation.validateCertPin(rawPK) else { return }
        lock.lock()
        for rawHost in hosts {
            let cleanHost = Self.normalizedHost(rawHost)
            guard !cleanHost.isEmpty, Self.isLocalLANHost(cleanHost) else { continue }
            if trustedKeys[cleanHost] != normalizedPK {
                trustedLocalCerts.removeValue(forKey: cleanHost)
                seenKeys.removeValue(forKey: cleanHost)
            }
            trustedKeys[cleanHost] = normalizedPK
        }
        let keysSnapshot = trustedKeys
        let certsSnapshot = trustedLocalCerts
        lock.unlock()

        UserDefaults.standard.set(keysSnapshot, forKey: Self.trustedKeysStorageKey)
        UserDefaults.standard.set(certsSnapshot, forKey: Self.trustedCertsStorageKey)
        pendingCertTrust = nil
    }

    /// True if this Studio public key is already trusted by the user.
    func isTrustedStudioKey(_ rawPK: String) -> Bool {
        guard case .valid(let normalizedPK) = ConnectionValidation.validateCertPin(rawPK) else { return false }
        lock.lock()
        defer { lock.unlock() }
        return trustedKeys.values.contains(normalizedPK)
    }

    /// Merge validated QR primary and alternate addresses into `knownAddresses` immediately.
    func mergeKnownAddressesFromQR(primary: String, alternates: [String], publicKeySHA256: String?) {
        let qrBases = KnownAddressesPolicy.merge([[primary], alternates])
        guard !qrBases.isEmpty else { return }
        if let pk = publicKeySHA256, !connectedStudioKey.isEmpty, pk != connectedStudioKey {
            // Switching to a different Studio via QR: start fresh with this Studio's addresses.
            setKnownAddresses(qrBases)
        } else {
            setKnownAddresses(KnownAddressesPolicy.merge([qrBases, knownAddresses]))
        }
    }

    /// If a Bonjour-discovered server advertises a public key matching an already-trusted Studio,
    /// merge its URL into `knownAddresses` without bypassing TLS verification.
    func mergeDiscoveredServersIfTrusted(_ servers: [DiscoveredStudioServer]) {
        let activeKey = connectedStudioKey.isEmpty ? studioKey(host: currentStudioHost) : connectedStudioKey
        var additions: [String] = []
        for server in servers {
            guard let pk = server.publicKeySHA256, isTrustedStudioKey(pk) else { continue }
            if !activeKey.isEmpty && pk != activeKey { continue }
            if let valid = ConnectionValidation.validatedLocalHTTPSBaseURL(server.urlString) {
                additions.append(valid)
            }
            if let localHost = server.localHostname,
               let localURL = ConnectionValidation.validatedLocalHTTPSBaseURL("https://\(localHost):\(server.port)") {
                additions.append(localURL)
            }
        }
        guard !additions.isEmpty else { return }
        let merged = KnownAddressesPolicy.merge([knownAddresses, additions])
        if merged != knownAddresses {
            setKnownAddresses(merged)
        }
    }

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
        if let key, connectedStudioKey == key {
            setConnectedStudioKey("")
        }
        if let key, authSatisfiedStudioKey == key {
            authSatisfiedStudioKey = nil
        }
        stagedPairCode = nil
        authRevokedForUploads = true
        lastUploadBase = nil
        forceFullProbe = true
        if wantsConnection, hosts.contains(currentStudioHost) {
            disconnect()
            statusMessage = "Studio is no longer trusted. Disconnected."
        }
        uploads.resume(restart: true)
        resetSessionsAndCookies()
    }

    private func resetSessionsAndCookies() {
        if let storage = urlSession.configuration.httpCookieStorage {
            for cookie in storage.cookies ?? [] {
                storage.deleteCookie(cookie)
            }
        }
        urlSession.reset {}
        uploadURLSession.reset {}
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

    /// The Studio key seen during an accepted TLS handshake in this app session (never falls back to unverified config).
    private func seenKey(host: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        return seenKeys[host.lowercased()] ?? ""
    }

    /// The Studio key for an address: from this run's connection, else the one the user approved earlier.
    func trustedPublicKey(forHost host: String) -> String? {
        let name = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return trustedKeys[name]
    }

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

    private func takeFatalTLSError() -> String? {
        lock.lock()
        defer { lock.unlock() }
        defer { fatalTLSError = nil }
        return fatalTLSError?.message
    }

    // MARK: - Auth

    /// The user typed a token next to the address. It waits until that Studio has shown its certificate.
    func stageManualToken(_ rawToken: String, forBaseURL urlString: String, keep: Bool) {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, let host = Self.normalizedHost(ofURL: urlString) else { return }
        pendingToken = (token, host, keep)
    }

    /// Stage a single-use QR pairing code ONLY alongside a validated 64-hex Studio public key `pk`.
    /// It is redeemed strictly after TLS verifies the server's leaf public key equals `pk`.
    func stagePairCode(_ rawCode: String, expectedPublicKeySHA256 rawPK: String, keep: Bool) {
        guard let validCode = ConnectionValidation.validatePairCode(rawCode),
              case .valid(let normalizedPK) = ConnectionValidation.validateCertPin(rawPK) else {
            stagedPairCode = nil
            return
        }
        stagedPairCode = StagedPairCode(code: validCode, expectedPublicKeySHA256: normalizedPK, keep: keep)
        authSatisfiedStudioKey = nil
        forceFullProbe = true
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
        if authSatisfiedStudioKey == studio { authSatisfiedStudioKey = nil }
        stagedPairCode = nil
        authRevokedForUploads = true
        lastUploadBase = nil
        forceFullProbe = true
        savedTokenRevision += 1
        guard wantsConnection, studioIdentity(host: currentStudioHost) == studio else {
            uploads.resume(restart: true)
            return
        }
        let neededToken = authRequired
        disconnect()
        // The sign-in cookie would let this iPhone back in without the token.
        resetSessionsAndCookies()
        uploads.resume(restart: true)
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
        request.timeoutInterval = LinkPolicy.probeTimeout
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
            stagedPairCode = nil
            if tokenStudio == studio {
                (apiToken, tokenStudio, keepToken) = ("", "", false)
            }
            completion(.ok)
            return
        }
        // Single-use QR pairing code exchange: ONLY after TLS handshake verified leaf public key == expectedPK.
        if let staged = stagedPairCode {
            stagedPairCode = nil
            let verifiedKey = seenKey(host: host)
            guard !verifiedKey.isEmpty, verifiedKey == staged.expectedPublicKeySHA256 else {
                completion(.denied("Studio public key did not match the scanned QR code. Pairing cancelled."))
                return
            }
            redeemPairCode(staged, base: base, studio: studio, completion: completion)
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

    /// Redeem a single-use QR pairing code for a per-device token after TLS verified Studio's public key.
    private func redeemPairCode(
        _ staged: StagedPairCode,
        base: String,
        studio: String,
        completion: @escaping (AuthResult) -> Void
    ) {
        guard let url = URL(string: "\(base)/api/auth/pair-exchange") else {
            completion(.denied("Invalid pairing URL"))
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "code": staged.code,
            "device_name": UIDevice.current.name,
        ])
        urlSession.dataTask(with: request) { [weak self] data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            switch status {
            case 200:
                let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let rawDeviceToken = (obj?["device_token"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let okFlag = (obj?["ok"] as? Bool) ?? true
                guard okFlag, !rawDeviceToken.isEmpty else {
                    completion(.needsToken(SignInRequest(
                        studio: studio,
                        message: "Pairing code expired — re-scan Studio's QR code or enter API token"
                    )))
                    return
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.apiToken = rawDeviceToken
                    self.tokenStudio = studio
                    self.keepToken = staged.keep
                    if staged.keep {
                        TokenStore.save(rawDeviceToken, studio: studio)
                    } else {
                        TokenStore.delete(studio: studio)
                    }
                    self.savedTokenRevision += 1
                    completion(.ok)
                }
            case 400, 401, 403, 410:
                completion(.needsToken(SignInRequest(
                    studio: studio,
                    message: "Pairing code expired — re-scan Studio's QR code or enter API token"
                )))
            case 429:
                completion(.denied("Too many pairing attempts. Wait a minute and try again."))
            case 404:
                // Older Studio without /api/auth/pair-exchange: fall back to standard token sign-in.
                completion(.needsToken(SignInRequest(
                    studio: studio,
                    message: "This Studio is protected by an API token."
                )))
            default:
                completion(.unreachable("Pairing error: \(error?.localizedDescription ?? "Studio had a problem")"))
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
        let host = Self.normalizedHost(ofURL: base) ?? ""
        let targetKey = studioKey(host: host)
        let preserved = KnownAddressesPolicy.addressesForConnect(
            targetBase: base,
            targetKey: targetKey,
            connectedStudioKey: connectedStudioKey,
            existingAddresses: knownAddresses
        )
        if preserved != knownAddresses {
            setKnownAddresses(preserved)
        }
        if let staged = pendingToken, staged.host != host { pendingToken = nil }
        if let staged = stagedPairCode, targetKey != staged.expectedPublicKeySHA256 {
            stagedPairCode = nil
        }
        if host != lastTargetHost && (targetKey.isEmpty || targetKey != connectedStudioKey) {
            authRequired = false
        }
        lastTargetHost = host
        forceFullProbe = true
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
        stagedPairCode = nil
        authSatisfiedStudioKey = nil
        lastUploadBase = nil
        forceFullProbe = true
        authRequired = false
        studioReady = false
        needsProject = false
        statusMessage = "Disconnected"
    }

    /// The app came back on screen. iOS closes connections while an app is suspended.
    func appBecameActive() {
        endBackgroundTask()
        guard wantsConnection else { return }
        noteConnection("App back on screen")
        if isConnected {
            verifyConnection()
        } else {
            failedAttempts = 0
            startAttempt()
        }
    }

    /// Ask iOS for a little more time to finish sending. Anything left is sent when the app is next opened.
    func appEnteredBackground() {
        stopImuStream()
        stopContinuousSweep(reason: .backgrounded)
        if wantsConnection { noteConnection("App left the screen or iPhone locked") }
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
        noteConnection("iPhone's network changed")
        if isConnected {
            verifyConnection()
        } else if failedAttempts > 0 {
            startAttempt()
        }
    }

    /// Check a connection that may have died silently, e.g. because the USB-C cable was unplugged.
    /// It is replaced only when Studio can be reached again, so a short Wi-Fi stall does not end it.
    private func verifyConnection() {
        guard let task = wsTask, isConnected, suspectTask !== task else { return }
        suspectTask = task
        let askedAt = Date()
        sendPing()
        sendNativePing(on: task)
        // On new connections: the ones kept open for reuse may have died together with this one.
        urlSession.flush { [weak self] in
            DispatchQueue.main.async { self?.askWhetherStudioAnswers(insteadOf: task, since: askedAt) }
        }
    }

    private func askWhetherStudioAnswers(insteadOf task: URLSessionWebSocketTask, since askedAt: Date) {
        guard suspectTask === task else { return }
        let bases = Set([activeBase, validatedHTTPSBaseURL()].compactMap { $0 } + knownAddresses)
        var remaining = bases.count
        var answered = false
        for base in bases {
            probe(base: base) { [weak self] needsAuth, _ in
                DispatchQueue.main.async {
                    guard let self, self.suspectTask === task, !answered else { return }
                    remaining -= 1
                    guard needsAuth != nil else {
                        // Nothing answers. The heartbeat asks again.
                        if remaining == 0 { self.suspectTask = nil }
                        return
                    }
                    answered = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + LinkPolicy.answerGrace) { [weak self] in
                        guard let self, self.suspectTask === task else { return }
                        self.suspectTask = nil
                        guard self.wsTask === task, self.isConnected, self.lastMessageAt < askedAt else { return }
                        self.noteConnection("Connection was dead, Studio still answers")
                        self.connectionLost(preserveStudioReady: true)
                    }
                }
            }
        }
    }

    private func noteConnection(_ event: String) {
        let line = "\(Date().formatted(.dateTime.month().day().hour().minute().second())) \(event)"
        connectionLog = Array((connectionLog + [line]).suffix(40))
        UserDefaults.standard.set(connectionLog, forKey: "orbitscan.connectionLog")
    }

    private func closeSocket() {
        stopImuStream()
        stopContinuousSweep(reason: .disconnected)
        connectionAttempt += 1
        reconnectWork?.cancel()
        heartbeat?.invalidate()
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        suspectTask = nil
        isConnected = false
        liveViewEnabled = false
        liveFrameInFlight = false
        fastPathPending = false
    }

    private func connectionLost(
        reason: String? = nil,
        preserveStudioReady: Bool = false,
        logEvent: String? = nil,
        isNormalProjectSwitch: Bool = false
    ) {
        if let logEvent {
            noteConnection(logEvent)
        } else if isConnected || failedAttempts == 0 {
            noteConnection("Lost\(reason.map { ": \($0)" } ?? "")")
        }
        closeSocket()
        if !preserveStudioReady {
            studioReady = false
        }
        guard wantsConnection, pendingCertTrust == nil else { return }
        let wasTooShort = connectedAt.map { LinkPolicy.wasTooShort(lasted: Date().timeIntervalSince($0)) } ?? false
        if connectedAt != nil {
            urlSession.flush {}
            uploadURLSession.flush {}
        }
        connectedAt = nil
        let plan = WebSocketCloseLog.reconnectPlan(
            isNormalProjectSwitch: isNormalProjectSwitch,
            wasTooShort: wasTooShort,
            consecutiveFastSwitches: consecutiveFastProjectSwitches,
            failedAttempts: failedAttempts
        )
        consecutiveFastProjectSwitches = plan.nextFastSwitches
        failedAttempts = plan.nextFailedAttempts
        let waiting = uploads.waitingCount
        let detail = reason.flatMap { $0.isEmpty ? nil : $0 }
        if plan.usedFastSwitch {
            statusMessage = "Switching project…"
        } else if waiting == 0 {
            statusMessage = detail.map { "Reconnecting… \($0)" } ?? "Reconnecting to Studio…"
        } else {
            let suffix = detail.map { " (\($0))" } ?? ""
            statusMessage = "Reconnecting… \(waiting) photo\(waiting == 1 ? "" : "s") safe on this iPhone\(suffix)"
        }
        let retry = DispatchWorkItem { [weak self] in self?.startAttempt() }
        reconnectWork = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + plan.delay, execute: retry)
    }

    /// Stop trying: retrying cannot help until the user changes something.
    private func stopConnecting(_ message: String) {
        noteConnection("Stopped: \(message)")
        consecutiveFastProjectSwitches = 0
        closeSocket()
        studioReady = false
        wantsConnection = false
        statusMessage = message
    }

    private func setConnectedStudioKey(_ key: String) {
        connectedStudioKey = key
        UserDefaults.standard.set(key, forKey: Self.connectedStudioKeyStorageKey)
    }

    private func resumeUploadsForActiveBase(_ base: String, forceRestart: Bool = false) {
        let switchedBase = lastUploadBase != nil && lastUploadBase != base
        let shouldRestart = forceRestart || authRevokedForUploads || switchedBase
        lastUploadBase = base
        authRevokedForUploads = false
        uploads.resume(restart: shouldRestart)
    }

    private func startAttempt() {
        closeSocket()
        guard wantsConnection, pendingCertTrust == nil, let primary = validatedHTTPSBaseURL() else { return }
        lock.lock()
        fatalTLSError = nil
        lock.unlock()
        let attempt = connectionAttempt
        var bases: [String] = []
        if let active = activeBase, !active.isEmpty, active == primary || knownAddresses.contains(active) {
            bases.append(active)
        }
        if !bases.contains(primary) {
            bases.append(primary)
        }
        for addr in knownAddresses where !bases.contains(addr) {
            bases.append(addr)
        }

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
                        self.handleProbeSuccess(base: base, needsAuth: needsAuth, attempt: attempt)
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
                            if let fatal = self.takeFatalTLSError() {
                                self.stopConnecting(fatal)
                                return
                            }
                            self.connectionLost(reason: primaryError ?? anyError, preserveStudioReady: false)
                        }
                    }
                }
            }
        }
    }

    private func handleProbeSuccess(base: String, needsAuth: Bool, attempt: Int) {
        let host = Self.normalizedHost(ofURL: base) ?? ""
        let verifiedKey = seenKey(host: host)
        var studioSwitched = false
        if !verifiedKey.isEmpty {
            if !connectedStudioKey.isEmpty && connectedStudioKey != verifiedKey {
                studioSwitched = true
                authSatisfiedStudioKey = nil
                forceFullProbe = true
            }
            let updatedAddresses = KnownAddressesPolicy.addressesAfterVerifiedConnect(
                verifiedBase: base,
                verifiedKey: verifiedKey,
                previousStudioKey: connectedStudioKey,
                existingAddresses: knownAddresses
            )
            if updatedAddresses != knownAddresses {
                setKnownAddresses(updatedAddresses)
            }
            if connectedStudioKey != verifiedKey {
                setConnectedStudioKey(verifiedKey)
            }
        }

        let studio = studioIdentity(host: host)
        let authAlreadySatisfied = !needsAuth || (authSatisfiedStudioKey == studio && !token(forHost: host).isEmpty)
        if !studioSwitched,
           !forceFullProbe,
           pendingToken == nil,
           stagedPairCode == nil,
           activeBase != nil,
           authAlreadySatisfied,
           let encodedSession = Self.encodedSessionPathSegment(sessionId) {
            // Fast-path mid-session reconnect: jump straight to WebSocket without 4-step HTTP waterfall.
            authRequired = needsAuth
            fastPathPending = true
            openSocket(base: base, session: encodedSession)
            return
        }

        openSession(base: base, needsAuth: needsAuth, attempt: attempt)
    }

    private func openSession(base: String, needsAuth: Bool, attempt: Int) {
        authRequired = needsAuth
        let host = Self.normalizedHost(ofURL: base) ?? ""
        let studio = studioIdentity(host: host)
        authenticate(base: base, needsAuth: needsAuth) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.connectionAttempt == attempt else { return }
                switch result {
                case .ok:
                    self.authSatisfiedStudioKey = studio
                    self.forceFullProbe = false
                    self.joinOpenProject(base: base, attempt: attempt)
                case .needsToken(let request):
                    self.authSatisfiedStudioKey = nil
                    self.authRevokedForUploads = true
                    self.uploads.resume(restart: true)
                    self.stopConnecting("Not signed in to Studio")
                    self.signInRequest = request
                case .denied(let message):
                    self.authSatisfiedStudioKey = nil
                    self.stopConnecting(message)
                case .unreachable(let message):
                    self.connectionLost(reason: message, preserveStudioReady: false)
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
                    self.resumeUploadsForActiveBase(base)
                    if let id = reply?["id"] as? String {
                        self.setProject(id)
                        self.checkScanThenOpenSocket(base: base, attempt: attempt)
                    } else {
                        self.waitForProject(base: base, attempt: attempt)
                    }
                case 404: // Studio from before projects: stay with the scan from the QR code
                    self.activeBase = base
                    self.studioReady = true
                    self.resumeUploadsForActiveBase(base)
                    self.checkScanThenOpenSocket(base: base, attempt: attempt)
                case 401, 403:
                    self.authSatisfiedStudioKey = nil
                    self.authRevokedForUploads = true
                    self.forceFullProbe = true
                    self.connectionLost(reason: "Studio refused session (HTTP \(status ?? 401))", preserveStudioReady: false)
                default:
                    let reason = error?.localizedDescription ?? status.map { "Studio returned HTTP \($0)" }
                    self.connectionLost(reason: reason, preserveStudioReady: false)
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
        forceFullProbe = true
        failedAttempts = 0
        startAttempt()
    }

    private func setProject(_ id: String) {
        guard id != sessionId, Self.encodedSessionPathSegment(id) != nil else { return }
        stopContinuousSweep(reason: .sessionChanged)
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
        noteConnection("Switched project")
        setProject(id)
        guard wantsConnection, sessionId == id else { return }
        failedAttempts = 0
        startAttempt()
    }

    /// Make sure the scan still exists, so a deleted one is explained instead of retried forever.
    private func checkScanThenOpenSocket(base: String, attempt: Int) {
        if isOnCalibrationChannel {
            openSocket(base: base, session: "_rig_calibration")
            return
        }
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
                    self.authSatisfiedStudioKey = nil
                    self.authRevokedForUploads = true
                    self.forceFullProbe = true
                    self.connectionLost(reason: "Studio refused session (HTTP \(status ?? 401))", preserveStudioReady: false)
                default:
                    let reason = error?.localizedDescription ?? status.map { "Studio returned HTTP \($0)" }
                    self.connectionLost(reason: reason, preserveStudioReady: false)
                }
            }
        }.resume()
    }

    private func openSocket(base: String, session: String) {
        // Strictly wss:// (never cleartext ws://)
        let devName = UIDevice.current.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "iPhone"
        let wsBase = "wss://" + base.dropFirst("https://".count)
        guard let url = URL(string: "\(wsBase)/ws/\(session)?role=single&device_name=\(devName)&instance_id=\(instanceId)") else {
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
        fastPathPending = false
        forceFullProbe = false
        isConnected = true
        studioReady = true
        needsProject = false
        failedAttempts = 0
        lastMessageAt = Date()
        connectedAt = Date()
        noteConnection("Connected")
        announcedClockSync = false
        studioSupportsLiveView = false
        studioScanName = nil
        statusMessage = "Connected · Syncing clock…"
        var helloPayload: [String: Any] = [
            "type": "hello",
            "supports_live_view": true,
            "supports_continuous_sweep": true,
            "calibration_channel_supported": true,
            "imu_available": imuAvailableProvider?() ?? false,
            "imu_source": ImuBatchBuffer.wireSource,
            "instance_id": instanceId,
        ]
        helloPayload.merge(currentBatteryFields()) { _, new in new }
        sendJSON(helloPayload)
        sendStatus(resolution: lastReportedResolution)
        runClockSyncBurst()
        if let base = activeBase {
            resumeUploadsForActiveBase(base)
        }

        let timer = Timer(timeInterval: LinkPolicy.pingInterval, repeats: true) { [weak self] _ in
            guard let self, self.isConnected, let activeTask = self.wsTask else { return }
            switch LinkPolicy.step(silentFor: Date().timeIntervalSince(self.lastMessageAt)) {
            case .lost:
                self.connectionLost(
                    reason: "Studio did not answer for \(Int(LinkPolicy.deadAfter)) s",
                    preserveStudioReady: true,
                    logEvent: "Idle timeout (Studio did not answer for \(Int(LinkPolicy.deadAfter)) s)"
                )
                return
            case .check: self.verifyConnection()
            case .fine: break
            }
            self.sendPing()
            self.sendNativePing(on: activeTask)
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer
    }

    private func sendPing() {
        sendJSON(["type": "clock_ping", "t0": Date().timeIntervalSince1970 * 1000.0])
    }

    private func sendNativePing(on task: URLSessionWebSocketTask) {
        task.sendPing { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.wsTask === task else { return }
                if error == nil {
                    self.lastMessageAt = Date()
                }
            }
        }
    }

    fileprivate func handleSocketClose(
        task: URLSessionWebSocketTask,
        closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        if closeCode.rawValue == 4000, task !== wsTask {
            // Superseded socket intentionally closed by Studio when replaced by a newer socket from this device.
            return
        }
        guard task === wsTask else { return }
        let entry = WebSocketCloseLog.describe(closeCode: closeCode.rawValue, reason: reason)
        if closeCode.rawValue == 4000 {
            stopConnecting("Disconnected: replaced by another connection. Tap Connect to reconnect.")
            return
        }
        if closeCode == .policyViolation {
            handlePolicyViolationClose(logEvent: entry.message)
            return
        }
        if fastPathPending {
            handleFastPathFallback()
            return
        }
        connectionLost(
            reason: entry.isNormalProjectSwitch ? nil : entry.message,
            preserveStudioReady: true,
            logEvent: entry.message,
            isNormalProjectSwitch: entry.isNormalProjectSwitch
        )
    }

    fileprivate func handleSocketComplete(task: URLSessionWebSocketTask, error: Error?) {
        if task.closeCode.rawValue == 4000, task !== wsTask {
            return
        }
        guard task === wsTask else { return }
        let entry = WebSocketCloseLog.describe(
            closeCode: task.closeCode.rawValue,
            reason: task.closeReason,
            fallbackError: error?.localizedDescription
        )
        if task.closeCode.rawValue == 4000 {
            stopConnecting("Disconnected: replaced by another connection. Tap Connect to reconnect.")
            return
        }
        if task.closeCode == .policyViolation {
            handlePolicyViolationClose(logEvent: entry.message)
            return
        }
        if fastPathPending {
            handleFastPathFallback()
            return
        }
        // Also when iOS cancelled it. A connection the app closed itself is no longer `wsTask`, and never gets here.
        let safeDetail = WebSocketCloseLog.sanitizedText(error?.localizedDescription, maxLen: 64) ?? entry.message
        connectionLost(
            reason: entry.isNormalProjectSwitch ? nil : safeDetail,
            preserveStudioReady: true,
            logEvent: entry.message,
            isNormalProjectSwitch: entry.isNormalProjectSwitch
        )
    }

    private func handlePolicyViolationClose(logEvent: String = "Session or sign-in rejected (1008)") {
        // Close code 1008: stale session or rejected auth — clear session and fall back to full probe/auth.
        if !sessionId.isEmpty {
            sessionId = ""
            onProjectChange?("")
        }
        authSatisfiedStudioKey = nil
        forceFullProbe = true
        fastPathPending = false
        connectionLost(reason: "Session expired or sign-in rejected", preserveStudioReady: false, logEvent: logEvent)
    }

    private func handleFastPathFallback() {
        fastPathPending = false
        forceFullProbe = true
        authSatisfiedStudioKey = nil
        failedAttempts = 0
        startAttempt()
    }

    private func setKnownAddresses(_ addresses: [String]) {
        knownAddresses = addresses
        UserDefaults.standard.set(addresses, forKey: Self.addressesStorageKey)
    }

    /// Studio told us every address it can be reached on. Keep only valid local HTTPS ones.
    private func learnAddresses(_ raw: [String]) {
        let valid = Array(raw.prefix(8))
        // Keep earlier addresses too: the USB-C one is needed again when the cable goes back in.
        let others = [validatedHTTPSBaseURL(), activeBase].compactMap { $0 }
        setKnownAddresses(KnownAddressesPolicy.merge([valid, others, knownAddresses], maxCount: 8))
    }

    // MARK: - Live View

    /// Send a small preview picture. Skipped while the previous one is still being sent, while uploads are
    /// active, or when round-trip latency is elevated so live view never starves control or upload traffic.
    func sendLiveFrame(_ jpeg: Data) {
        guard isConnected,
              liveViewEnabled,
              !liveFrameInFlight,
              !uploads.isSending,
              rttMs <= 250,
              let task = wsTask else { return }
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

    /// Tell Studio that sensor exposure finished so the turntable can advance while the 48MP file uploads.
    func sendShutterCaptured(shotId: String) {
        sendJSON(["type": "shutter_captured", "pair_id": shotId])
    }

    /// The camera is on screen, so a photo asked for by Studio can be taken.
    var cameraIsOpen = false {
        didSet {
            guard cameraIsOpen != oldValue else { return }
            if !cameraIsOpen {
                stopContinuousSweep(reason: .cameraClosed)
                // Nothing to control any more, and closing the camera turns its light off.
                cameraStateWork?.cancel()
                cameraStateWork = nil
                (lastTorchEnabled, lastTorchAvailable, lastZoomStops) = (false, false, [])
                lastFocusBusy = false
            }
            sendStatus(resolution: lastReportedResolution)
        }
    }

    func sendStatus(resolution: String) {
        lastReportedResolution = resolution
        var statusPayload: [String: Any] = [
            "type": "device_status",
            "device_name": "\(UIDevice.current.name) (Native 48MP)",
            "rtt_ms": round(rttMs * 10) / 10,
            "clock_offset_ms": round(clockOffsetMs * 10) / 10,
            "resolution": resolution,
            "ready": cameraIsOpen,
            "supports_continuous_sweep": true,
            "calibration_channel_supported": true,
            "imu_available": imuAvailableProvider?() ?? false,
            "imu_source": ImuBatchBuffer.wireSource,
            "continuous_sweep_active": activeContinuousSweepId != nil,
            "sensor_mode": lastSensorModeWire,
            "truedepth_available": lastTrueDepthAvailable,
            "ae_wb_locked": lastAeWbLocked,
            "pending_uploads": uploads.waitingCount,
            "torch_enabled": lastTorchEnabled,
            "torch_available": lastTorchAvailable,
            "zoom_factor": Self.twoDecimals(lastZoomFactor),
            "zoom_stops": lastZoomStops.map(Self.twoDecimals),
            "focus_supported": lastFocusSupported,
            "exposure_bias_supported": lastExposureBiasSupported,
            "focus_locked": lastFocusLocked,
            "focus_busy": lastFocusBusy,
            "focus_source": lastFocusSource,
            "focus_position": (lastFocusLocked && lastFocusPosition != nil)
                ? Self.twoDecimals(lastFocusPosition!) as Any
                : "auto",
            "exposure_bias": Self.twoDecimals(lastExposureBias),
        ]
        statusPayload.merge(currentBatteryFields()) { _, new in new }
        sendJSON(statusPayload)
    }

    // MARK: - High-Rate IMU Streaming (Main Thread)

    private func startImuStream(rateHz: Int, runId: String) {
        stopImuStream()
        guard isConnected, (imuAvailableProvider?() ?? false) else { return }
        imuStreamRunId = runId
        imuStreamActive = true
        imuBuffer.clear()
        onImuStreamControl?(true, rateHz) { [weak self] sample in
            self?.imuBuffer.append(sample)
        }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.isConnected, self.imuStreamActive else {
                self.stopImuStream()
                return
            }
            let batch = self.imuBuffer.drainBatch()
            guard !batch.isEmpty else { return }
            self.sendJSON(ImuBatchBuffer.makeBatchPayload(runId: self.imuStreamRunId, samples: batch))
        }
        RunLoop.main.add(timer, forMode: .common)
        imuFlushTimer = timer
        let watchdog = DispatchWorkItem { [weak self] in
            self?.stopImuStream()
        }
        imuWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + ImuBatchBuffer.watchdogTimeoutSeconds, execute: watchdog)
    }

    func stopImuStream() {
        imuWatchdog?.cancel()
        imuWatchdog = nil
        imuFlushTimer?.invalidate()
        imuFlushTimer = nil
        let wasActive = imuStreamActive
        imuStreamActive = false
        if wasActive {
            onImuStreamControl?(false, ImuStreamCommand.defaultRateHz, nil)
        }
        imuBuffer.clear()
        imuStreamRunId = ""
    }

    // MARK: - Continuous Sweep Lifecycle (Main Thread)

    private func startContinuousSweepFromRemote(_ config: ContinuousSweepConfig) {
        guard isConnected, !sessionId.isEmpty else {
            uploads.setMaxConcurrent(UploadQueue.defaultMaxConcurrent)
            return
        }
        let thermal = ProcessInfo.processInfo.thermalState
        let isThermalSafe = (thermal != .serious && thermal != .critical)
        let result = sweepLifecycle.start(config, isThermalSafe: isThermalSafe, isCameraOpen: cameraIsOpen)
        if let replaced = result.replacedSweepId {
            onStopContinuousSweep?(replaced, .replaced)
        }
        guard result.started else {
            activeContinuousSweepId = nil
            uploads.setMaxConcurrent(UploadQueue.defaultMaxConcurrent)
            let reason = (result.refusalReason ?? .cameraClosed).rawValue
            sendJSON([
                "type": "continuous_sweep_stopped",
                "sweep_id": config.sweepId,
                "reason": reason,
            ])
            sendStatus(resolution: lastReportedResolution)
            return
        }
        activeContinuousSweepId = config.sweepId
        uploads.setMaxConcurrent(UploadQueue.sweepMaxConcurrent)
        sendStatus(resolution: lastReportedResolution)
        onStartContinuousSweep?(config, captureTarget())
    }

    /// Stops any active continuous sweep, restores default upload concurrency, and triggers camera teardown.
    func stopContinuousSweep(reason: ContinuousSweepLifecycle.StopReason, matchingSweepId: String? = nil) {
        let stopped = sweepLifecycle.stop(reason: reason, matchingSweepId: matchingSweepId)
        if matchingSweepId == nil && !sweepLifecycle.isActive {
            uploads.setMaxConcurrent(UploadQueue.defaultMaxConcurrent)
        }
        guard let stopped else { return }
        activeContinuousSweepId = nil
        uploads.setMaxConcurrent(UploadQueue.defaultMaxConcurrent)
        onStopContinuousSweep?(stopped.sweepId, reason)
        if isConnected {
            sendJSON([
                "type": "continuous_sweep_stopped",
                "sweep_id": stopped.sweepId,
                "reason": reason.rawValue,
            ])
            sendStatus(resolution: lastReportedResolution)
        }
    }

    /// Called by the camera controller when a sweep finishes naturally or stops due to interruption/thermals.
    func notifyContinuousSweepEnded(sweepId: String, reason: ContinuousSweepLifecycle.StopReason) {
        let work = {
            let stopped = self.sweepLifecycle.stop(reason: reason, matchingSweepId: sweepId)
            if !self.sweepLifecycle.isActive {
                self.activeContinuousSweepId = nil
                self.uploads.setMaxConcurrent(UploadQueue.defaultMaxConcurrent)
            }
            guard let stopped else { return }
            if self.isConnected {
                self.sendJSON([
                    "type": "continuous_sweep_stopped",
                    "sweep_id": stopped.sweepId,
                    "reason": reason.rawValue,
                ])
                self.sendStatus(resolution: self.lastReportedResolution)
            }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    private static func twoDecimals(_ value: Double) -> Double { (value * 100).rounded() / 100 }

    /// Tell Studio how the light, zoom, sensor mode, TrueDepth availability, and AE/WB lock are set.
    func sendCameraState(
        resolution: String,
        torchEnabled: Bool,
        torchAvailable: Bool,
        zoomFactor: Double,
        zoomStops: [Double],
        sensorMode: String? = nil,
        trueDepthAvailable: Bool? = nil,
        aeWbLocked: Bool? = nil,
        focusSupported: Bool? = nil,
        exposureBiasSupported: Bool? = nil,
        focusLocked: Bool? = nil,
        focusBusy: Bool? = nil,
        focusSource: String? = nil,
        focusPosition: Double? = nil,
        exposureBias: Double? = nil
    ) {
        lastReportedResolution = resolution
        lastTorchEnabled = torchEnabled
        lastTorchAvailable = torchAvailable
        if zoomFactor.isFinite { lastZoomFactor = zoomFactor }
        lastZoomStops = zoomStops.filter(\.isFinite)
        if let sensorMode, !sensorMode.isEmpty { lastSensorModeWire = sensorMode }
        if let trueDepthAvailable { lastTrueDepthAvailable = trueDepthAvailable }
        if let aeWbLocked { lastAeWbLocked = aeWbLocked }
        if let focusSupported { lastFocusSupported = focusSupported }
        if let exposureBiasSupported { lastExposureBiasSupported = exposureBiasSupported }
        if let focusLocked { lastFocusLocked = focusLocked }
        if let focusBusy { lastFocusBusy = focusBusy }
        if let focusSource, !focusSource.isEmpty { lastFocusSource = focusSource }
        if let focusPosition, focusPosition.isFinite {
            lastFocusPosition = max(0.0, min(1.0, focusPosition))
        } else if focusLocked == false {
            lastFocusPosition = nil
        }
        if let exposureBias, exposureBias.isFinite { lastExposureBias = exposureBias }
        guard cameraStateWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.cameraStateWork = nil
            self.sendStatus(resolution: self.lastReportedResolution)
        }
        cameraStateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func sendFocusComplete(lensPosition: Float?, locked: Bool, source: String) {
        let work = {
            self.lastFocusLocked = locked
            self.lastFocusBusy = false
            self.lastFocusSource = source
            if locked, let lensPosition, lensPosition.isFinite {
                self.lastFocusPosition = max(0.0, min(1.0, Double(lensPosition)))
            } else if !locked {
                self.lastFocusPosition = nil
            }
            if self.isConnected {
                self.sendJSON([
                    "type": "focus_complete",
                    "focus_supported": self.lastFocusSupported,
                    "focus_locked": self.lastFocusLocked,
                    "focus_busy": false,
                    "focus_source": self.lastFocusSource,
                    "focus_position": (self.lastFocusLocked && self.lastFocusPosition != nil)
                        ? Self.twoDecimals(self.lastFocusPosition!) as Any
                        : "auto",
                ])
            }
            self.sendStatus(resolution: self.lastReportedResolution)
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// Notify Studio when a thermal-state safety abort stops TrueDepth IR or a 4-LED burst.
    func sendThermalAbortNotice(reason: String) {
        let work = {
            guard self.isConnected else { return }
            self.sendJSON([
                "type": "thermal_abort",
                "reason": reason,
                "sensor_mode": self.lastSensorModeWire,
            ])
            self.sendStatus(resolution: self.lastReportedResolution)
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    // MARK: - Dedicated Non-Project AutoRig Calibration Channel

    func connectCalibrationChannelIfNeeded() {
        guard studioReady, let base = activeBase else { return }
        guard !isOnCalibrationChannel else { return }
        isOnCalibrationChannel = true
        if sessionId.isEmpty {
            wsTask?.cancel(with: .normalClosure, reason: nil)
            wsTask = nil
            isConnected = false
            openSocket(base: base, session: "_rig_calibration")
        }
    }

    func leaveCalibrationChannelIfNeeded() {
        guard isOnCalibrationChannel else { return }
        isOnCalibrationChannel = false
        if sessionId.isEmpty {
            wsTask?.cancel(with: .normalClosure, reason: nil)
            wsTask = nil
            isConnected = false
            if wantsConnection {
                rejoin()
            }
        }
    }

    func uploadCalibrationPhoto(
        payload: CapturedPhotoPayload,
        runId: String,
        pairId: String,
        completion: @escaping (Result<[String: Any], Error>) -> Void
    ) {
        guard let base = activeBase ?? validatedHTTPSBaseURL(),
              let url = URL(string: "\(base)\(RemoteCaptureRequest.allowedCalibrationUploadPath)") else {
            completion(.failure(StudioError.notConnected))
            return
        }
        let boundary = "OrbitCal-\(UUID().uuidString)"
        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        appendField("run_id", runId)
        appendField("pair_id", pairId)
        appendField("device_name", "\(UIDevice.current.name) (Calibration)")
        if let camMeta = payload.cameraMeta { appendField("camera_meta", camMeta) }
        if let motMeta = payload.motionMeta { appendField("motion_meta", motMeta) }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(pairId).\(payload.fileExtension)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(payload.mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(payload.imageData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(&request)
        urlSession.uploadTask(with: request, from: body) { data, response, error in
            if let error {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let parsed = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            DispatchQueue.main.async {
                if (200..<300).contains(status) {
                    completion(.success(parsed))
                } else {
                    let detail = (parsed["detail"] as? String) ?? "HTTP \(status)"
                    completion(.failure(StudioError.refused(status, detail)))
                }
            }
        }.resume()
    }

    func fetchRigCalibrationStatus() async -> [String: Any]? {
        guard let data = try? await request("GET", "/api/rig/calibrate/status") else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func homeRig() async throws {
        _ = try await request("POST", "/api/rig/jog", body: ["home": true], timeout: 60)
    }

    func startRigCalibration(matPreset: String, lensZoom: Double, phoneModel: String) async throws -> [String: Any] {
        let data = try await request(
            "POST",
            "/api/rig/calibrate",
            body: [
                "mat_preset": matPreset,
                "lens_zoom": String(format: "%.2f", lensZoom),
                "phone_model": phoneModel,
            ],
            timeout: 240
        )
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func stopRigCalibration() async {
        _ = try? await request("POST", "/api/rig/calibrate/stop", body: [:], timeout: 8)
    }

    // MARK: - Uploads (48MP HEIF + LiDAR Depth + Motion Telemetry)

    /// Save a photo on this iPhone, then send it to the Mac as soon as it can be reached.
    func uploadCapture(
        payload: CapturedPhotoPayload,
        shotId: String,
        skewMs: Double,
        target: CaptureTarget,
        sweepId: String? = nil,
        ringIndex: Int? = nil,
        armDeg: Double? = nil,
        sensorMode: String? = nil,
        depthSource: String? = nil,
        ledMask: Int? = nil,
        psGroupId: String? = nil,
        exposureSeconds: Double? = nil,
        iso: Double? = nil
    ) {
        var fields = [
            "camera_role": "single",
            "pair_id": shotId,
            "device_name": "\(UIDevice.current.name) (Native)",
            "capture_skew_ms": String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), skewMs),
        ]
        if let sweepId, !sweepId.isEmpty {
            fields["sweep_id"] = sweepId
        }
        if let ringIndex {
            fields["ring_index"] = String(ringIndex)
        }
        if let armDeg, armDeg.isFinite {
            fields["arm_deg"] = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), armDeg)
        }
        let resolvedSensorMode = sensorMode ?? payload.sensorMode
        if let resolvedSensorMode, !resolvedSensorMode.isEmpty {
            fields["sensor_mode"] = resolvedSensorMode
        }
        let resolvedDepthSource = RemoteCaptureRequest.normalizeDepthSource(depthSource ?? payload.depthSource)
        if let resolvedDepthSource {
            fields["depth_source"] = resolvedDepthSource
        }
        if let resolvedLedMask = ledMask ?? payload.ledMask, (0...15).contains(resolvedLedMask) {
            fields["led_mask"] = String(resolvedLedMask)
        }
        if let resolvedPsGroupId = psGroupId ?? payload.psGroupId, ContinuousSweepConfig.isValidSweepId(resolvedPsGroupId) {
            fields["ps_group_id"] = resolvedPsGroupId
        }
        if let resolvedExp = exposureSeconds ?? payload.exposureSeconds,
           let validExp = CalibrationIntrinsicsConverter.validExposureSeconds(resolvedExp) {
            fields["exposure_s"] = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), validExp)
        }
        if let resolvedIso = iso ?? payload.iso, resolvedIso.isFinite, resolvedIso > 0 {
            fields["iso"] = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), resolvedIso)
        }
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
            guard studioReady, let base = activeBase else { return .hold("Waiting for Studio") }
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
        guard let task = wsTask,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { [weak self] error in
            guard let error else { return }
            if (error as? URLError)?.code == .cancelled { return }
            let nsErr = error as NSError
            if nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(ECANCELED) { return }
            DispatchQueue.main.async {
                guard let self, self.wsTask === task else { return }
                self.connectionLost(preserveStudioReady: true)
            }
        }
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
            case .failure(let error):
                DispatchQueue.main.async {
                    self.handleSocketComplete(task: task, error: error)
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
            DispatchQueue.main.async {
                guard !self.isOnCalibrationChannel else { return }
                self.projectOpened(id, name: msg["session_name"] as? String)
            }
        } else if type == "rig_calibration_update", let runDict = msg["calibration_run"] as? [String: Any] {
            let parsed = RigCalibrationRunState.parse(runDict)
            DispatchQueue.main.async {
                self.rigCalibrationRun = parsed
            }
        } else if type == "set_live_view", let enabled = msg["enabled"] as? Bool {
            DispatchQueue.main.async {
                self.liveViewEnabled = enabled && self.isConnected
            }
        } else if type == "set_capture_profile" {
            if let cmd = CaptureProfileCommand.parse(wsPayload: msg) {
                DispatchQueue.main.async {
                    self.onSetCaptureProfile?(cmd)
                }
            }
        } else if type == "capture_photo" {
            if let req = RemoteCaptureRequest.parse(wsPayload: msg) {
                if req.isRigCalibration {
                    let skewBlock: (Double) -> Void = { [weak self] skew in
                        DispatchQueue.main.async {
                            self?.onRigCalibrationCapture?(req, skew)
                        }
                    }
                    if let fireAtServerMs = req.fireAtServerMs {
                        let targetLocalMs = fireAtServerMs - currentClockOffsetMs
                        let delaySec = max(0.0, (targetLocalMs - Date().timeIntervalSince1970 * 1000.0) / 1000.0)
                        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delaySec) { [weak self] in
                            guard let self else { return }
                            let actualServerMs = Date().timeIntervalSince1970 * 1000.0 + self.currentClockOffsetMs
                            skewBlock(actualServerMs - fireAtServerMs)
                        }
                    } else {
                        skewBlock(0.0)
                    }
                    return
                }
                let target = DispatchQueue.main.sync { self.captureTarget() }
                if let fireAtServerMs = req.fireAtServerMs {
                    let targetLocalMs = fireAtServerMs - currentClockOffsetMs
                    let delaySec = max(0.0, (targetLocalMs - Date().timeIntervalSince1970 * 1000.0) / 1000.0)
                    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delaySec) { [weak self] in
                        guard let self = self else { return }
                        let actualServerMs = Date().timeIntervalSince1970 * 1000.0 + self.currentClockOffsetMs
                        self.onCapturePhotoRequest?(req, actualServerMs - fireAtServerMs, target)
                    }
                } else {
                    DispatchQueue.main.async {
                        self.onCapturePhotoRequest?(req, 0.0, target)
                    }
                }
            }
        } else if type == "fire_shutter",
                  let shotId = msg["pair_id"] as? String,
                  let fireAtServerMs = msg["fire_at_server_ms"] as? Double {
            // Remember which scan this shot is for before waiting for the shutter moment.
            let target = DispatchQueue.main.sync { self.captureTarget() }
            let remoteReq = RemoteCaptureRequest.parse(wsPayload: msg)
            let targetLocalMs = fireAtServerMs - currentClockOffsetMs
            let delaySec = max(0.0, (targetLocalMs - Date().timeIntervalSince1970 * 1000.0) / 1000.0)
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delaySec) { [weak self] in
                guard let self = self else { return }
                let actualServerMs = Date().timeIntervalSince1970 * 1000.0 + self.currentClockOffsetMs
                let skew = actualServerMs - fireAtServerMs
                if let remoteReq,
                   (remoteReq.ledMask != nil || remoteReq.psGroupId != nil || remoteReq.lockAeWb != nil || remoteReq.depthSource != nil),
                   let handler = self.onCapturePhotoRequest {
                    handler(remoteReq, skew, target)
                } else {
                    self.onScheduledShutter?(shotId, skew, target)
                }
            }
        } else if type == "start_continuous_sweep" {
            if let config = ContinuousSweepConfig.parse(wsPayload: msg) {
                DispatchQueue.main.async {
                    self.startContinuousSweepFromRemote(config)
                }
            }
        } else if type == "stop_continuous_sweep" {
            let sweepId = msg["sweep_id"] as? String
            DispatchQueue.main.async {
                self.stopContinuousSweep(reason: .remoteStop, matchingSweepId: sweepId)
            }
        } else if type == "imu_stream_control",
                  let cmd = ImuStreamCommand.parse(wsPayload: msg) {
            DispatchQueue.main.async {
                if cmd.enabled {
                    self.startImuStream(rateHz: cmd.rateHz, runId: cmd.runId)
                } else {
                    self.stopImuStream()
                }
            }
        } else if type == "set_torch", let enabled = msg["enabled"] as? Bool {
            DispatchQueue.main.async {
                self.onRemoteTorchChange?(enabled)
            }
        } else if type == "set_zoom", let zoom = msg["zoom"] as? Double, zoom.isFinite, zoom >= 0.25, zoom <= 20 {
            DispatchQueue.main.async {
                self.onRemoteZoomChange?(zoom)
            }
        } else if type == "set_focus", let cmd = RemoteFocusCommand.parse(wsPayload: msg) {
            DispatchQueue.main.async {
                self.onRemoteFocusChange?(cmd)
            }
        } else if type == "set_exposure_bias",
                  let rawEv = msg["ev_bias"], !(rawEv is Bool),
                  let ev = (rawEv as? NSNumber)?.doubleValue, ev.isFinite, ev >= -2.0, ev <= 2.0 {
            DispatchQueue.main.async {
                self.onRemoteExposureBiasChange?(Float(ev))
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
        let computedOffset = best.map(\.offset).reduce(0, +) / Double(best.count)
        clockOffsetMs = computedOffset
        lock.lock()
        syncedClockOffsetMs = computedOffset
        lock.unlock()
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
        ConnectionValidation.isLocalLANHost(host)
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

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        DispatchQueue.main.async {
            self.handleSocketClose(task: webSocketTask, closeCode: closeCode, reason: reason)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let wsTask = task as? URLSessionWebSocketTask else { return }
        DispatchQueue.main.async {
            self.handleSocketComplete(task: wsTask, error: error)
        }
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
