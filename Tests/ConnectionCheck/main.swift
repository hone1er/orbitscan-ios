// SPDX-License-Identifier: MPL-2.0
// Checks URL normalization, strict TLS SHA-256 pin validation, and connection failure messages on macOS:
//   swiftc Sources/ConnectionValidation.swift Tests/ConnectionCheck/main.swift -o /tmp/connection-check && /tmp/connection-check
import Foundation

var failures = 0
func check(_ condition: Bool, _ label: String) {
    print("\(condition ? "ok  " : "FAIL") \(label)")
    if !condition { failures += 1 }
}

// MARK: URL normalization
check(
    ConnectionValidation.normalizeHubURLInput("studio.local:8443") == "https://studio.local:8443",
    "prepends https:// to bare mDNS host:port"
)
check(
    ConnectionValidation.normalizeHubURLInput("  172.16.0.10:8443  ") == "https://172.16.0.10:8443",
    "trims whitespace and prepends https:// to bare IP:port"
)
check(
    ConnectionValidation.normalizeHubURLInput("https://studio.local:8443") == "https://studio.local:8443",
    "keeps explicit https:// URL unchanged"
)
check(
    ConnectionValidation.normalizeHubURLInput("http://studio.local:8443") == "http://studio.local:8443",
    "never auto-upgrades explicit http:// URL to https://"
)
check(
    ConnectionValidation.normalizeHubURLInput("http:studio.local:8443") == "http:studio.local:8443",
    "keeps explicit http: prefix untouched"
)
check(
    ConnectionValidation.normalizeHubURLInput("ws://studio.local:8443") == "ws://studio.local:8443",
    "never auto-upgrades explicit ws:// URL"
)
check(
    ConnectionValidation.normalizeHubURLInput("") == "",
    "empty URL stays empty"
)
check(
    ConnectionValidation.normalizeHubURLInput("   \n ") == "",
    "whitespace-only URL becomes empty"
)

// MARK: TLS certificate pin validation
check(ConnectionValidation.validateCertPin("") == .empty, "empty pin is valid (.empty)")
check(ConnectionValidation.validateCertPin("   \n") == .empty, "whitespace-only pin is valid (.empty)")

let validLowerHex = String(repeating: "a1b2c3d4", count: 8)
check(
    ConnectionValidation.validateCertPin(validLowerHex) == .valid(validLowerHex),
    "64 lowercase hex chars validate as .valid"
)

let validColonUpper = stride(from: 0, to: validLowerHex.count, by: 2).map { idx -> String in
    let start = validLowerHex.index(validLowerHex.startIndex, offsetBy: idx)
    let end = validLowerHex.index(start, offsetBy: 2)
    return String(validLowerHex[start..<end]).uppercased()
}.joined(separator: ":")
check(
    ConnectionValidation.validateCertPin("  \(validColonUpper)  ") == .valid(validLowerHex),
    "64 uppercase colon-separated hex chars normalize and validate as .valid"
)

let pastedToken = "orb_live_secret_token_abc123"
if case .invalid = ConnectionValidation.validateCertPin(pastedToken) {
    check(true, "pasted API token is rejected as .invalid")
} else {
    check(false, "pasted API token is rejected as .invalid")
}

let shortHex = String(repeating: "ab", count: 16)
check(
    ConnectionValidation.validateCertPin(shortHex) == .invalid(hexCount: 32),
    "32 hex chars rejected with hexCount 32"
)

let sixtyFourHexPlusNonHex = validLowerHex + "z"
check(
    ConnectionValidation.validateCertPin(sixtyFourHexPlusNonHex) == .invalid(hexCount: 64),
    "64 hex chars with non-hex character rejected as .invalid"
)

let qrPrefixedPin = "pin:\(validLowerHex)"
check(
    ConnectionValidation.validateCertPin(qrPrefixedPin) == .invalid(hexCount: 64),
    "QR pin with stray non-hex prefix is rejected as .invalid"
)

let embeddedStrayCharPin = String(validLowerHex.prefix(32)) + "_" + String(validLowerHex.suffix(32))
check(
    ConnectionValidation.validateCertPin(embeddedStrayCharPin) == .invalid(hexCount: 64),
    "QR pin with embedded non-hex character is rejected as .invalid"
)

// MARK: Host comparison for token-clearing defense-in-depth
check(
    !ConnectionValidation.isDifferentHost("https://studio-mac.local:8443", "https://STUDIO-MAC.local.:8443/"),
    "same host with different casing or trailing dot is not treated as a different host"
)
check(
    !ConnectionValidation.isDifferentHost("studio-mac.local:8443", "https://studio-mac.local:8443"),
    "bare host and normalized https host match"
)
check(
    ConnectionValidation.isDifferentHost("https://studio-mac.local:8443", "https://other-mac.local:8443"),
    "switching to another mDNS host is detected as a different host"
)
check(
    ConnectionValidation.isDifferentHost("https://172.16.0.10:8443", "https://172.16.0.11:8443"),
    "switching to another LAN IP is detected as a different host"
)
check(
    ConnectionValidation.isDifferentHost("", "https://studio-mac.local:8443"),
    "empty prior host fails closed as a different host"
)

// MARK: Untrusted host messages
let bareHostMsg = ConnectionValidation.untrustedHostMessage(for: "studio-mac")
check(
    bareHostMsg.contains("studio-mac.local") && bareHostMsg.contains("Wi-Fi IP"),
    "bare hostname message suggests .local and Wi-Fi IP"
)

let overlayHostMsg = ConnectionValidation.untrustedHostMessage(for: "100.64.0.1")
check(
    overlayHostMsg.contains("Wi-Fi IP") && overlayHostMsg.contains(".local"),
    "overlay IP message suggests Wi-Fi IP and .local"
)

let publicHostMsg = ConnectionValidation.untrustedHostMessage(for: "example.com")
check(
    publicHostMsg.contains("Wi-Fi IP") && publicHostMsg.contains(".local"),
    "public host message suggests Wi-Fi IP and .local"
)

// MARK: Probe failure descriptions
check(
    ConnectionValidation.describeProbeFailure(
        host: "studio.local",
        statusCode: nil,
        errorCode: .cannotFindHost,
        localizedDescription: nil
    ) == "Host not found (studio.local)",
    "cannotFindHost reports host not found"
)
check(
    ConnectionValidation.describeProbeFailure(
        host: "172.16.0.10",
        statusCode: nil,
        errorCode: .cannotConnectToHost,
        localizedDescription: nil
    ).contains("Local Network"),
    "cannotConnectToHost mentions Local Network access"
)
check(
    ConnectionValidation.describeProbeFailure(
        host: "172.16.0.10",
        statusCode: nil,
        errorCode: .timedOut,
        localizedDescription: nil
    ) == "Timed out reaching 172.16.0.10",
    "timedOut reports host timeout"
)
check(
    ConnectionValidation.describeProbeFailure(
        host: "172.16.0.10",
        statusCode: nil,
        errorCode: .notConnectedToInternet,
        localizedDescription: nil
    ) == "No local Wi-Fi network connection",
    "notConnectedToInternet reports no local Wi-Fi connection"
)
check(
    ConnectionValidation.describeProbeFailure(
        host: "studio.local",
        statusCode: 400,
        errorCode: nil,
        localizedDescription: nil
    ).contains("HTTP 400"),
    "HTTP 400 explains rejected host"
)
check(
    ConnectionValidation.describeProbeFailure(
        host: "studio.local",
        statusCode: 502,
        errorCode: nil,
        localizedDescription: nil
    ) == "Studio returned HTTP 502 at studio.local",
    "HTTP 502 reports exact HTTP status"
)
check(
    ConnectionValidation.describeProbeFailure(
        host: "studio.local",
        statusCode: 200,
        errorCode: nil,
        localizedDescription: nil
    ) == "Server at studio.local is not OrbitScan Studio",
    "non-OrbitScan 200 reports wrong server"
)

// MARK: Fragment & query QR pairing payload parsing (#pk, #alt, #pair)
let validPK = String(repeating: "0123456789abcdef", count: 4)
let validPairCode = "AbCdEf0123456789_pair-Token"

let fragURL = "https://172.16.0.10:8443/phone?session=scan_01#pk=\(validPK)&alt=https%3A%2F%2Fstudio-mac.local%3A8443%2Chttps%3A%2F%2F169.254.10.2%3A8443&pair=\(validPairCode)"
if let payload = PairingPayload.parse(fragURL) {
    check(payload.hubBaseURL == "https://172.16.0.10:8443", "fragment QR parses primary hubBaseURL")
    check(payload.sessionId == "scan_01", "fragment QR preserves query sessionId")
    check(payload.publicKeySHA256 == validPK, "fragment QR parses 64-hex pk")
    check(payload.alternateBaseURLs == ["https://studio-mac.local:8443", "https://169.254.10.2:8443"], "fragment QR parses comma-separated percent-encoded alt URLs")
    check(payload.pairCode == validPairCode, "fragment QR accepts valid pair code when pk is present")
    check(payload.hasVerifiedPublicKey && payload.hasPairCode, "fragment QR reports verified public key and pair code")
} else {
    check(false, "fragment QR should parse as valid PairingPayload")
}

// Query fallback (legacy / non-fragment)
let queryFallbackURL = "https://studio-mac.local:8443/phone?session=scan_02&pk=\(validPK.uppercased())&alt=https%3A%2F%2F172.16.0.20%3A8443&pair=\(validPairCode)"
if let payload = PairingPayload.parse(queryFallbackURL) {
    check(payload.publicKeySHA256 == validPK, "query fallback normalizes uppercase pk to lowercase")
    check(payload.alternateBaseURLs == ["https://172.16.0.20:8443"], "query fallback parses alt URLs")
    check(payload.pairCode == validPairCode, "query fallback parses pair code alongside pk")
} else {
    check(false, "query fallback QR should parse as valid PairingPayload")
}

// Custom scheme orbitscan:// with fragment
let customSchemeURL = "orbitscan://pair?hub=https%3A%2F%2F172.16.0.10%3A8443&session=scan_03#pk=\(validPK)&pair=\(validPairCode)"
if let payload = PairingPayload.parse(customSchemeURL) {
    check(payload.hubBaseURL == "https://172.16.0.10:8443" && payload.publicKeySHA256 == validPK && payload.pairCode == validPairCode, "orbitscan:// scheme supports fragment pk & pair")
} else {
    check(false, "orbitscan:// with fragment should parse")
}

// Legacy pin= backwards compatibility
let legacyPinURL = "https://172.16.0.10:8443/phone?session=scan_legacy&pin=\(validLowerHex)"
if let payload = PairingPayload.parse(legacyPinURL) {
    check(payload.certPinSHA256 == validLowerHex && payload.publicKeySHA256 == nil && payload.pairCode == nil, "legacy pin= QR remains backwards compatible")
} else {
    check(false, "legacy pin= QR should still parse")
}

// Rejecting non-LAN, cleartext, credentialed, bare fe80::, duplicate, and >4 alt URLs
let mixedAltRaw = [
    "http://172.16.0.11:8443",                     // cleartext -> reject
    "https://evil.example.com:8443",               // public host -> reject
    "https://100.64.0.1:8443",                     // CGNAT/non-LAN -> reject
    "https://user:pass@172.16.0.12:8443",          // credentials -> reject
    "https://[fe80::1]:8443",                      // bare link-local IPv6 -> reject
    "https://172.16.0.10:8443",                    // duplicate of primary -> skip
    "https://172.16.0.13:8443",                    // valid #1
    "https://172.16.0.13:8443",                    // duplicate -> skip
    "https://mac-a.local:8443",                    // valid #2
    "https://169.254.1.2:8443",                    // valid #3
    "https://172.16.0.14:8443",                    // valid #4
    "https://172.16.0.15:8443",                    // valid #5 -> capped at max 4
]
let encodedMixedAlt = mixedAltRaw.joined(separator: ",").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
let mixedAltURL = "https://172.16.0.10:8443/phone#pk=\(validPK)&alt=\(encodedMixedAlt)"
if let payload = PairingPayload.parse(mixedAltURL) {
    check(
        payload.alternateBaseURLs == [
            "https://172.16.0.13:8443",
            "https://mac-a.local:8443",
            "https://169.254.1.2:8443",
            "https://172.16.0.14:8443",
        ],
        "alt filters out cleartext, non-LAN, credentialed, bare fe80::, duplicates, and enforces max 4"
    )
} else {
    check(false, "URL with mixed alt entries should keep only valid local HTTPS alts")
}

// Rejecting malformed pk
check(PairingPayload.parse("https://172.16.0.10:8443/phone#pk=deadbeef") == nil, "short malformed pk rejects payload")
check(PairingPayload.parse("https://172.16.0.10:8443/phone#pk=\(validPK)z") == nil, "65-char malformed pk rejects payload")
check(PairingPayload.parse("https://172.16.0.10:8443/phone#pk=pk:\(validPK)") == nil, "prefixed malformed pk rejects payload")

// Rejecting pair without valid pk (security invariant)
if let payloadNoPK = PairingPayload.parse("https://172.16.0.10:8443/phone#pair=\(validPairCode)") {
    check(payloadNoPK.pairCode == nil && !payloadNoPK.hasPairCode, "pair without pk is rejected (pairCode nil)")
} else {
    check(false, "URL without pk should still parse hub URL while rejecting pair")
}
check(
    PairingPayload.parse("https://172.16.0.10:8443/phone#pk=badhex&pair=\(validPairCode)") == nil,
    "pair alongside malformed pk is rejected completely"
)
if let payloadBadPair = PairingPayload.parse("https://172.16.0.10:8443/phone#pk=\(validPK)&pair=short") {
    check(payloadBadPair.pairCode == nil, "pair shorter than 16 chars is rejected")
} else {
    check(false, "valid pk with too-short pair should drop pairCode")
}
if let payloadBadCharsPair = PairingPayload.parse("https://172.16.0.10:8443/phone#pk=\(validPK)&pair=AbCdEf0123456789$bad") {
    check(payloadBadCharsPair.pairCode == nil, "pair with non-URL-safe characters is rejected")
} else {
    check(false, "valid pk with invalid pair chars should drop pairCode")
}

// MARK: IPv6 ULA URL bracket normalization (no double brackets)
let ipv6URL = "https://[fd00::1]:8443/phone?session=scan_v6#pk=\(validPK)&alt=https%3A%2F%2F%5Bfd00%3A%3A2%5D%3A8443"
if let ipv6Payload = PairingPayload.parse(ipv6URL) {
    check(ipv6Payload.hubBaseURL == "https://[fd00::1]:8443", "IPv6 QR does not double-bracket primary hubBaseURL")
    check(URL(string: ipv6Payload.hubBaseURL) != nil, "IPv6 primary hubBaseURL is a valid URL")
    check(ipv6Payload.host == "fd00::1", "IPv6 payload host is stored unbracketed")
    check(ipv6Payload.alternateBaseURLs == ["https://[fd00::2]:8443"], "IPv6 alt URL does not double-bracket")
    check(ipv6Payload.alternateBaseURLs.allSatisfy { URL(string: $0) != nil }, "IPv6 alt URLs parse cleanly")
} else {
    check(false, "IPv6 ULA QR payload should parse cleanly")
}
check(ConnectionValidation.formatHostForURL("[fd00::1]") == "[fd00::1]", "formatHostForURL strips existing brackets")
check(ConnectionValidation.formatHostForURL("fd00::1") == "[fd00::1]", "formatHostForURL wraps bare IPv6")
check(ConnectionValidation.formatHostForURL("172.16.0.10") == "172.16.0.10", "formatHostForURL leaves IPv4 unbracketed")

// MARK: Link-local IPv6 filtering & Bonjour host selection
check(ConnectionValidation.isBareLinkLocalIPv6("fe80::1"), "bare fe80::1 detected as unscoped link-local IPv6")
check(ConnectionValidation.isBareLinkLocalIPv6("[FE80::1234:abcd:ef01:2345]"), "bracketed uppercase FE80:: detected as unscoped link-local IPv6")
check(ConnectionValidation.isBareLinkLocalIPv6("febf::1"), "febf::1 in fe80::/10 detected as unscoped link-local IPv6")
check(!ConnectionValidation.isBareLinkLocalIPv6("fe80::1%en0"), "scoped fe80::1%en0 is not bare")
check(!ConnectionValidation.isBareLinkLocalIPv6("fd00::1"), "ULA fd00::1 is not link-local")
check(!ConnectionValidation.isBareLinkLocalIPv6("::1"), "loopback ::1 is not link-local")
check(!ConnectionValidation.isBareLinkLocalIPv6("172.16.0.10"), "IPv4 is not link-local IPv6")
check(!ConnectionValidation.isBareLinkLocalIPv6("studio.local"), ".local hostname is not link-local IPv6")

check(
    ConnectionValidation.choosePreferredDiscoveredHost(resolvedHost: "172.16.0.10", txtHost: "studio.local") == "172.16.0.10",
    "Bonjour discovery prefers resolved IPv4 when available"
)
check(
    ConnectionValidation.choosePreferredDiscoveredHost(resolvedHost: "fe80::1234%en0", txtHost: "studio.local") == "studio.local",
    "Bonjour discovery rejects link-local IPv6 and falls back to TXT .local host"
)
check(
    ConnectionValidation.choosePreferredDiscoveredHost(resolvedHost: "fe80::1234", txtHost: nil) == nil,
    "Bonjour discovery skips bare fe80:: when no TXT host is available"
)
check(
    ConnectionValidation.choosePreferredDiscoveredHost(resolvedHost: "fd00::42", txtHost: nil) == "fd00::42",
    "Bonjour discovery allows non-link-local ULA IPv6 when no IPv4 or TXT host exists"
)

let txtParsed = ConnectionValidation.parseBonjourTXTRecord([
    "host": "studio-mac.local.",
    "pk": validPK.uppercased(),
    "auth": "1",
    "ver": "1.5.0",
    "proto": "HTTPS",
])
check(txtParsed.host == "studio-mac.local", "Bonjour TXT trims trailing dot from .local host")
check(txtParsed.publicKeySHA256 == validPK, "Bonjour TXT validates and normalizes pk")
check(txtParsed.authRequired == true, "Bonjour TXT parses auth=1 as true")
check(txtParsed.version == "1.5.0", "Bonjour TXT parses ver")
check(txtParsed.proto == "https", "Bonjour TXT normalizes proto")

let txtBad = ConnectionValidation.parseBonjourTXTRecord([
    "host": "fe80::1",
    "pk": "invalid-pk",
    "auth": "0",
])
check(txtBad.host == nil, "Bonjour TXT rejects bare fe80:: host")
check(txtBad.publicKeySHA256 == nil, "Bonjour TXT rejects invalid pk")
check(txtBad.authRequired == false, "Bonjour TXT parses auth=0 as false")

// MARK: NetworkPathSignature no-op vs meaningful change detection
let sigA = NetworkPathSignature(status: .satisfied, interfaces: ["wifi:en0", "cellular:pdp_ip0"], isExpensive: false, isConstrained: false)
let sigASameUnsorted = NetworkPathSignature(status: .satisfied, interfaces: ["cellular:pdp_ip0", "wifi:en0", "wifi:en0"], isExpensive: false, isConstrained: false)
let sigExpensive = NetworkPathSignature(status: .satisfied, interfaces: ["wifi:en0", "cellular:pdp_ip0"], isExpensive: true, isConstrained: false)
let sigConstrained = NetworkPathSignature(status: .satisfied, interfaces: ["wifi:en0", "cellular:pdp_ip0"], isExpensive: false, isConstrained: true)
let sigUSBAdded = NetworkPathSignature(status: .satisfied, interfaces: ["wifi:en0", "wired:en5", "cellular:pdp_ip0"], isExpensive: false, isConstrained: false)
let sigLost = NetworkPathSignature(status: .unsatisfied, interfaces: [], isExpensive: false, isConstrained: false)

check(sigA == sigASameUnsorted, "NetworkPathSignature sorts and deduplicates interfaces")
check(!NetworkPathSignature.hasMeaningfulChange(from: nil, to: sigA), "initial NWPath snapshot is not treated as a mid-scan change")
check(!NetworkPathSignature.hasMeaningfulChange(from: sigA, to: sigASameUnsorted), "no-op path update (RSSI/cellular refresh) is ignored")
check(NetworkPathSignature.hasMeaningfulChange(from: sigA, to: sigExpensive), "isExpensive flip is detected as meaningful change")
check(NetworkPathSignature.hasMeaningfulChange(from: sigA, to: sigConstrained), "isConstrained flip is detected as meaningful change")
check(NetworkPathSignature.hasMeaningfulChange(from: sigA, to: sigUSBAdded), "USB-C wired interface addition is detected as meaningful change")
check(NetworkPathSignature.hasMeaningfulChange(from: sigA, to: sigLost), "path status loss is detected as meaningful change")

// MARK: knownAddresses preservation policy
let keyMacA = String(repeating: "a", count: 64)
let keyMacB = String(repeating: "b", count: 64)
let existingMacA = ["https://172.16.0.10:8443", "https://studio-mac.local:8443"]

let sameStudioNewIP = KnownAddressesPolicy.addressesForConnect(
    targetBase: "https://169.254.1.2:8443",
    targetKey: keyMacA,
    connectedStudioKey: keyMacA,
    existingAddresses: existingMacA
)
check(
    sameStudioNewIP == ["https://169.254.1.2:8443", "https://172.16.0.10:8443", "https://studio-mac.local:8443"],
    "connecting to another address of the same verified Studio preserves knownAddresses"
)

let differentStudio = KnownAddressesPolicy.addressesForConnect(
    targetBase: "https://172.16.0.99:8443",
    targetKey: keyMacB,
    connectedStudioKey: keyMacA,
    existingAddresses: existingMacA
)
check(
    differentStudio == ["https://172.16.0.99:8443"],
    "connecting to a different verified Studio replaces knownAddresses"
)

let manualUntrustedHost = KnownAddressesPolicy.addressesForConnect(
    targetBase: "https://other-mac.local:8443",
    targetKey: "",
    connectedStudioKey: keyMacA,
    existingAddresses: existingMacA
)
check(
    manualUntrustedHost.isEmpty,
    "manually switching to an untrusted unknown host clears stale knownAddresses"
)

let afterVerifiedSameMac = KnownAddressesPolicy.addressesAfterVerifiedConnect(
    verifiedBase: "https://169.254.1.2:8443",
    verifiedKey: keyMacA,
    previousStudioKey: keyMacA,
    existingAddresses: existingMacA
)
check(
    afterVerifiedSameMac == ["https://169.254.1.2:8443", "https://172.16.0.10:8443", "https://studio-mac.local:8443"],
    "post-TLS verification on same Studio preserves and merges addresses"
)

let afterVerifiedNewMac = KnownAddressesPolicy.addressesAfterVerifiedConnect(
    verifiedBase: "https://172.16.0.99:8443",
    verifiedKey: keyMacB,
    previousStudioKey: keyMacA,
    existingAddresses: existingMacA
)
check(
    afterVerifiedNewMac == ["https://172.16.0.99:8443"],
    "post-TLS verification on different Studio replaces old addresses"
)

// MARK: Keeping and regaining the connection
check(LinkPolicy.step(silentFor: 3) == .fine, "one late answer is not a problem")
check(LinkPolicy.step(silentFor: 6) == .check, "a quiet connection is checked, not dropped")
check(LinkPolicy.step(silentFor: 21) == .check, "a 21 s Wi-Fi stall alone does not end the connection")
check(LinkPolicy.step(silentFor: 26) == .lost, "a connection silent for too long is given up")
check(LinkPolicy.suspectAfter >= 2 * LinkPolicy.pingInterval, "two pings go unanswered before a connection is doubted")
check(LinkPolicy.suspectAfter + LinkPolicy.pingInterval + LinkPolicy.answerGrace < 10, "a dead connection is noticed within 10 s")
check(LinkPolicy.retryDelay(afterFailures: 0) == 0, "the first new attempt is immediate")
check((1..<40).allSatisfy { LinkPolicy.retryDelay(afterFailures: $0) <= 1 }, "later attempts follow within a second")
check(LinkPolicy.wasTooShort(lasted: 0.2) && !LinkPolicy.wasTooShort(lasted: 60), "a connection that ends at once is not reopened in a tight loop")
check(LinkPolicy.retryDelay(afterFailures: 500) == 5, "after a long time away, attempts are rarer")

// MARK: WebSocket Close-Reason History Mapping
let switchClose = WebSocketCloseLog.describe(closeCode: 1001, reason: nil)
check(switchClose.message == "Switched project" && switchClose.isNormalProjectSwitch,
      "1001 goingAway maps to calm 'Switched project' instead of alarming Disconnect")

let switchWithReason = WebSocketCloseLog.describe(closeCode: 1001, reason: Data("project switched".utf8))
check(switchWithReason.message == "Switched project" && switchWithReason.isNormalProjectSwitch,
      "1001 with project-switch reason stays concise 'Switched project'")

let drain1001 = WebSocketCloseLog.describe(closeCode: 1001, reason: Data("server restarting".utf8))
check(drain1001.message == "Server going away (1001 · server restarting)" && !drain1001.isNormalProjectSwitch,
      "1001 with server restart/drain reason is NOT classified as normal project switch")

let fastPlan1 = WebSocketCloseLog.reconnectPlan(
    isNormalProjectSwitch: true, wasTooShort: true, consecutiveFastSwitches: 0, failedAttempts: 0
)
check(fastPlan1.delay == 0.1 && fastPlan1.usedFastSwitch && fastPlan1.nextFastSwitches == 1,
      "first rapid 1001 switch uses fast 0.1s reconnect")
let cappedPlan = WebSocketCloseLog.reconnectPlan(
    isNormalProjectSwitch: true, wasTooShort: true, consecutiveFastSwitches: 2, failedAttempts: 0
)
check(cappedPlan.delay >= LinkPolicy.retryDelay(afterFailures: 2) && !cappedPlan.usedFastSwitch,
      "repeated rapid 1001 switches cap fast retries and back off via LinkPolicy")

let drop1006 = WebSocketCloseLog.describe(closeCode: 1006, reason: nil)
check(drop1006.message == "Unexpected drop (1006)" && !drop1006.isNormalProjectSwitch,
      "1006 abnormal closure clearly distinguished in history")

let drop1005 = WebSocketCloseLog.describe(closeCode: 1005, reason: nil)
check(drop1005.message == "Dropped without close status (1005)" && !drop1005.isNormalProjectSwitch,
      "1005 no-status drop clearly distinguished in history")

let timeoutDrop = WebSocketCloseLog.describe(closeCode: 0, reason: nil, fallbackError: "The request timed out.")
check(timeoutDrop.message.contains("Idle or network timeout") && !timeoutDrop.isNormalProjectSwitch,
      "transport timeout classified clearly")

let suspendedDrop = WebSocketCloseLog.describe(closeCode: 0, reason: nil, fallbackError: "Connection cancelled on background")
check(suspendedDrop.message.contains("Connection suspended"), "iOS background suspension classified clearly")

for secretSample in [
    "X-OrbitScan-Token: secret123",
    "Authorization: Bearer abc",
    "Set-Cookie: session=xyz",
    "Cookie: osd_12345",
    "failed with osd_deadbeef",
    "url?api_key=abc",
    "url?secret=xyz",
] {
    check(WebSocketCloseLog.sanitizedReason(Data(secretSample.utf8)) == nil,
          "sanitizedReason rejects secret marker: \(secretSample)")
    let fallbackEntry = WebSocketCloseLog.describe(closeCode: 0, reason: nil, fallbackError: secretSample)
    check(fallbackEntry.message == "Unexpected drop (no close code)",
          "fallbackError sanitizer strips secret marker: \(secretSample)")
}
check(WebSocketCloseLog.sanitizedText("line1\r\nline2", maxLen: 64) == "line1  line2",
      "sanitizedText strips CR/LF")

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All connection validation checks passed")
