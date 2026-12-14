# Security Policy

## Security Model

**OrbitScan iOS Companion (`orbitscan-ios`)** is a local-network camera client for [OrbitScan Studio](https://github.com/hone1er/orbitscan-studio). It communicates exclusively with the Studio server you select on your local Wi-Fi network and sends no analytics, telemetry, or cloud uploads.

### Built-In Protections

1. **No Blind Self-Signed TLS Trust & HTTPS-Only Transport:**
   - All Studio API and WebSocket connections enforce `https://` / `wss://` strictly — cleartext `http://` / `ws://` connections are refused so tokens and captures are never transmitted unencrypted.
   - Explicit **SHA-256 leaf certificate pinning** is enforced whenever a pin is configured; any mismatch immediately cancels the connection.
   - Standard system CA validation (`SecTrustEvaluateWithError`) is used whenever the server presents a CA-trusted certificate.
   - For self-signed certificates on **verified local LAN / `.local` mDNS hosts only** (exact `localhost`, `.local`, and strictly parsed RFC 1918 / loopback / link-local / RFC 4193 IPv4 & IPv6 literals via `Network.IPv4Address` / `IPv6Address`), the app uses **Trust-On-First-Use (TOFU)** with explicit user confirmation: the initial untrusted challenge is canceled and the app displays the host and full SHA-256 fingerprint for approval before pinning that fingerprint locally. If a previously trusted host presents a changed certificate fingerprint, the app displays a prominent warning comparing the old and new fingerprints before allowing replacement.
   - Untrusted certificates on non-LAN hosts are always rejected.
2. **QR Pairing & Ephemeral Token/Cookie Isolation:**
   - QR code pairing accepts only `https://` URLs targeting verified local LAN / `.local` hosts (with optional exact 64-hex SHA-256 pins) and always displays an explicit confirmation sheet before applying. Switching hosts automatically clears any in-memory API token so credentials cannot be exfiltrated to another host.
   - Supports OrbitScan Studio's optional `ORBITSCAN_API_TOKEN` via `POST /api/auth/session` (receiving an `HttpOnly; SameSite=Strict` cookie inside an ephemeral in-memory `URLSessionConfiguration.ephemeral` session) and the `X-OrbitScan-Token` request header — never placing secrets in URL query strings or writing tokens/cookies to disk.
3. **Scoped iOS Permissions:**
   - Declares minimal `Info.plist` usage descriptions for Camera (`NSCameraUsageDescription`), Local Network (`NSLocalNetworkUsageDescription`), Bonjour browsing (`_orbitscan._tcp`, `_https._tcp`), and Motion (`NSMotionUsageDescription`), with `NSAllowsLocalNetworking` instead of broad ATS exceptions.

---

## Reporting a Vulnerability

If you discover a security vulnerability in `orbitscan-ios`:

1. **Please do NOT open a public GitHub issue** with exploit details.
2. Use **GitHub Private Vulnerability Reporting** (*Security → Advisories → Report a vulnerability*) on this repository.
3. Include steps to reproduce, affected files/versions, and estimated impact.

We aim to acknowledge reports within **72 hours** and coordinate a fix promptly.
