# OrbitScan iOS Companion (`orbitscan-ios`)

Native SwiftUI app for **[OrbitScan Studio](https://github.com/hone1er/orbitscan-studio)**. Run a whole 3D scan from your iPhone, from the first photo to a printable file, while your Mac does the heavy work. Its camera unlocks full **48MP HEIF / Apple ProRAW** capture, **manual ISO/shutter/focus/white-balance locking**, **LiDAR / TrueDepth depth maps**, **CoreMotion gravity/pitch/roll telemetry**, and **sub-millisecond synchronized remote shutter** over local Wi-Fi.

> [!NOTE]
> **Active Beta / Work in Progress:** `orbitscan-ios` is under active development. Build and syntax checks run in CI, and the app is designed to be compiled via Xcode / XcodeGen onto your own iPhone. If you want zero-install scanning right away, OrbitScan Studio also includes a built-in Mobile Safari capture page at `https://<your-mac>.local:8443/phone`.

> [!WARNING]
> **Motorized Hardware Status — Not Yet Physically Bench-Tested:** OrbitScan Studio's companion motorized rigs (**AutoRig Compact** and **AutoRig XL**) are CAD-verified and firmware-simulated, but have **not yet been physically assembled or bench-tested on real hardware**. When pairing with a motorized rig, always verify voltages with a multimeter and run first-home motion tests with **no iPhone mounted**.

---

## Why MPL-2.0? (App Store & TestFlight Compatibility)

The core desktop server ([`orbitscan-studio`](https://github.com/hone1er/orbitscan-studio)) is licensed under **GNU AGPLv3** (and its hardware CAD/schematics under **CERN-OHL-S v2.0**). Because Apple's App Store terms impose distribution restrictions that conflict with strong copyleft licenses like GPL/AGPL, the native iOS companion lives in this standalone repository under the **Mozilla Public License 2.0 (`MPL-2.0`)**:

- **File-level copyleft:** Modifications to existing `.swift` files stay open source under MPL-2.0.
- **100% App Store & TestFlight compatible:** You and the community can sign, sideload, TestFlight, and distribute native iOS builds cleanly.

See [LICENSE](LICENSE) for the complete verbatim MPL-2.0 text.

---

## The Whole Workflow on the Phone

1. **Projects:** start, open, rename and delete them.
2. **Photos:** take them with the built-in camera, which says what to photograph next and warns about blurry ones, or add them from the Photos app.
3. **3D model:** choose a quality, build it on the Mac, and follow the progress. Turn the result around and measure between two points.
4. **Size:** comes from the calibration mat, or from one measurement you enter.
5. **Improve (optional):** clean up the surface, or rebuild the scan as an editable CAD model. Choose the AI, its model and the CAD app, and ask for changes. You can also let the AI see 4 to 16 of your photos, which helps it get the shape right. That is off unless you switch it on.
6. **Print and share:** check that the part fits your printer, then send the STL or STEP file to your printer's app, Files or AirDrop.
7. **Pipelines (optional):** run Studio's extensions one after another, for example a printability check, a cost quote and the slicer on your Mac. Change settings for a run, follow each step, approve or reject when one asks, and open the files they make.

**Still done in Studio on the Mac:** installing AIs and CAD apps, allowing Studio to run programs, setting up and moving a motorized rig, and adding or starting extensions and designing your own pipelines. The app has no slicer of its own.

---

## Native iOS Capabilities

- **48MP HEIF & Apple ProRAW Pipeline:** Captures full native sensor resolution (`AVCapturePhotoOutput.maxPhotoDimensions`) — bypassing Mobile Safari's lower web-camera caps. When Apple ProRAW is enabled on Pro models, the app captures through the ProRAW pipeline and uploads the paired 48MP HEIC for direct OrbitScan Studio compatibility.
- **Portrait and Landscape:** The camera works upright for handheld scans and on its side for the rig, with the controls at your thumb either way. Photos, live view and the level follow how the phone is held.
- **Zoom and Lenses:** 1×, 1.5× and 2× buttons, pinch to zoom, and the ultra wide and telephoto lenses when the iPhone has them. The first zoom comes from the project's calibration mat (Standard 1.5×, Macro 2×, XL 1×). Your own choice is remembered per project, because one zoom per scan gives the best accuracy. LiDAR works on the main lens only, and the app says so on the others.
- **Light and Zoom from the Mac:** While the camera is open, Studio can switch the light and change the zoom, and shows what the iPhone really did. This needs a Studio version with those buttons.
- **One-Tap Camera Presets:** Turntable + Mat, Handheld (No Mat), and Small / Macro Part, plus a short explanation of when to use each setting.
- **Tap to Focus and Expose:** Tap the part in the picture. Anything you locked stays locked.
- **Manual Photogrammetry Lock & Sliders:** Lock or fine-tune **ISO**, **shutter speed**, **focus lens position**, and **white balance (Kelvin + tint)** so lighting and focus never drift across 360° turntable captures.
- **LiDAR & TrueDepth Depth Maps (Gracefully Optional):** Captures float32 `AVDepthData` sidecars (`_depth.bin` + `_depth.json`) and live center-point distance (`AVCaptureDepthDataOutput`) on Pro / TrueDepth iPhones, while falling back cleanly on non-Pro iPhones. Off by default, because iOS limits photos to 12 MP while a depth map is attached. Turn it on when scanning without the calibration mat, where depth helps judge real-world size.
- **Photos Are Never Lost:** Every photo is saved on the iPhone first and deleted only after Studio confirms it. If Wi-Fi drops, the cable is unplugged, or Studio restarts, you can keep shooting; the app reconnects by itself and sends what is waiting, without duplicates.
- **Reconnects by Itself, Fast:** A short Wi-Fi stall does not end the connection. If it is really gone, the app is back as soon as Studio can be reached, and the connection menu lists what happened.
- **Live View (optional):** Switch it on in Studio or on the iPhone to see a small, low-resolution preview on your Mac while framing. Photos are still taken at full quality.
- **CoreMotion Orientation Telemetry & Bubble Level:** Records live gravity vector, pitch, roll, yaw, and downward tilt elevation (`CMMotionManager`) alongside every frame upload for accurate photogrammetry alignment.
- **Follows the open project:** photos go to whichever project is open in Studio. Open another one, on the Mac or the phone, and both move along; photos already taken stay with the project they were taken for.
- **3× Macro Focus Bracketing:** Steps optical focus across near / mid / far planes and uploads directly to Studio's `/api/sessions/{id}/upload-focus-bracket` focus-stacking pipeline.
- **3-Way Studio Pairing:**
  1. **QR Code Scanner** (`AVCaptureMetadataOutput` reading Studio's Connect QR or permanent Bench QR sticker, enforcing `https://` local-LAN hosts with explicit user confirmation before switching hosts or pins)
  2. **Manual LAN URL** (works immediately with `.local` mDNS hostnames or LAN IPs; when `ORBITSCAN_API_TOKEN` is enabled, type the token in the connection menu or wait until the app asks for it; it can be kept in the Keychain, and is never sent to a Studio that does not ask for one)
  3. **Bonjour / mDNS Browser** (`NWBrowser` for `_orbitscan._tcp` and `_https._tcp` — ready for Bonjour-advertising Studio servers on local Wi-Fi)
- **Safe Local-Network TLS Trust (TOFU + SHA-256 Pinning):** Enforces `https://` / `wss://` (no cleartext token transmission), never blindly trusts arbitrary HTTPS hosts, verifies local LAN IPs via strict binary IPv4/IPv6 parsing, supports explicit SHA-256 leaf certificate pinning, recognises an approved Studio by its public key across Wi-Fi and USB-C addresses, and flags fingerprint changes on previously trusted LAN hosts.
- **Works with Every OrbitScan Rig Mode:** Synchronized WebSocket clock-offset shutter (`fire_shutter`) and remote torch control (`set_torch`) work identically with **Manual Lazy Susan**, **AutoRig Compact**, and **AutoRig XL**.

---

## Requirements

- **Mac** with **Xcode 16+** (iOS 17.0+ SDK)
- **XcodeGen** (`brew install xcodegen`)
- **iPhone** running **iOS 17.0+** (48MP & LiDAR require Pro models; standard iPhones work with full native wide-angle capture and optional depth skipped)
- **[OrbitScan Studio](https://github.com/hone1er/orbitscan-studio)** running on your Mac on the same local Wi-Fi network

---

## Build & Install via XcodeGen

```bash
git clone https://github.com/hone1er/orbitscan-ios.git
cd orbitscan-ios

# 1. Generate OrbitScanCompanion.xcodeproj from project.yml
brew install xcodegen
xcodegen generate --spec project.yml

# 2. Open in Xcode
open OrbitScanCompanion.xcodeproj
```

Inside Xcode:

1. Select the **OrbitScanCompanion** target → **Signing & Capabilities**.
2. Choose your Apple Developer **Team** (free personal Apple ID works for sideloading to your own iPhone).
3. Optionally customize the **Bundle Identifier** (defaults to `org.orbitscan.ios`) if signing with a personal team.
4. Connect your iPhone and press **Run (`⌘R`)**.

### Command-Line Unsigned Build Check

```bash
swiftc -parse Sources/*.swift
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

---

## Project Structure

```text
orbitscan-ios/
├── Sources/
│   ├── OrbitScanCompanionApp.swift       # App start, navigation, opening and closing the camera
│   ├── ProjectsView.swift                # Project list, new project
│   ├── ProjectView.swift                 # One project: photos, build, size, improve, print and share
│   ├── PhotosView.swift                  # Photo grid, import from the Photos app
│   ├── ModelScreen.swift                 # 3D viewer and measuring
│   ├── CadView.swift                     # CAD rebuild: start, follow, answer, ask for changes
│   ├── PipelinesView.swift               # Extension pipelines: start, settings, follow, approve, files
│   ├── PipelineModels.swift              # Extensions, pipelines and their runs
│   ├── ZoomablePicture.swift             # Pinch to zoom
│   ├── StudioStore.swift                 # Project state and every request to Studio
│   ├── StudioModels.swift                # Studio's replies, and what to do next
│   ├── STLMesh.swift                     # STL reader
│   ├── StudioLink.swift                  # Pairing, certificate and sign-in questions
│   ├── SheetQueue.swift                  # Shows those questions one after another (tested on a Mac)
│   ├── TokenStore.swift                  # Optional API token in the Keychain
│   ├── UploadQueue.swift                 # Photos waiting to be sent
│   ├── CaptureView.swift                 # Viewfinder, HUD, shutter & AutoRig sync dock
│   ├── CameraFraming.swift               # Zoom, lens, depth limit, level and preset decisions (tested on a Mac)
│   ├── CapturePipeline.swift             # Overlapping photos: fast shutter, shot numbers, timeouts
│   ├── PrecisionCameraController.swift   # 48MP HEIF/ProRAW, lenses and zoom, manual AE/AF/WB, LiDAR depth, CoreMotion
│   ├── OrbitSyncManager.swift            # Auth, open-project following, uploads, WSS shutter, TOFU/SHA-256 TLS
│   ├── StudioDiscoveryManager.swift      # Bonjour / mDNS auto-discovery via NWBrowser
│   ├── QRScannerView.swift               # Native AVFoundation QR pairing scanner
│   ├── ConnectionSheetView.swift         # Bonjour + QR + manual LAN pairing sheet
│   ├── ManualCameraControlsSheet.swift   # Camera settings: presets, framing, ISO, shutter, focus, white balance, ProRAW & LiDAR
│   └── CameraOverlayComponents.swift     # Live bubble level, zoom buttons, HUD badges & TLS verification sheet
├── Info.plist                            # Camera, Local Network, Motion & Bonjour usage declarations
├── project.yml                           # XcodeGen build specification (iOS 17+, Swift 5.10)
├── LICENSE                               # Mozilla Public License 2.0 (verbatim)
├── CONTRIBUTING.md
└── SECURITY.md
```

---

## Contributing & Security

- Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.
- Review [SECURITY.md](SECURITY.md) for local TLS pinning details and vulnerability reporting.
- Looking for the desktop server, 3D reconstruction engine, printable rigs, or AI Mesh-to-CAD tools? Visit **[OrbitScan Studio](https://github.com/hone1er/orbitscan-studio)**.
