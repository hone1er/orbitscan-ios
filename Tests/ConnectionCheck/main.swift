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

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All connection validation checks passed")
