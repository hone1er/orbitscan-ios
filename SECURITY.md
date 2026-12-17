# Security Policy

## Security Model

**OrbitScan iOS Companion (`orbitscan-ios`)** is a local-network camera client for [OrbitScan Studio](https://github.com/hone1er/orbitscan-studio). It communicates exclusively with the Studio server you select on your local Wi-Fi network and sends no analytics, telemetry, or cloud uploads. If you start a CAD rebuild, Studio may send pictures and measurements of the scan to the AI you chose there; the app names that AI before you start. A model leaves the app only when you share it.

### Built-In Protections

1. **No Blind Self-Signed TLS Trust & HTTPS-Only Transport:**
   - All Studio API and WebSocket connections enforce `https://` / `wss://` strictly — cleartext `http://` / `ws://` connections are refused so tokens and captures are never transmitted unencrypted.
   - Explicit **SHA-256 leaf certificate pinning** is enforced whenever a pin is configured; any mismatch immediately cancels the connection.
   - Standard system CA validation (`SecTrustEvaluateWithError`) is used whenever the server presents a CA-trusted certificate.
   - For self-signed certificates on **verified local LAN / `.local` mDNS hosts only** (exact `localhost`, `.local`, and strictly parsed RFC 1918 / loopback / link-local / RFC 4193 IPv4 & IPv6 literals via `Network.IPv4Address` / `IPv6Address`), the app uses **Trust-On-First-Use (TOFU)** with explicit user confirmation: the initial untrusted challenge is canceled and the app displays the host and full SHA-256 fingerprint for approval before pinning that fingerprint locally. If a previously trusted host presents a changed certificate fingerprint, the app displays a prominent warning comparing the old and new fingerprints before allowing replacement.
   - Untrusted certificates on non-LAN hosts are always rejected.
2. **QR Pairing & Ephemeral Token/Cookie Isolation:**
   - QR code pairing accepts only `https://` URLs targeting verified local LAN / `.local` hosts (with optional exact 64-hex SHA-256 pins) and always displays an explicit confirmation sheet before applying. An API token is tied to the public key of the Studio it was typed for and is never sent to another one, whatever address is used.
   - Supports OrbitScan Studio's optional `ORBITSCAN_API_TOKEN` via `POST /api/auth/session` (receiving an `HttpOnly; SameSite=Strict` cookie inside an ephemeral in-memory `URLSessionConfiguration.ephemeral` session) and the `X-OrbitScan-Token` request header — never placing secrets in URL query strings. Cookies stay in memory.
   - The token stays in memory too, unless you turn on **Stay signed in on this iPhone** (off by default). It is then kept in the iOS Keychain, readable only while this iPhone is unlocked, and never synced to iCloud or restored to another device. It is removed when you revoke that Studio's certificate, when Studio rejects it, or when you sign in with the switch off.
   - An AI API key typed in the app goes to your Studio over the same verified connection and is kept there. The app never stores it. Studio only sends back its last four characters, as a hint, and the app does not show them.
3. **Scoped iOS Permissions:**
   - Declares minimal `Info.plist` usage descriptions for Camera (`NSCameraUsageDescription`), Local Network (`NSLocalNetworkUsageDescription`), Bonjour browsing (`_orbitscan._tcp`, `_https._tcp`), and Motion (`NSMotionUsageDescription`), with `NSAllowsLocalNetworking` instead of broad ATS exceptions.

---

## Reporting a Vulnerability

If you discover a security vulnerability in `orbitscan-ios`:

1. **Please do NOT open a public GitHub issue** with exploit details.
2. Use **GitHub Private Vulnerability Reporting** (*Security → Advisories → Report a vulnerability*) on this repository.
3. Include steps to reproduce, affected files/versions, and estimated impact.

We aim to acknowledge reports within **72 hours** and coordinate a fix promptly.
