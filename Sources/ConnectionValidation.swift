// SPDX-License-Identifier: MPL-2.0
import Foundation
import Network

/// Validation result for an optional SHA-256 TLS leaf certificate pin or Studio public key fingerprint.
enum CertPinValidation: Equatable {
    case empty
    case valid(String)
    case invalid(hexCount: Int)
}

/// What a scanned code turned out to be, so the scanner can say why one was refused.
enum PairingParseResult: Equatable {
    case valid(PairingPayload)
    case needsHTTPS(host: String)
    case unsupportedHost(host: String)
    case notOrbitScan
}

/// Parsed and strictly validated result from scanning an OrbitScan Studio QR code (`/api/qr` or `/api/bench-qr`).
/// Only `https://` URLs targeting a verified local LAN / `.local` host (and optional valid 64-hex SHA-256 pin/key) are accepted.
struct PairingPayload: Identifiable, Equatable {
    let id = UUID()
    let hubBaseURL: String
    let host: String
    let sessionId: String?
    let certPinSHA256: String?
    let publicKeySHA256: String?
    let alternateBaseURLs: [String]
    let pairCode: String?

    init(
        hubBaseURL: String,
        host: String,
        sessionId: String?,
        certPinSHA256: String?,
        publicKeySHA256: String? = nil,
        alternateBaseURLs: [String] = [],
        pairCode: String? = nil
    ) {
        self.hubBaseURL = hubBaseURL
        self.host = host
        self.sessionId = sessionId
        self.certPinSHA256 = certPinSHA256
        self.publicKeySHA256 = publicKeySHA256
        self.alternateBaseURLs = alternateBaseURLs
        self.pairCode = pairCode
    }

    var formattedPin: String? {
        certPinSHA256.map(ConnectionValidation.formatSHA256)
    }

    var formattedPublicKey: String? {
        publicKeySHA256.map(ConnectionValidation.formatSHA256)
    }

    var hasVerifiedPublicKey: Bool {
        publicKeySHA256 != nil
    }

    var hasPairCode: Bool {
        pairCode != nil && publicKeySHA256 != nil
    }

    static func parse(_ raw: String) -> PairingPayload? {
        guard case .valid(let payload) = parseDetailed(raw) else { return nil }
        return payload
    }

    static func parseDetailed(_ raw: String) -> PairingParseResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .notOrbitScan }

        // 1. JSON pairing payload: {"hub":"https://...","session":"...","pin":"...","pk":"...","alt":[...],"pair":"..."}
        if trimmed.hasPrefix("{") {
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawHub = (obj["hub"] as? String) ?? (obj["url"] as? String) else {
                return .notOrbitScan
            }
            let rawSession = (obj["session"] as? String) ?? (obj["session_id"] as? String)
            let rawPin = (obj["pin"] as? String) ?? (obj["sha256"] as? String)
            let rawPK = obj["pk"] as? String
            let rawPair = obj["pair"] as? String
            let rawAlts: [String]
            if let altList = obj["alt"] as? [String] {
                rawAlts = altList
            } else if let altStr = obj["alt"] as? String {
                rawAlts = altStr.split(separator: ",").map(String.init)
            } else {
                rawAlts = []
            }
            return validateAndBuild(
                rawHub: rawHub,
                rawSession: rawSession,
                rawPin: rawPin,
                rawPK: rawPK,
                rawAlts: rawAlts,
                rawPair: rawPair
            )
        }

        guard let components = URLComponents(string: trimmed) else { return .notOrbitScan }
        let scheme = (components.scheme ?? "").lowercased()
        let queryItems = components.queryItems ?? []
        let fragmentItems = parseFragmentItems(components.percentEncodedFragment)

        func param(_ names: String...) -> String? {
            for name in names {
                if let val = fragmentItems.first(where: { $0.name == name })?.value {
                    return val
                }
            }
            for name in names {
                if let val = queryItems.first(where: { $0.name == name })?.value {
                    return val
                }
            }
            return nil
        }

        let rawSession = param("session", "session_id")
        let rawPin = param("pin", "sha256")
        let rawPK = param("pk")
        let rawAlt = param("alt")
        let rawPair = param("pair")
        let rawAlts = rawAlt.map { $0.split(separator: ",").map(String.init) } ?? []

        // 2. Custom scheme: orbitscan://pair?hub=https://...&session=...&pin=...#pk=...&alt=...&pair=...
        if scheme == "orbitscan" {
            guard let rawHub = param("hub", "url") else {
                return .notOrbitScan
            }
            return validateAndBuild(
                rawHub: rawHub,
                rawSession: rawSession,
                rawPin: rawPin,
                rawPK: rawPK,
                rawAlts: rawAlts,
                rawPair: rawPair
            )
        }

        // 3. Direct OrbitScan Studio QR URL: https://<lan-host>:8443/phone?session=<id>#pk=...&alt=...&pair=...
        return validateAndBuild(
            rawHub: trimmed,
            rawSession: rawSession,
            rawPin: rawPin,
            rawPK: rawPK,
            rawAlts: rawAlts,
            rawPair: rawPair
        )
    }

    private static func parseFragmentItems(_ percentEncodedFragment: String?) -> [URLQueryItem] {
        guard let raw = percentEncodedFragment, !raw.isEmpty else { return [] }
        var comps = URLComponents()
        comps.percentEncodedQuery = raw
        return comps.queryItems ?? []
    }

    private static func validateAndBuild(
        rawHub: String,
        rawSession: String?,
        rawPin: String?,
        rawPK: String?,
        rawAlts: [String],
        rawPair: String?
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
        guard ConnectionValidation.isLocalLANHost(host) else { return .unsupportedHost(host: host) }
        guard scheme == "https" else { return .needsHTTPS(host: host) }
        guard !ConnectionValidation.isBareLinkLocalIPv6(host) else { return .notOrbitScan }

        if let port = comps.port, !(1...65535).contains(port) {
            return .notOrbitScan
        }

        // Validate optional legacy leaf certificate pin: exact 64 hex chars (SHA-256) with no stray characters
        var validatedPin: String?
        if let rawPinStr = rawPin?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPinStr.isEmpty {
            guard case .valid(let normalized) = ConnectionValidation.validateCertPin(rawPinStr) else {
                return .notOrbitScan
            }
            validatedPin = normalized
        }

        // Validate optional Studio public key SHA-256 (`pk`): exact 64 hex chars with no stray characters
        var validatedPK: String?
        if let rawPKStr = rawPK?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPKStr.isEmpty {
            guard case .valid(let normalized) = ConnectionValidation.validateCertPin(rawPKStr) else {
                return .notOrbitScan
            }
            validatedPK = normalized
        }

        var validatedSession: String?
        if let rawSess = rawSession?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSess.isEmpty {
            guard ConnectionValidation.encodedSessionPathSegment(rawSess) != nil else { return .notOrbitScan }
            validatedSession = rawSess
        }

        let formattedHost = ConnectionValidation.formatHostForURL(host)
        let portPart = comps.port.map { ":\($0)" } ?? ""
        let normalizedBase = "https://\(formattedHost)\(portPart)"
        let cleanHost = ConnectionValidation.normalizedHost(ofHubURL: normalizedBase) ?? host

        let validatedAlts = ConnectionValidation.validateAlternateBaseURLs(
            rawAlts,
            excluding: normalizedBase,
            maxCount: 4
        )

        // Security invariant: NEVER accept a single-use pairing code without a verified 64-hex `pk`.
        var validatedPair: String?
        if let rawPairStr = rawPair?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPairStr.isEmpty {
            if validatedPK != nil, let validCode = ConnectionValidation.validatePairCode(rawPairStr) {
                validatedPair = validCode
            }
        }

        return .valid(PairingPayload(
            hubBaseURL: normalizedBase,
            host: cleanHost,
            sessionId: validatedSession,
            certPinSHA256: validatedPin,
            publicKeySHA256: validatedPK,
            alternateBaseURLs: validatedAlts,
            pairCode: validatedPair
        ))
    }
}

/// Pure, comparable snapshot of the active network path used to ignore no-op `NWPathMonitor` callbacks
/// (such as cellular band/RSSI fluctuations) during a scan.
/// When to doubt a connection, when to give it up, and how soon to try again.
///
/// Silence alone does not mean it is lost: Wi-Fi can stall for many seconds and then carry on. But when Studio
/// answers a new request while the old connection stays silent, the old one is dead and is replaced at once.
enum LinkPolicy {
    static let pingInterval = 2.0
    /// At least two pings went unanswered.
    static let suspectAfter = 5.0
    /// Time for the old connection to speak up after Studio answered a new request.
    static let answerGrace = 1.5
    /// Given up even when nothing answers, so the user is told.
    static let deadAfter = 25.0
    static let probeTimeout = 3.0

    enum Step: Equatable { case fine, check, lost }

    static func step(silentFor seconds: Double) -> Step {
        if seconds > deadAfter { return .lost }
        return seconds >= suspectAfter ? .check : .fine
    }

    /// A connection that ends right away would otherwise be reopened in a tight loop.
    static func wasTooShort(lasted seconds: Double) -> Bool { seconds < 5 }

    /// Seconds before the next attempt. The first is immediate. After some minutes away from Studio, save battery.
    static func retryDelay(afterFailures failures: Int) -> Double {
        switch failures {
        case ...0: return 0
        case 1: return 0.3
        case 2..<40: return 1
        default: return 5
        }
    }
}

struct NetworkPathSignature: Equatable {
    enum Status: String, Equatable {
        case satisfied
        case unsatisfied
        case requiresConnection
        case other
    }

    let status: Status
    let interfaces: [String]
    let isExpensive: Bool
    let isConstrained: Bool

    init(status: Status, interfaces: [String], isExpensive: Bool, isConstrained: Bool) {
        self.status = status
        self.interfaces = Array(Set(interfaces)).sorted()
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }

    init(path: NWPath) {
        let mappedStatus: Status
        switch path.status {
        case .satisfied: mappedStatus = .satisfied
        case .unsatisfied: mappedStatus = .unsatisfied
        case .requiresConnection: mappedStatus = .requiresConnection
        @unknown default: mappedStatus = .other
        }
        let ifaceList = path.availableInterfaces.map { iface in
            "\(Self.interfaceTypeName(iface.type)):\(iface.name)"
        }
        self.init(
            status: mappedStatus,
            interfaces: ifaceList,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
    }

    static func hasMeaningfulChange(from previous: NetworkPathSignature?, to current: NetworkPathSignature) -> Bool {
        guard let previous else { return false }
        return previous != current
    }

    private static func interfaceTypeName(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "wifi"
        case .wiredEthernet: return "wired"
        case .cellular: return "cellular"
        case .loopback: return "loopback"
        case .other: return "other"
        @unknown default: return "unknown"
        }
    }
}

/// Parsed metadata from a Bonjour `_orbitscan._tcp` TXT record.
struct BonjourTXTMeta: Equatable {
    let host: String?
    let publicKeySHA256: String?
    let authRequired: Bool?
    let version: String?
    let proto: String?
}

/// Pure policy for preserving or replacing `knownAddresses` without losing alternate USB-C / Wi-Fi routes
/// of the same Studio or mixing routes across two different Macs.
enum KnownAddressesPolicy {
    static func merge(_ lists: [[String]], maxCount: Int = 8) -> [String] {
        var merged: [String] = []
        for list in lists {
            for raw in list {
                guard let normalized = ConnectionValidation.validatedLocalHTTPSBaseURL(raw) else { continue }
                if !merged.contains(normalized) {
                    merged.append(normalized)
                    if merged.count >= maxCount { return merged }
                }
            }
        }
        return merged
    }

    /// Decide what `knownAddresses` to keep when starting a connection to `targetBase`.
    static func addressesForConnect(
        targetBase: String,
        targetKey: String,
        connectedStudioKey: String,
        existingAddresses: [String],
        maxCount: Int = 8
    ) -> [String] {
        guard let cleanTarget = ConnectionValidation.validatedLocalHTTPSBaseURL(targetBase) else {
            return existingAddresses
        }
        if !targetKey.isEmpty, !connectedStudioKey.isEmpty {
            if targetKey == connectedStudioKey {
                return merge([[cleanTarget], existingAddresses], maxCount: maxCount)
            }
            return [cleanTarget]
        }
        if existingAddresses.contains(cleanTarget) {
            return merge([[cleanTarget], existingAddresses], maxCount: maxCount)
        }
        if !targetKey.isEmpty, connectedStudioKey.isEmpty {
            return merge([[cleanTarget], existingAddresses], maxCount: maxCount)
        }
        // Switching manually to an untrusted/unrecognized host not in knownAddresses: don't probe another Mac.
        return []
    }

    /// Decide what `knownAddresses` to keep once a TLS handshake verifies the Studio's public key.
    static func addressesAfterVerifiedConnect(
        verifiedBase: String,
        verifiedKey: String,
        previousStudioKey: String,
        existingAddresses: [String],
        maxCount: Int = 8
    ) -> [String] {
        guard let cleanBase = ConnectionValidation.validatedLocalHTTPSBaseURL(verifiedBase) else {
            return existingAddresses
        }
        if !verifiedKey.isEmpty, !previousStudioKey.isEmpty, verifiedKey != previousStudioKey {
            return [cleanBase]
        }
        return merge([[cleanBase], existingAddresses], maxCount: maxCount)
    }
}

/// Pure helpers for normalizing Studio connection inputs, guarding against pasted API tokens
/// in the TLS certificate pin field, and turning network/TLS failures into actionable messages.
enum ConnectionValidation {
    static func formatHostForURL(_ rawHost: String) -> String {
        var clean = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix("[") {
            clean.removeFirst()
        }
        while clean.hasSuffix("]") {
            clean.removeLast()
        }
        return clean.contains(":") ? "[\(clean)]" : clean
    }

    static func formatSHA256(_ hex: String) -> String {
        stride(from: 0, to: hex.count, by: 2).compactMap { idx -> String? in
            let start = hex.index(hex.startIndex, offsetBy: idx)
            let end = hex.index(start, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            return String(hex[start..<end]).uppercased()
        }.joined(separator: ":")
    }

    static func normalizeHexPin(_ raw: String) -> String {
        raw.lowercased().filter { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    static func validateCertPin(_ raw: String) -> CertPinValidation {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        let hex = normalizeHexPin(trimmed)
        let allowedCharactersOnly = trimmed.allSatisfy { ch in
            ("0"..."9").contains(ch)
                || ("a"..."f").contains(ch)
                || ("A"..."F").contains(ch)
                || ch == ":"
                || ch == "-"
                || ch.isWhitespace
        }
        guard allowedCharactersOnly, hex.count == 64 else {
            return .invalid(hexCount: hex.count)
        }
        return .valid(hex)
    }

    /// Validate an optional single-use pairing code: trimmed, 16–128 URL-safe chars `^[A-Za-z0-9_-]+$`.
    static func validatePairCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (16...128).contains(trimmed.count) else { return nil }
        let valid = trimmed.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 48 && v <= 57)     // 0-9
                || (v >= 65 && v <= 90)     // A-Z
                || (v >= 97 && v <= 122)    // a-z
                || v == 95                  // _
                || v == 45                  // -
        }
        return valid ? trimmed : nil
    }

    /// Validate and normalize a single local LAN `https://` base URL (rejecting cleartext, credentials,
    /// non-LAN hosts, invalid ports, and bare link-local IPv6).
    static func validatedLocalHTTPSBaseURL(_ raw: String) -> String? {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }
        if !candidate.contains("://"), let decoded = candidate.removingPercentEncoding {
            candidate = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let comps = URLComponents(string: candidate),
              comps.scheme?.lowercased() == "https",
              comps.user == nil,
              comps.password == nil,
              let host = comps.host,
              !host.isEmpty,
              isLocalLANHost(host),
              !isBareLinkLocalIPv6(host) else {
            return nil
        }
        if let port = comps.port, !(1...65535).contains(port) {
            return nil
        }
        let formattedHost = formatHostForURL(host)
        let portPart = comps.port.map { ":\($0)" } ?? ""
        return "https://\(formattedHost)\(portPart)"
    }

    /// Keep only valid local `https://` alternate URLs (max 4, deduplicated, no user/password).
    static func validateAlternateBaseURLs(
        _ rawURLs: [String],
        excluding primary: String? = nil,
        maxCount: Int = 4
    ) -> [String] {
        var result: [String] = []
        let primaryLower = primary?.lowercased()
        for entry in rawURLs {
            guard let normalized = validatedLocalHTTPSBaseURL(entry) else { continue }
            if let primaryLower, normalized.lowercased() == primaryLower { continue }
            if !result.contains(where: { $0.lowercased() == normalized.lowercased() }) {
                result.append(normalized)
                if result.count >= maxCount { break }
            }
        }
        return result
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

    /// Returns true when `host` is a bare link-local IPv6 literal (`fe80::/10`) WITHOUT a scope ID (`%en0`).
    /// Unscoped `fe80::` literals fail to route in `URLSession` and must be skipped during Bonjour discovery.
    static func isBareLinkLocalIPv6(_ host: String) -> Bool {
        var clean = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if clean.hasPrefix("[") && clean.hasSuffix("]") {
            clean = String(clean.dropFirst().dropLast())
        }
        guard !clean.isEmpty, !clean.contains("%") else { return false }
        guard let ipv6 = IPv6Address(clean) else { return false }
        let bytes = [UInt8](ipv6.rawValue)
        guard bytes.count == 16 else { return false }
        return bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
    }

    /// Returns true for any link-local IPv6 literal (`fe80::/10`), with or without `%scope`.
    static func isLinkLocalIPv6(_ host: String) -> Bool {
        var clean = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if clean.hasPrefix("[") && clean.hasSuffix("]") {
            clean = String(clean.dropFirst().dropLast())
        }
        if let pct = clean.firstIndex(of: "%") {
            clean = String(clean[..<pct])
        }
        guard !clean.isEmpty, let ipv6 = IPv6Address(clean) else { return false }
        let bytes = [UInt8](ipv6.rawValue)
        guard bytes.count == 16 else { return false }
        return bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
    }

    /// Choose the most reliable connectable host from Bonjour resolution + TXT `host` record:
    /// prefers IPv4 addresses or TXT `.local` hostnames, and rejects bare link-local IPv6 (`fe80::...`).
    static func choosePreferredDiscoveredHost(resolvedHost: String?, txtHost: String?) -> String? {
        func clean(_ raw: String?) -> String? {
            guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            if s.hasPrefix("[") && s.hasSuffix("]") {
                s = String(s.dropFirst().dropLast())
            }
            if let pct = s.firstIndex(of: "%") {
                s = String(s[..<pct])
            }
            s = s.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return s.isEmpty ? nil : s
        }

        let cleanedResolved = clean(resolvedHost)
        let cleanedTxt = clean(txtHost)

        // 1. Prefer resolved IPv4 directly (no extra mDNS lookup required).
        if let resolved = cleanedResolved, IPv4Address(resolved) != nil, isLocalLANHost(resolved) {
            return resolved
        }
        // 2. Otherwise prefer TXT `host` (e.g. `<mac>.local`) over IPv6 literals.
        if let txt = cleanedTxt, !isBareLinkLocalIPv6(txt), !isLinkLocalIPv6(txt), isLocalLANHost(txt) {
            return txt
        }
        // 3. Fall back to non-link-local resolved host (e.g. ULA IPv6 `fd00::` or `.local` hostname).
        if let resolved = cleanedResolved, !isBareLinkLocalIPv6(resolved), !isLinkLocalIPv6(resolved), isLocalLANHost(resolved) {
            return resolved
        }
        return nil
    }

    /// Parse and validate Bonjour `_orbitscan._tcp` TXT dictionary fields.
    static func parseBonjourTXTRecord(_ dict: [String: String]) -> BonjourTXTMeta {
        var host: String?
        if let rawHost = dict["host"]?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHost.isEmpty {
            let trimmed = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if isLocalLANHost(trimmed), !isBareLinkLocalIPv6(trimmed), !isLinkLocalIPv6(trimmed) {
                host = trimmed
            }
        }
        var pk: String?
        if let rawPK = dict["pk"], case .valid(let normalized) = validateCertPin(rawPK) {
            pk = normalized
        }
        var auth: Bool?
        if let rawAuth = dict["auth"]?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if rawAuth == "1" { auth = true }
            else if rawAuth == "0" { auth = false }
        }
        let ver = dict["ver"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let proto = dict["proto"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return BonjourTXTMeta(
            host: host,
            publicKeySHA256: pk,
            authRequired: auth,
            version: ver?.isEmpty == false ? ver : nil,
            proto: proto?.isEmpty == false ? proto : nil
        )
    }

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

    static func normalizeHubURLInput(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.contains("://") {
            return trimmed
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http:") || lower.hasPrefix("ws:") || lower.hasPrefix("wss:") {
            return trimmed
        }
        return "https://\(trimmed)"
    }

    /// Normalized lowercase host extracted from a hub URL input (after adding `https://` when omitted), or `nil`.
    static func normalizedHost(ofHubURL raw: String) -> String? {
        let normalized = normalizeHubURLInput(raw)
        guard !normalized.isEmpty,
              let host = URLComponents(string: normalized)?.host,
              !host.isEmpty else {
            return nil
        }
        var clean = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if clean.hasPrefix("[") && clean.hasSuffix("]") {
            clean = String(clean.dropFirst().dropLast())
        }
        while clean.hasSuffix(".") {
            clean = String(clean.dropLast())
        }
        return clean.isEmpty ? nil : clean
    }

    /// True when two hub URL inputs point to different Studio hosts (fail-closed if either host cannot be parsed).
    static func isDifferentHost(_ before: String, _ target: String) -> Bool {
        if let beforeHost = normalizedHost(ofHubURL: before),
           let targetHost = normalizedHost(ofHubURL: target) {
            return beforeHost != targetHost
        }
        return normalizeHubURLInput(before).lowercased() != normalizeHubURLInput(target).lowercased()
    }

    static func untrustedHostMessage(for host: String) -> String {
        var clean = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if clean.hasPrefix("[") && clean.hasSuffix("]") {
            clean = String(clean.dropFirst().dropLast())
        }
        while clean.hasSuffix(".") {
            clean = String(clean.dropLast())
        }
        if !clean.isEmpty && !clean.contains(".") && !clean.contains(":") && clean != "localhost" {
            return "Self-signed certificate rejected for “\(clean)”. Use “\(clean).local” or your Mac's local Wi-Fi IP."
        }
        return "Self-signed certificate rejected for \(host). Use your Mac's local Wi-Fi IP or .local address (or set its 64-char SHA-256 pin under Advanced)."
    }

    static func describeProbeFailure(
        host: String,
        statusCode: Int?,
        errorCode: URLError.Code?,
        localizedDescription: String?
    ) -> String {
        if let code = errorCode {
            switch code {
            case .cannotFindHost, .dnsLookupFailed:
                return "Host not found (\(host))"
            case .cannotConnectToHost:
                return "Cannot reach \(host) — check Studio is running and Local Network access is enabled"
            case .timedOut:
                return "Timed out reaching \(host)"
            case .notConnectedToInternet, .networkConnectionLost:
                return "No local Wi-Fi network connection"
            case .secureConnectionFailed,
                 .serverCertificateUntrusted,
                 .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid:
                return "TLS handshake failed for \(host)"
            case .cancelled:
                return "Connection to \(host) was rejected"
            default:
                return localizedDescription ?? "Could not reach \(host)"
            }
        }
        if let statusCode, statusCode != 200 {
            if statusCode == 400 {
                return "Studio rejected host “\(host)” (HTTP 400 — check allowed hosts or use Wi-Fi IP)"
            }
            return "Studio returned HTTP \(statusCode) at \(host)"
        }
        return "Server at \(host) is not OrbitScan Studio"
    }
}

/// Classifies WebSocket close codes and sanitized close reasons for user-visible connection history.
/// Never logs tokens, secrets, or raw HTTP headers.
enum WebSocketCloseLog {
    struct Entry: Equatable {
        let message: String
        let isNormalProjectSwitch: Bool
    }

    struct ReconnectPlan: Equatable {
        let delay: TimeInterval
        let nextFastSwitches: Int
        let nextFailedAttempts: Int
        let usedFastSwitch: Bool
    }

    private static let forbiddenMarkers: [String] = [
        "x-orbitscan-token",
        "authorization",
        "bearer ",
        "token=",
        "cookie",
        "set-cookie",
        "osd_",
        "api_key",
        "secret=",
    ]

    /// Strips CR/LF, bounds length, and rejects strings containing secret or auth-header markers.
    static func sanitizedText(_ raw: String?, maxLen: Int = 80) -> String? {
        guard let raw, maxLen > 0 else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let lower = cleaned.lowercased()
        if forbiddenMarkers.contains(where: { lower.contains($0) }) {
            return nil
        }
        return String(cleaned.prefix(maxLen))
    }

    /// Extracts a printable, bounded, secret-free close reason string from raw WebSocket close payload bytes.
    static func sanitizedReason(_ raw: Data?) -> String? {
        guard let raw, !raw.isEmpty,
              let text = String(data: raw.prefix(120), encoding: .utf8) else {
            return nil
        }
        return sanitizedText(text, maxLen: 80)
    }

    /// Caps consecutive rapid `1001` project-switch retries so a draining or restarting server
    /// cannot trigger an unbounded 0.1 s reconnect loop.
    static func reconnectPlan(
        isNormalProjectSwitch: Bool,
        wasTooShort: Bool,
        consecutiveFastSwitches: Int,
        failedAttempts: Int
    ) -> ReconnectPlan {
        if isNormalProjectSwitch {
            if !wasTooShort {
                return ReconnectPlan(delay: 0.1, nextFastSwitches: 1, nextFailedAttempts: 0, usedFastSwitch: true)
            }
            if consecutiveFastSwitches < 2 {
                return ReconnectPlan(
                    delay: 0.1,
                    nextFastSwitches: consecutiveFastSwitches + 1,
                    nextFailedAttempts: failedAttempts,
                    usedFastSwitch: true
                )
            }
            let backedOffAttempts = max(failedAttempts, 2)
            return ReconnectPlan(
                delay: LinkPolicy.retryDelay(afterFailures: backedOffAttempts),
                nextFastSwitches: consecutiveFastSwitches + 1,
                nextFailedAttempts: backedOffAttempts + 1,
                usedFastSwitch: false
            )
        }
        let effectiveFailed = wasTooShort ? max(failedAttempts, 2) : failedAttempts
        return ReconnectPlan(
            delay: LinkPolicy.retryDelay(afterFailures: effectiveFailed),
            nextFastSwitches: 0,
            nextFailedAttempts: effectiveFailed + 1,
            usedFastSwitch: false
        )
    }

    /// Maps WebSocket close codes and fallback transport errors to clear, troubleshooting-friendly history entries.
    static func describe(closeCode: Int, reason: Data?, fallbackError: String? = nil) -> Entry {
        let cleanReason = sanitizedReason(reason)
        let lowerReason = cleanReason?.lowercased() ?? ""

        switch closeCode {
        case 1001:
            if lowerReason.isEmpty
                || lowerReason.contains("project")
                || lowerReason.contains("session")
                || lowerReason.contains("switch")
                || lowerReason.contains("going away") {
                return Entry(message: "Switched project", isNormalProjectSwitch: true)
            }
            return Entry(message: "Server going away (1001 · \(cleanReason!))", isNormalProjectSwitch: false)
        case 1000:
            return Entry(
                message: cleanReason.map { "Closed normally (1000 · \($0))" } ?? "Closed normally (1000)",
                isNormalProjectSwitch: false
            )
        case 1005:
            return Entry(
                message: "Dropped without close status (1005)",
                isNormalProjectSwitch: false
            )
        case 1006:
            return Entry(
                message: cleanReason.map { "Unexpected drop (1006 · \($0))" } ?? "Unexpected drop (1006)",
                isNormalProjectSwitch: false
            )
        case 1008:
            return Entry(
                message: "Session or sign-in rejected (1008)",
                isNormalProjectSwitch: false
            )
        case 4000:
            return Entry(
                message: "Replaced by a newer connection (4000)",
                isNormalProjectSwitch: false
            )
        case 0:
            if let clipped = sanitizedText(fallbackError, maxLen: 64) {
                let lowerErr = clipped.lowercased()
                if lowerErr.contains("timed out") || lowerErr.contains("timeout") {
                    return Entry(message: "Idle or network timeout (\(clipped))", isNormalProjectSwitch: false)
                }
                if lowerErr.contains("cancel") || lowerErr.contains("suspend") || lowerErr.contains("background") {
                    return Entry(message: "Connection suspended (\(clipped))", isNormalProjectSwitch: false)
                }
                return Entry(message: "Unexpected drop (\(clipped))", isNormalProjectSwitch: false)
            }
            return Entry(message: "Unexpected drop (no close code)", isNormalProjectSwitch: false)
        default:
            if let cleanReason {
                return Entry(message: "Closed (code \(closeCode) · \(cleanReason))", isNormalProjectSwitch: false)
            }
            return Entry(message: "Closed (code \(closeCode))", isNormalProjectSwitch: false)
        }
    }
}
