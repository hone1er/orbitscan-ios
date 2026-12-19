// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Validation result for an optional SHA-256 TLS leaf certificate pin.
enum CertPinValidation: Equatable {
    case empty
    case valid(String)
    case invalid(hexCount: Int)
}

/// Pure helpers for normalizing Studio connection inputs, guarding against pasted API tokens
/// in the TLS certificate pin field, and turning network/TLS failures into actionable messages.
enum ConnectionValidation {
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
