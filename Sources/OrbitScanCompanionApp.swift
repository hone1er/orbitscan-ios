// SPDX-License-Identifier: MPL-2.0
import AVFoundation
import SwiftUI
import UIKit

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {}

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

@main
struct OrbitScanCompanionApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

/// Created once, so the upload queue on disk has exactly one owner.
private enum AppServices {
    static let sync = OrbitSyncManager()
}

struct ContentView: View {
    @StateObject private var camera = PrecisionCameraController()
    @StateObject private var sync: OrbitSyncManager
    @ObservedObject private var uploads: UploadQueue
    @StateObject private var discovery = StudioDiscoveryManager()

    @AppStorage("orbitscan.hubURL") private var hubURL = "https://orbitscan-studio.local:8443"
    @AppStorage("orbitscan.sessionId") private var sessionId = ""
    @AppStorage("orbitscan.certPinSHA256") private var certPinSHA256 = ""
    @State private var apiToken = ""

    @State private var focusStackEnabled = false
    @State private var showConnectionSheet = false
    @State private var showQRScanner = false
    @State private var showManualControls = false
    @State private var pendingQRPairing: PairingPayload?
    @State private var shutterFlash = false
    @State private var showUploads = false
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let manager = AppServices.sync
        _sync = StateObject(wrappedValue: manager)
        uploads = manager.uploads
    }

    private var allLocked: Bool {
        camera.exposureLocked && camera.focusLocked && camera.whiteBalanceLocked
    }

    /// Photos can be taken while Studio is away: they are saved here and sent later.
    private var canCapture: Bool {
        !sessionId.isEmpty && !camera.isCapturingBracket && !camera.isShutterBusy
    }

    /// The shutter's look. Unlike `canCapture` it ignores the short exposure, so fast taps do not make it blink.
    private var shutterLooksReady: Bool {
        !sessionId.isEmpty && !camera.isCapturingBracket && !pipelineFull
    }

    private var pipelineFull: Bool {
        camera.inFlightCaptureCount >= PrecisionCameraController.maxInFlightCaptures
    }

    /// Photos taken but not on the Mac yet: still being saved, or waiting to be sent.
    private var unsentCount: Int {
        camera.inFlightCaptureCount + uploads.items.count
    }

    var body: some View {
        VStack(spacing: 10) {
            topHeaderBar

            // Live 48MP Viewfinder + Photogrammetry HUD
            ZStack {
                CameraPreviewView(session: camera.session)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18)
                            .stroke(sync.isConnected ? Color.cyan : Color.white.opacity(0.2), lineWidth: 2)
                    )

                if shutterFlash {
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color.white.opacity(0.45))
                        .transition(.opacity)
                }

                VStack {
                    // Top HUD Badges
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                StatusBadgePill(
                                    icon: "camera.aperture",
                                    label: camera.useAppleProRAW && camera.proRAWSupported
                                        ? "\(camera.lastResolution) ProRAW"
                                        : "\(camera.lastResolution) HEIF",
                                    tint: .cyan
                                )

                                if camera.lidarAvailable {
                                    let depthLabel = camera.liveCenterDepthMeters.map {
                                        String(format: "LiDAR %.2fm", $0)
                                    } ?? (camera.depthCaptureEnabled ? "LiDAR ON" : "LiDAR OFF")
                                    StatusBadgePill(
                                        icon: "cube.transparent",
                                        label: depthLabel,
                                        tint: camera.depthCaptureEnabled ? .green : .gray
                                    )
                                }
                            }

                            if camera.exposureLocked || camera.focusLocked || camera.whiteBalanceLocked {
                                StatusBadgePill(
                                    icon: "lock.fill",
                                    label: lockSummaryLabel,
                                    tint: .orange
                                )
                            }
                        }

                        Spacer()

                        // Capture counter pill
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(sync.sessionFrameCount)")
                                .font(.title3.bold().monospacedDigit())
                                .foregroundColor(.white)
                            Text("ON MAC")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.cyan)
                            if unsentCount > 0 {
                                Text("\(unsentCount) \(uploads.items.isEmpty ? "saving" : "waiting")")
                                    .font(.caption2.bold().monospacedDigit())
                                    .foregroundColor(uploads.blockedItems.isEmpty ? .orange : .red)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                        .onTapGesture { showUploads = true }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint("Shows photos waiting to be sent")
                    }

                    Spacer()

                    // Bottom HUD: Bubble Level + Quick Lock / Torch
                    HStack(alignment: .bottom) {
                        LevelIndicatorOverlay(motion: camera.motion)

                        Spacer()

                        HStack(spacing: 8) {
                            if sync.isConnected && sync.studioSupportsLiveView {
                                Button {
                                    sync.setLiveView(enabled: !sync.liveViewEnabled)
                                } label: {
                                    Image(systemName: sync.liveViewEnabled ? "video.fill" : "video.slash.fill")
                                        .font(.subheadline.bold())
                                        .foregroundColor(sync.liveViewEnabled ? .red : .white)
                                        .padding(9)
                                        .background(.ultraThinMaterial)
                                        .clipShape(Circle())
                                }
                                .accessibilityLabel(sync.liveViewEnabled ? "Stop live view on Mac" : "Start live view on Mac")
                            }
                            if camera.torchAvailable {
                                Button {
                                    camera.setTorch(enabled: !camera.torchEnabled)
                                } label: {
                                    Image(systemName: camera.torchEnabled ? "flashlight.on.fill" : "flashlight.off.fill")
                                        .font(.subheadline.bold())
                                        .foregroundColor(camera.torchEnabled ? .yellow : .white)
                                        .padding(9)
                                        .background(.ultraThinMaterial)
                                        .clipShape(Circle())
                                }
                            }

                            Button {
                                camera.toggleHardwareLock()
                            } label: {
                                Label(allLocked ? "Locked" : "Lock AE/AF", systemImage: allLocked ? "lock.fill" : "lock.open")
                                    .font(.caption.bold())
                                    .foregroundColor(allLocked ? .black : .white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(allLocked ? Color.orange : Color.black.opacity(0.55))
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }
                .padding(12)
            }
            .frame(maxHeight: .infinity)

            // Status & Telemetry Strip
            HStack {
                Text(sync.statusMessage)
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(exposureSummaryText)
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.cyan.opacity(0.9))
            }
            .padding(.horizontal, 4)

            // Primary Shutter & AutoRig Sync Dock
            bottomCaptureDock
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.black.ignoresSafeArea())
        .sheet(isPresented: $showConnectionSheet) {
            ConnectionSheetView(
                sync: sync,
                discovery: discovery,
                hubURL: $hubURL,
                certPinSHA256: $certPinSHA256,
                apiToken: $apiToken,
                currentResolution: camera.lastResolution,
                onOpenQRScanner: {
                    showConnectionSheet = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        camera.pauseSession()
                        showQRScanner = true
                    }
                }
            )
        }
        .sheet(isPresented: $showQRScanner, onDismiss: {
            camera.resumeSession()
        }) {
            QRScannerSheetView { rawCode in
                handleScannedQRCode(rawCode)
            }
        }
        .sheet(isPresented: $showManualControls) {
            ManualCameraControlsSheet(
                camera: camera,
                focusStackEnabled: $focusStackEnabled
            )
        }
        .sheet(item: $pendingQRPairing) { payload in
            QRPairingConfirmSheetView(
                payload: payload,
                currentHubURL: hubURL,
                currentCertPin: certPinSHA256,
                hasActiveToken: !apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                onConfirm: {
                    pendingQRPairing = nil
                    applyConfirmedQRPairing(payload)
                },
                onCancel: {
                    pendingQRPairing = nil
                    sync.statusMessage = "QR pairing canceled"
                }
            )
        }
        .sheet(
            item: Binding(
                get: { (showConnectionSheet || pendingQRPairing != nil) ? nil : sync.pendingCertTrust },
                set: { newValue in
                    if newValue == nil, !showConnectionSheet, pendingQRPairing == nil, sync.pendingCertTrust != nil {
                        sync.rejectPendingCertificate()
                    }
                }
            )
        ) { pending in
            CertificateTrustSheetView(
                pending: pending,
                onTrust: { sync.approvePendingCertificate() },
                onReject: { sync.rejectPendingCertificate() }
            )
        }
        .sheet(isPresented: $showUploads) {
            PendingUploadsSheet(sync: sync, uploads: uploads)
        }
        .alert(
            "Photo problem",
            isPresented: Binding(get: { sync.captureProblem != nil }, set: { if !$0 { sync.captureProblem = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(sync.captureProblem ?? "")
        }
        .onChange(of: sync.liveViewEnabled) { _, enabled in camera.setLiveView(enabled: enabled) }
        .onChange(of: uploads.isSending) { _, sending in camera.setLiveViewSlowed(sending) }
        .onChange(of: camera.lastResolution) { _, resolution in sync.sendStatus(resolution: resolution) }
        .onChange(of: sync.wantsConnection, initial: true) { _, scanning in
            // The screen locking would stop the camera in the middle of a scan.
            UIApplication.shared.isIdleTimerDisabled = scanning
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: sync.appBecameActive()
            case .background: sync.appEnteredBackground()
            default: break
            }
        }
        .onAppear {
            camera.configure(mode: camera.sensorMode)
            sync.hubBaseURL = hubURL
            sync.sessionId = sessionId
            sync.onProjectChange = { sessionId = $0 }
            sync.pinnedCertSHA256 = certPinSHA256
            sync.onScheduledShutter = { shotId, skewMs, target in
                triggerShutterCapture(shotId: shotId, skewMs: skewMs, target: target)
            }
            sync.onRemoteTorchChange = { enabled in
                camera.setTorch(enabled: enabled)
            }
            camera.onLiveFrame = { jpeg in
                DispatchQueue.main.async { sync.sendLiveFrame(jpeg) }
            }
            sync.connectOnLaunch(resolution: camera.lastResolution)
        }
    }

    // MARK: - Subviews

    private var topHeaderBar: some View {
        HStack(spacing: 10) {
            Button {
                showConnectionSheet = true
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(sync.isConnected ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(sync.isConnected
                         ? (sync.studioScanName ?? "Studio")
                         : (sync.wantsConnection ? "Reconnecting…" : "Connect Studio"))
                        .font(.caption.bold())
                        .lineLimit(1)
                        .foregroundColor(.white)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.1))
                .clipShape(Capsule())
            }

            Spacer()

            Button {
                camera.pauseSession()
                showQRScanner = true
            } label: {
                Image(systemName: "qrcode.viewfinder")
                    .font(.body.bold())
                    .foregroundColor(.cyan)
                    .padding(8)
                    .background(Color.white.opacity(0.1))
                    .clipShape(Circle())
            }
            .accessibilityLabel("Scan Studio QR Code")

            Button {
                showManualControls = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.body.bold())
                    .foregroundColor(.white)
                    .padding(8)
                    .background(Color.white.opacity(0.1))
                    .clipShape(Circle())
            }
            .accessibilityLabel("Manual Camera Controls")
        }
    }

    private var bottomCaptureDock: some View {
        HStack(spacing: 16) {
            // Left: Focus Stack / AutoRig Sync Trigger
            VStack(spacing: 6) {
                Button {
                    focusStackEnabled.toggle()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.subheadline)
                        Text(focusStackEnabled ? "3× Stack" : "Single")
                            .font(.caption2.bold())
                    }
                    .frame(width: 72, height: 48)
                    .background(focusStackEnabled ? Color.cyan.opacity(0.25) : Color.white.opacity(0.08))
                    .foregroundColor(focusStackEnabled ? .cyan : .white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }

            Spacer()

            // Center: Big Tactile Shutter Button
            Button {
                triggerShutterCapture(shotId: nil, skewMs: 0, target: sync.captureTarget())
            } label: {
                ZStack {
                    Circle()
                        .stroke(sync.isConnected ? Color.cyan : (shutterLooksReady ? Color.orange : Color.gray), lineWidth: 4)
                        .frame(width: 74, height: 74)
                    Circle()
                        .fill(shutterLooksReady ? Color.white : Color.gray.opacity(0.5))
                        .frame(width: 60, height: 60)
                    if camera.isCapturingBracket || pipelineFull {
                        ProgressView()
                            .tint(.black)
                    }
                }
            }
            .disabled(!canCapture)
            .accessibilityLabel(focusStackEnabled ? "Capture 3× Focus Stack" : "Capture 48MP Photo")

            Spacer()

            // Right: opens the Studio / AutoRig menu. It never takes a photo.
            Button {
                showConnectionSheet = true
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: sync.isConnected ? "bolt.horizontal.circle.fill" : "wifi.exclamationmark")
                        .font(.subheadline)
                    Text(sync.isConnected ? "Rig Sync" : "Pair")
                        .font(.caption2.bold())
                }
                .frame(width: 72, height: 48)
                .background(sync.isConnected ? Color.green.opacity(0.22) : Color.orange.opacity(0.22))
                .foregroundColor(sync.isConnected ? .green : .orange)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .accessibilityLabel(sync.isConnected
                ? "Open Rig Sync and Studio Connection menu"
                : "Pair with OrbitScan Studio")
        }
        .padding(.vertical, 6)
    }

    // MARK: - Helpers

    private var lockSummaryLabel: String {
        var parts: [String] = []
        if camera.exposureLocked { parts.append("AE") }
        if camera.focusLocked { parts.append("AF") }
        if camera.whiteBalanceLocked { parts.append("WB") }
        return parts.joined(separator: "/") + " LOCKED"
    }

    private var exposureSummaryText: String {
        let denom = max(1, Int((1.0 / max(0.0001, camera.currentShutterSeconds)).rounded()))
        return String(format: "ISO %.0f · 1/%ds · F %.2f", camera.currentISO, denom, camera.currentLensPosition)
    }

    /// Flash and vibrate. Runs only once the camera is really taking the photo.
    private func photoStarted() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(.easeOut(duration: 0.12)) { shutterFlash = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            withAnimation(.easeIn(duration: 0.16)) { shutterFlash = false }
        }
    }

    /// `shotId` is Studio's name for a remote shot. Photos taken here get the camera's next number.
    private func triggerShutterCapture(shotId: String?, skewMs: Double, target: CaptureTarget) {
        if focusStackEnabled {
            camera.captureFocusBracket(shotId: shotId, started: photoStarted) { name, imgs in
                guard let name, let first = imgs.first else {
                    photoNotTaken()
                    return
                }
                if imgs.count >= 2 {
                    sync.uploadFocusBracket(images: imgs, shotId: name, target: target)
                } else {
                    // Nothing to stack (fixed-focus camera, or the other shots failed): keep it as a normal photo.
                    let payload = CapturedPhotoPayload(
                        imageData: first, fileExtension: "heic", mimeType: "image/heic",
                        depthBin: nil, depthMeta: nil, motionMeta: nil, cameraMeta: nil
                    )
                    sync.uploadCapture(payload: payload, shotId: name, skewMs: skewMs, target: target)
                }
            }
        } else {
            camera.captureFullResolutionPhoto(shotId: shotId, started: photoStarted) { name, payload in
                guard let name, let payload else {
                    photoNotTaken()
                    return
                }
                sync.uploadCapture(payload: payload, shotId: name, skewMs: skewMs, target: target)
            }
        }
    }

    /// Say clearly that there is no photo.
    private func photoNotTaken() {
        DispatchQueue.main.async {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            sync.statusMessage = "Photo not taken. \(camera.lastStatus)"
        }
    }

    private func handleScannedQRCode(_ rawCode: String) {
        guard let parsed = PairingPayload.parse(rawCode) else {
            sync.statusMessage = "Rejected QR: HTTPS local LAN Studio URL required"
            return
        }
        // Delay slightly so QRScannerSheet finishes dismissing before presenting the confirmation sheet
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            pendingQRPairing = parsed
        }
    }

    private func applyConfirmedQRPairing(_ parsed: PairingPayload) {
        let prevBase = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isHostChange = !prevBase.isEmpty && prevBase != parsed.hubBaseURL.lowercased()
        if isHostChange {
            // Never carry an API token across different Studio hosts
            apiToken = ""
            sync.apiToken = ""
        }

        hubURL = parsed.hubBaseURL
        sync.hubBaseURL = parsed.hubBaseURL
        if let pin = parsed.certPinSHA256, !pin.isEmpty {
            certPinSHA256 = pin
            sync.pinnedCertSHA256 = pin
        } else if isHostChange {
            certPinSHA256 = ""
            sync.pinnedCertSHA256 = ""
        }
        sync.apiToken = apiToken

        if let scannedSession = parsed.sessionId, !scannedSession.isEmpty {
            sessionId = scannedSession
            sync.sessionId = scannedSession
        }
        // A bench QR code has no scan in it: Studio says which project is open.
        sync.connectToHub(resolution: camera.lastResolution)
    }
}
