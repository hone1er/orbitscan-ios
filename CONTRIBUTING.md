# Contributing to OrbitScan iOS Companion

Thank you for helping improve **OrbitScan iOS Companion (`orbitscan-ios`)** for the open-source 3D scanning and reverse-engineering community!

---

## License & SPDX Headers

All source files in this repository are licensed under the **Mozilla Public License Version 2.0 (`MPL-2.0`)** — see [LICENSE](LICENSE).

- Include `// SPDX-License-Identifier: MPL-2.0` as the first line of every `.swift` file you add or edit.
- By opening a pull request, you agree to license your contribution under MPL-2.0.

---

## Development Workflow

### Prerequisites

- macOS with Xcode 16+ (iOS 17.0+ SDK)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- A running [OrbitScan Studio](https://github.com/hone1er/orbitscan-studio) instance on your local network for end-to-end testing

### Local Setup

```bash
xcodegen generate --spec project.yml
open OrbitScanCompanion.xcodeproj
```

Do **not** commit generated `*.xcodeproj` directories or personal signing team IDs — `project.yml` and `Info.plist` are the single source of truth.

### Pre-PR Verification Checklist

1. **Swift syntax check:**
   ```bash
   swiftc -parse Sources/*.swift
   ```
2. **Plist validation:**
   ```bash
   plutil -lint Info.plist
   ```
3. **XcodeGen & Simulator build:**
   ```bash
   xcodegen generate --spec project.yml
   xcodebuild \
     -project OrbitScanCompanion.xcodeproj \
     -scheme OrbitScanCompanion \
     -configuration Debug \
     -sdk iphonesimulator \
     -destination 'generic/platform=iOS Simulator' \
     CODE_SIGNING_ALLOWED=NO \
     build
   ```
4. **Privacy & Hygiene:** Confirm zero personal absolute home-directory paths, hardcoded LAN IPs, Apple Developer Team IDs, signing certificates, or API tokens appear in `git diff`.
5. **Hardware Safety:** Preserve graceful fallbacks for non-Pro iPhones (without LiDAR or Apple ProRAW) and never bypass TLS validation on non-LAN hosts.
