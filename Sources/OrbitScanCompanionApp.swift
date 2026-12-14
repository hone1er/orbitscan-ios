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

struct ContentView: View {
    @StateObject private var camera = PrecisionCameraController()
    @StateObject private var sync = OrbitSyncManager()
    @StateObject private var discovery = StudioDiscoveryManager()

    @AppStorage("orbitscan.hubURL") private var hubURL = "https://orbitscan-studio.local:8443"
    @AppStorage("orbitscan.sessionId") private var sessionId = ""
    @AppStorage("orbitscan.certPinSHA256") private var certPinSHA256 = ""
    @State private var apiToken = ""

    @State private var focusStackEnabled = false
    @State private var localShotCounter = 0
    @State private var showConnectionSheet = false
    @State private var showQRScanner = false
    @State private var showManualControls = false
    @State private var pendingQRPairing: PairingPayload?
    @State private var shutterFlash = false

    private var allLocked: Bool {
        camera.exposureLocked && camera.focusLocked && camera.whiteBalanceLocked
    }

    private var displayedFrameCount: Int {
        max(sync.shotsUploaded, sync.sessionFrameCount)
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
                            Text("\(displayedFrameCount)")
                                .font(.title3.bold().monospacedDigit())
                                .foregroundColor(.white)
                            Text("SHOTS")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.cyan)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    Spacer()

                    // Bottom HUD: Bubble Level + Quick Lock / Torch
                    HStack(alignment: .bottom) {
                        LevelIndicatorOverlay(motion: camera.motion)

                        Spacer()

                        HStack(spacing: 8) {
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
                sessionId: $sessionId,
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
        .onAppear {
            camera.configure(mode: camera.sensorMode)
            sync.hubBaseURL = hubURL
            sync.sessionId = sessionId
            sync.pinnedCertSHA256 = certPinSHA256
            sync.onScheduledShutter = { shotId, skewMs in
                triggerShutterCapture(shotId: shotId, skewMs: skewMs)
            }
            sync.onRemoteTorchChange = { enabled in
                camera.setTorch(enabled: enabled)
            }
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
                         ? String(format: "Studio · %.0fms", sync.rttMs)
                         : "Connect Studio")
                        .font(.caption.bold().monospacedDigit())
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
                localShotCounter += 1
                let shotId = String(format: "shot_%03d", localShotCounter)
                triggerShutterCapture(shotId: shotId, skewMs: 0)
            } label: {
                ZStack {
                    Circle()
                        .stroke(sync.isConnected ? Color.cyan : Color.gray, lineWidth: 4)
                        .frame(width: 74, height: 74)
                    Circle()
                        .fill(sync.isConnected ? Color.white : Color.gray.opacity(0.5))
                        .frame(width: 60, height: 60)
                    if camera.isCapturingBracket {
                        ProgressView()
                            .tint(.black)
                    }
                }
            }
            .disabled(!sync.isConnected || camera.isCapturingBracket)
            .accessibilityLabel(focusStackEnabled ? "Capture 3× Focus Stack" : "Capture 48MP Photo")

            Spacer()

            // Right: Synchronized Studio / AutoRig Trigger
            Button {
                if sync.isConnected {
                    sync.triggerCapture(leadMs: 90)
                } else {
                    showConnectionSheet = true
                }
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

    private func triggerShutterCapture(shotId: String, skewMs: Double) {
        DispatchQueue.main.async {
            let haptic = UIImpactFeedbackGenerator(style: .medium)
            haptic.impactOccurred()
            withAnimation(.easeOut(duration: 0.12)) { shutterFlash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                withAnimation(.easeIn(duration: 0.16)) { shutterFlash = false }
            }
        }

        if focusStackEnabled {
            camera.captureFocusBracket { imgs in
                sync.uploadFocusBracket(images: imgs, shotId: shotId)
            }
        } else {
            camera.captureFullResolutionPhoto { payload in
                guard let payload = payload else { return }
                sync.uploadCapture(payload: payload, shotId: shotId, skewMs: skewMs)
            }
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
            sync.connectToHub(resolution: camera.lastResolution)
        } else {
            // Bench QR (no session parameter): fetch active sessions and open Connection Sheet
            sync.fetchSessions { sessions in
                if let first = sessions.first {
                    sessionId = first.id
                    sync.sessionId = first.id
                }
                showConnectionSheet = true
            }
        }
    }
}
