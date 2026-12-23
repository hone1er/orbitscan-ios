# OrbitScan iOS Companion — TestFlight & App Store Readiness Checklist

> **License:** `MPL-2.0` · **Status:** Unsigned CI & `iphoneos` Release build verified; **physical-device signing, TestFlight upload, and on-device manual verification remain for the user/release owner.**

---

## 1. Signing, Bundle ID & Provisioning

- [ ] **Apple Developer Team ID:** Set `DEVELOPMENT_TEAM` in `project.yml` (or Xcode → *Signing & Capabilities* → *Team*), or pass `DEVELOPMENT_TEAM=<YOUR_TEAM_ID>` to `xcodebuild`. Never commit private credentials or `.p12`/`.mobileprovision` files.
- [ ] **Bundle Identifier:** Confirm `PRODUCT_BUNDLE_IDENTIFIER` (`org.orbitscan.ios` in `project.yml`, or your organization's unique reverse-DNS identifier) is registered in Apple Developer Portal & App Store Connect.
- [ ] **Version & Build Bump:** Confirm `MARKETING_VERSION` (`CFBundleShortVersionString`) and increment `CURRENT_PROJECT_VERSION` (`CFBundleVersion`) for every TestFlight upload.
- [ ] **Regenerate Xcode Project:** Run `xcodegen generate --spec project.yml` before archiving in Xcode (`Product → Archive`).

---

## 2. Privacy Manifest (`PrivacyInfo.xcprivacy`) & `Info.plist` Usage Strings

Verify all required strings and declarations match actual runtime behavior:

- [x] **`PrivacyInfo.xcprivacy`** bundled as a target resource in `project.yml` (`plutil -lint PrivacyInfo.xcprivacy` clean):
  - `NSPrivacyTracking = false`, `NSPrivacyTrackingDomains = []`, `NSPrivacyCollectedDataTypes = []` (all scans, depth maps, motion telemetry, and tokens stay strictly on the user's iPhone and local LAN Mac).
  - `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1`): app-local preferences (paired Studio addresses, framing defaults, ring AE/WB lock toggle, sanitized connection history).
  - `NSPrivacyAccessedAPICategorySystemBootTime` (`35F9.1`): `CACurrentMediaTime()` in `PrecisionCameraController.swift` for frame interval / live-view throttling.
- [x] **`NSCameraUsageDescription`:** Explains 48MP photo capture, optional LiDAR/TrueDepth depth maps, and QR pairing.
- [x] **`NSLocalNetworkUsageDescription`:** Explains local Wi-Fi / Bonjour discovery (`_orbitscan._tcp`, `_https._tcp`) to OrbitScan Studio on Mac.
- [x] **`NSMotionUsageDescription`:** Explains CoreMotion gravity, pitch, roll, and azimuth telemetry attached to each frame.
- [x] **`NSAppTransportSecurity`:** `NSAllowsLocalNetworking = true` (no arbitrary cleartext internet loads).

---

## 3. Export Compliance

- [x] **`ITSAppUsesNonExemptEncryption = false`** is declared in `Info.plist` and `project.yml`: OrbitScan uses only standard Apple OS `URLSession` TLS/HTTPS (`ATS` / local-network TLS) and `CryptoKit` SHA-256 certificate/public-key pinning — no custom or proprietary encryption algorithms.
- [ ] Confirm the matching export compliance answer in App Store Connect if prompted on first TestFlight build.

---

## 4. Automated CI & Build Verification (Local / CI)

Run before every TestFlight archive:

```bash
swiftc -parse Sources/*.swift
plutil -lint Info.plist PrivacyInfo.xcprivacy
xcodegen generate --spec project.yml
xcodebuild -project OrbitScanCompanion.xcodeproj -scheme OrbitScanCompanion \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO build
```

Plus all 6 Swift test harnesses (`UploadQueueCheck`, `CapturePipelineCheck`, `CameraFramingCheck`, `SheetQueueCheck`, `StudioModelsCheck`, `ConnectionCheck`).

---

## 5. Manual Physical-Device Test Matrix *(Must Be Executed on Real Hardware)*

> **Honest Status:** Automated builds run unsigned in CI/CLI. The following physical-device checks **must** be completed on a real iPhone (ideally Pro model with LiDAR + a non-LiDAR model if available) paired with a live OrbitScan Studio Mac before external TestFlight distribution:

| # | Test Scenario | Expected Result | Verified |
|---|---|---|---|
| 1 | **Fresh Install Permissions** | Camera, Motion, and Local Network prompts appear with clear copy; denying any shows clean recovery without crashing. | [ ] |
| 2 | **QR Pairing + Bonjour Discovery** | Scanning Studio's QR pairs via TLS pin/public-key verification; Bonjour `_orbitscan._tcp` discovers Studio cleanly on local Wi-Fi and USB-C. | [ ] |
| 3 | **Project Switch (`1001`) History** | Opening another project on Mac logs `"Switched project"` in *Recent connection events* without alarming `"Disconnected"` errors. | [ ] |
| 4 | **Mid-Ring Wi-Fi Drop & Recovery** | Toggle Airplane Mode mid-ring (5–10 shots); shots queue locally with explicit waiting/retrying counts, resume FIFO when Wi-Fi returns, and arrive once on Mac (`upload_id` dedupe). | [ ] |
| 5 | **Exposure & WB Lock Across Rings** | With *Lock Exposure & WB Across Rings* ON, starting a turntable ring locks AE/WB after metering (`AE/WB` badge shown), holds across manual-arm rings, and unlocks cleanly on Finish/Stop. | [ ] |
| 6 | **Portrait & Landscape LiDAR Depth** | Capture portrait (`EXIF 6`), landscape-left (`EXIF 1`), and landscape-right (`EXIF 3`) frames with LiDAR ON; verify Studio receives `depth_meta.orientation` + `captureRotationAngle` + signed `gravity` and RealityKit accepts all depth frames. | [ ] |
| 7 | **Paired-Device CAD `403` Guidance** | With `Allow CAD runs` OFF in Studio → Paired Devices, tapping *Rebuild as CAD* shows calm guidance pointing to Studio → Paired Devices while capture, build, view, and cancel continue working. | [ ] |
| 8 | **CAD `usage_limit` Paused Banner** | When a CAD job pauses on an AI usage limit, `CadView` renders a calm amber *"Paused — usage limit reached"* notice with saved-progress guidance (not a red failure screen). | [ ] |
| 9 | **Idle Timer & Backgrounding** | Screen stays awake during active Auto-Turntable scans (`running` / `waiting_for_arm`) and reconnects cleanly with timestamped history on foreground resume. | [ ] |
