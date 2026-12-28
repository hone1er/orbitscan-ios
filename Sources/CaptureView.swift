// SPDX-License-Identifier: MPL-2.0
import AVFoundation
import SwiftUI
import UIKit

struct CameraPreviewView: UIViewRepresentable {
    let camera: PrecisionCameraController

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.camera = camera
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {}

    static func dismantleUIView(_ uiView: PreviewUIView, coordinator: ()) {
        uiView.camera?.detachPreviewLayer(uiView.previewLayer)
    }

    final class PreviewUIView: UIView {
        weak var camera: PrecisionCameraController?

        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        /// iOS knows which way to turn the picture only once the layer is in a window.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { camera?.attachPreviewLayer(previewLayer) }
        }
    }
}

/// The camera: live picture, shutter, and what to photograph next.
struct CaptureView: View {
    @ObservedObject var camera: PrecisionCameraController
    @ObservedObject var sync: OrbitSyncManager
    @ObservedObject var uploads: UploadQueue
    @ObservedObject var store: StudioStore
    @ObservedObject var link: StudioLink
    let onDone: () -> Void

    @AppStorage("orbitscan.focusStack") private var focusStackEnabled = false
    @State private var showManualControls = false
    @State private var shutterFlash = false
    @State private var showUploads = false
    @State private var photoNote: StudioStore.PhotoNote?
    @State private var notice: CameraNotice?
    @State private var lastLens: CameraLens?
    /// The lens's zoom when the fingers touched down.
    @State private var pinchStart: Double?
    @State private var showZoomReadout = false
    @State private var zoomReadoutTimer: Task<Void, Never>?
    @State private var focusTap: FocusTap?

    private struct FocusTap: Equatable {
        let id = UUID()
        let point: CGPoint
    }

    private var allLocked: Bool {
        camera.exposureLocked && camera.focusLocked && camera.whiteBalanceLocked
    }

    /// Photos can be taken while Studio is away: they are saved here and sent later.
    private var canCapture: Bool {
        !sync.sessionId.isEmpty && !camera.isCapturingBracket && !camera.isContinuousSweepActive && !camera.isShutterBusy && !camera.isSwitchingLens
    }

    /// The shutter's look. Unlike `canCapture` it ignores the short exposure, so fast taps do not make it blink.
    private var shutterLooksReady: Bool {
        !sync.sessionId.isEmpty && !camera.isCapturingBracket && !camera.isContinuousSweepActive && !pipelineFull
    }

    private var pipelineFull: Bool {
        camera.inFlightCaptureCount >= PrecisionCameraController.maxInFlightCaptures
    }

    /// Photos taken but not on the Mac yet: still being saved, or waiting to be sent.
    private var unsentCount: Int {
        camera.inFlightCaptureCount + uploads.items.count
    }

    /// The open project, once Studio has sent it.
    private var project: ProjectDetail? {
        store.project.flatMap { $0.id == sync.sessionId ? $0 : nil }
    }

    /// What can be controlled from Studio, so it shows the same as this screen.
    private struct RemoteControls: Equatable {
        let torchEnabled: Bool
        let torchAvailable: Bool
        let zoom: Double
        let stops: [Double]
        let sensorMode: String
        let trueDepthAvailable: Bool
        let aeWbLocked: Bool
        let focusSupported: Bool
        let exposureBiasSupported: Bool
        let focusLocked: Bool
        let focusBusy: Bool
        let focusSource: String
        let lockedFocusPos: Double?
        let exposureBias: Double
    }

    private var remoteControls: RemoteControls {
        RemoteControls(
            torchEnabled: camera.torchEnabled,
            torchAvailable: camera.torchAvailable,
            zoom: camera.zoomFactor,
            stops: camera.zoomStops.map(\.zoom),
            sensorMode: camera.sensorMode.wireValue,
            trueDepthAvailable: camera.trueDepthAvailable,
            aeWbLocked: camera.aeWbLocked,
            focusSupported: camera.focusSupported,
            exposureBiasSupported: camera.exposureBiasSupported,
            focusLocked: camera.focusLocked,
            focusBusy: camera.isFocusingForCalibration,
            focusSource: camera.focusSource,
            lockedFocusPos: camera.focusLocked ? (Double(camera.currentLensPosition) * 100.0).rounded() / 100.0 : nil,
            exposureBias: (Double(camera.currentExposureBias) * 100.0).rounded() / 100.0
        )
    }

    private func sendRemoteControls() {
        let now = remoteControls
        sync.sendCameraState(
            resolution: camera.lastResolution,
            torchEnabled: now.torchEnabled,
            torchAvailable: now.torchAvailable,
            zoomFactor: now.zoom,
            zoomStops: now.stops,
            sensorMode: now.sensorMode,
            trueDepthAvailable: now.trueDepthAvailable,
            aeWbLocked: now.aeWbLocked,
            focusSupported: now.focusSupported,
            exposureBiasSupported: now.exposureBiasSupported,
            focusLocked: now.focusLocked,
            focusBusy: now.focusBusy,
            focusSource: now.focusSource,
            focusPosition: now.lockedFocusPos,
            exposureBias: now.exposureBias
        )
    }

    private func handleAutoScanRingLock(_ status: AutoScanState.Status?) {
        switch status {
        case .running:
            camera.lockExposureAndWhiteBalanceForRing()
        case .waitingForArm:
            break
        default:
            camera.unlockRingExposureAndWhiteBalance()
        }
    }

    /// Changes when the camera shows another project, or Studio says what is in this one.
    private var framingKey: [String?] { [sync.sessionId, project?.matPreset] }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            let layout = isLandscape ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(spacing: 8))
            // One layout for both directions, so the live picture is not rebuilt when the phone turns.
            layout {
                if !isLandscape { topHeaderBar }
                viewfinder(isLandscape: isLandscape)
                if isLandscape {
                    landscapeRail
                } else {
                    guidance
                    statusRow
                    bottomCaptureDock
                }
            }
            .padding(.horizontal, isLandscape ? 4 : 12)
            .padding(.vertical, 8)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color.black.ignoresSafeArea())
        .sheet(isPresented: $showManualControls) {
            ManualCameraControlsSheet(
                camera: camera,
                focusStackEnabled: $focusStackEnabled,
                isXL: project?.matPreset == "xl_450"
            )
        }
        .sheet(isPresented: $showUploads) {
            PendingUploadsSheet(sync: sync, uploads: uploads, inFlightCount: camera.inFlightCaptureCount)
        }
        .onChange(of: sync.liveViewEnabled, initial: true) { _, enabled in camera.setLiveView(enabled: enabled) }
        .onChange(of: uploads.isSending) { _, sending in camera.setLiveViewSlowed(sending) }
        .onChange(of: camera.lastResolution, initial: true) { _, resolution in sync.sendStatus(resolution: resolution) }
        .onChange(of: link.isScannerActive) { _, scanning in
            // Only one of the camera and the QR scanner can use the lens.
            if scanning { camera.pauseSession() } else { camera.resumeSession() }
        }
        .onChange(of: remoteControls) { sendRemoteControls() }
        .onChange(of: store.lastPhotoNote) { _, note in showPhotoNote(note) }
        .onChange(of: framingKey, initial: true) {
            camera.showProject(
                id: sync.sessionId, matPreset: project?.matPreset, hasPhotos: project?.photos.isEmpty == false
            )
        }
        .onChange(of: camera.isSwitchingLens, initial: true) { _, switching in
            guard !switching else { return }
            if let lastLens, lastLens != camera.activeLens, sync.sessionFrameCount > 0 {
                showNotice(CameraNotice(text: "Switched lens — keep one zoom per scan for best accuracy."))
            }
            lastLens = camera.activeLens
        }
        .onChange(of: camera.notice) { _, notice in if let notice { showNotice(notice) } }
        .onChange(of: store.autoScan?.status, initial: true) { _, status in
            handleAutoScanRingLock(status)
        }
        .onChange(of: sync.sessionId) { _, _ in
            camera.stopContinuousSweep(reason: .sessionChanged)
            camera.unlockRingExposureAndWhiteBalance()
        }
        .onDisappear {
            camera.stopContinuousSweep(reason: .cameraClosed)
            sync.stopContinuousSweep(reason: .cameraClosed)
            camera.unlockRingExposureAndWhiteBalance()
        }
        .onAppear {
            let syncRef = sync
            let uploadsRef = uploads
            camera.clockOffsetProvider = { [weak syncRef] in
                syncRef?.currentClockOffsetMs ?? 0
            }
            sync.onScheduledShutter = { shotId, skewMs, target in
                triggerShutterCapture(shotId: shotId, skewMs: skewMs, target: target)
            }
            sync.onSetCaptureProfile = { command in
                camera.applyCaptureProfile(command)
                sendRemoteControls()
            }
            sync.onCapturePhotoRequest = { request, skewMs, target in
                triggerShutterCapture(shotId: request.shotId, skewMs: skewMs, target: target, remoteMeta: request)
            }
            camera.onThermalAbort = { [weak syncRef] reason in
                syncRef?.sendThermalAbortNotice(reason: reason)
            }
            sync.onStartContinuousSweep = { config, target in
                camera.startContinuousSweep(
                    config: config,
                    target: target,
                    pendingUploadCount: { [weak uploadsRef] in uploadsRef?.safePendingCount ?? 0 },
                    onFrame: { shotId, payload, frameTarget, cfg in
                        sync.uploadCapture(
                            payload: payload,
                            shotId: shotId,
                            skewMs: 0,
                            target: frameTarget,
                            sweepId: cfg.sweepId,
                            ringIndex: cfg.ringIndex,
                            armDeg: cfg.armDeg
                        )
                    },
                    onEnded: { sweepId, reason in
                        sync.notifyContinuousSweepEnded(sweepId: sweepId, reason: reason)
                    }
                )
            }
            sync.onStopContinuousSweep = { _, reason in
                camera.stopContinuousSweep(reason: reason)
            }
            // Studio shows its own guess until the real state comes back, also when the camera refuses.
            sync.onRemoteTorchChange = { enabled in
                camera.setTorch(enabled: enabled)
                sendRemoteControls()
            }
            sync.onRemoteZoomChange = { zoom in
                camera.setRemoteZoom(zoom)
                sendRemoteControls()
            }
            sync.onRemoteFocusChange = { cmd in
                camera.applyRemoteFocus(cmd) { pos, locked, source in
                    sync.sendFocusComplete(lensPosition: pos, locked: locked, source: source)
                    sendRemoteControls()
                }
            }
            sync.onRemoteExposureBiasChange = { ev in
                camera.applyRemoteExposureBias(ev)
                sendRemoteControls()
            }
            camera.onLiveFrame = { jpeg in
                DispatchQueue.main.async { sync.sendLiveFrame(jpeg) }
            }
            sync.cameraIsOpen = true
            sendRemoteControls()
        }
    }

    // MARK: - Subviews

    private func viewfinder(isLandscape: Bool) -> some View {
        ZStack {
            CameraPreviewView(camera: camera)
                .accessibilityLabel("Live picture")
            gestureLayer
            if let focusTap {
                FocusRing().position(focusTap.point).id(focusTap.id)
            }
            if shutterFlash {
                Color.white.opacity(0.45)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
            Group {
                if isLandscape { landscapeHUD } else { portraitHUD }
            }
            .padding(isLandscape ? 10 : 12)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(sync.isConnected ? Color.cyan : Color.white.opacity(0.2), lineWidth: 2)
                .allowsHitTesting(false)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Under the buttons, so they always win. Covers exactly the preview, so a touch needs no conversion.
    private var gestureLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture().onEnded { tap in
                    if camera.focusAndExpose(atLayerPoint: tap.location) { focusTap = FocusTap(point: tap.location) }
                }
            )
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { pinch in
                        guard !camera.isCapturingBracket else { return }
                        let start = pinchStart ?? camera.currentLensZoom
                        pinchStart = start
                        camera.setLensZoom(start * pinch.magnification)
                        zoomReadoutTimer?.cancel()
                        showZoomReadout = true
                    }
                    .onEnded { _ in
                        if pinchStart != nil { camera.rememberZoomByHand() }
                        pinchStart = nil
                        zoomReadoutTimer = Task {
                            try? await Task.sleep(for: .seconds(1.2))
                            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.3)) { showZoomReadout = false } }
                        }
                    }
            )
            .accessibilityHidden(true)
    }

    private var portraitHUD: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    captureBadges(isCompact: false)
                    coveragePill
                }
                Spacer()
                counterPill
            }
            Spacer(minLength: 0)
            noticeCapsule
            if let autoScan = activeAutoScan {
                autoScanBanner(autoScan, isLandscape: false)
            }
            zoomControls
            HStack(alignment: .bottom) {
                LevelIndicatorOverlay(motion: camera.motion)
                Spacer(minLength: 4)
                quickButtons(isCompact: false)
            }
        }
    }

    private var landscapeHUD: some View {
        VStack(spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                backButton
                studioButton
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) { captureBadges(isCompact: true) }
                    coveragePill
                }
                .padding(.top, 5)
                // A long project name is cut off before these are.
                .layoutPriority(1)
                Spacer(minLength: 4)
                counterPill.layoutPriority(1)
            }
            Spacer(minLength: 0)
            if let autoScan = activeAutoScan {
                if notice != nil { noticeCapsule }
                HStack(alignment: .bottom) {
                    autoScanBanner(autoScan, isLandscape: true)
                        .frame(maxWidth: 440, alignment: .leading)
                    Spacer(minLength: 8)
                }
            } else if notice != nil {
                noticeCapsule
            } else {
                guidanceCapsule
            }
            // The zoom buttons stay in the middle as long as both sides leave room for them.
            HStack(alignment: .bottom, spacing: 6) {
                LevelIndicatorOverlay(motion: camera.motion)
                    .frame(maxWidth: .infinity, alignment: .leading)
                zoomControls.layoutPriority(1)
                VStack(alignment: .trailing, spacing: 6) {
                    Text(exposureSummaryText)
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.cyan)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Capsule())
                    quickButtons(isCompact: true)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    /// Photo size, depth, and what is locked.
    @ViewBuilder
    private func captureBadges(isCompact: Bool) -> some View {
        let depthIsOn = camera.lidarAvailable && camera.depthCaptureEnabled
        let distance = camera.liveCenterDepthMeters.map { String(format: " %.2fm", $0) } ?? ""
        let size = CameraLabel.megapixels(camera.lastResolution)
        let sensor = camera.activeLens == .front ? "Depth" : "LiDAR"
        if isCompact {
            StatusBadgePill(icon: "camera.aperture", label: size, tint: .cyan)
            if depthIsOn {
                StatusBadgePill(icon: "cube.transparent", label: sensor + distance, tint: .green)
            }
        } else {
            let format = camera.useAppleProRAW && camera.proRAWSupported ? "ProRAW" : "HEIF"
            StatusBadgePill(
                icon: "camera.aperture",
                label: depthIsOn ? "\(size) · \(sensor)\(distance)" : "\(size) \(format)",
                tint: depthIsOn ? .green : .cyan
            )
        }
        if let problem = depthProblem {
            StatusBadgePill(icon: "cube.transparent", label: problem, tint: .gray)
        }
        if camera.exposureLocked || camera.focusLocked || camera.whiteBalanceLocked {
            StatusBadgePill(icon: "lock.fill", label: isCompact ? "LOCKED" : lockSummaryLabel, tint: .orange)
        }
    }

    /// Why there is no depth although this iPhone can measure it.
    private var depthProblem: String? {
        guard camera.depthHardwarePresent, !camera.isSwitchingLens else { return nil }
        if !camera.depthSupportedOnCurrentLens { return "LiDAR · 1×–2× only" }
        if camera.depthCaptureEnabled && !camera.lidarAvailable { return "LiDAR · not at \(CameraZoom.label(camera.zoomFactor))" }
        return nil
    }

    /// How much of the part is photographed, per camera height. Studio can tell only with the calibration mat.
    @ViewBuilder
    private var coveragePill: some View {
        if let project, project.usesMat {
            let cover = project.coverage
            Text(String(format: "L %.0f%% · M %.0f%% · H %.0f%%", cover.low, cover.middle, cover.high))
                .font(.caption2.bold().monospacedDigit())
                .foregroundColor(.white)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.45))
                .clipShape(Capsule())
                .accessibilityLabel(String(
                    format: "Photographed all around: low %.0f, middle %.0f, high %.0f percent", cover.low, cover.middle, cover.high
                ))
        }
    }

    private var counterPill: some View {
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

    /// Active turntable auto-scan state (running or waiting for manual arm adjustment).
    private var activeAutoScan: AutoScanState? {
        guard let state = store.autoScan, state.isActive else { return nil }
        return state
    }

    @ViewBuilder
    private func autoScanBanner(_ state: AutoScanState, isLandscape: Bool) -> some View {
        switch state.status {
        case .running:
            autoScanRunningPill(state, isLandscape: isLandscape)
        case .waitingForArm:
            autoScanWaitingCard(state, isLandscape: isLandscape)
        default:
            EmptyView()
        }
    }

    private func autoScanRunningPill(_ state: AutoScanState, isLandscape: Bool) -> some View {
        let isStopping = store.busy.contains(.stopAutoScan)
        let summary = state.runningSummary(includeTotal: true)
        return HStack(spacing: 10) {
            Circle()
                .fill(StudioTheme.green)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(summary)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .lineLimit(isLandscape ? 1 : 2)
                .minimumScaleFactor(0.8)
            if camera.ringLockActive {
                Label("AE/WB", systemImage: "lock.fill")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(StudioTheme.amber, in: Capsule())
                    .accessibilityLabel("Exposure and white balance locked for scan rings")
            }
            Spacer(minLength: 4)
            Button(role: .destructive) {
                Task { await store.stopAutoScan() }
            } label: {
                HStack(spacing: 4) {
                    if isStopping {
                        ProgressView().tint(.white)
                    } else {
                        Text("Stop")
                            .font(.subheadline.weight(.bold))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(StudioTheme.red.opacity(0.9), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isStopping)
            .accessibilityLabel("Stop turntable scan")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }

    private func autoScanWaitingCard(_ state: AutoScanState, isLandscape: Bool) -> some View {
        let isBusy = store.busy.contains(.autoScan)
        let isStopping = store.busy.contains(.stopAutoScan)
        let nextRing = state.ringIndex + 1
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle()
                    .fill(StudioTheme.amber)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text("Ring \(state.ringIndex) Done — Move Arm · \(state.capturedPhotos) photos")
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(state.armMoveGuidance)
                .font(.footnote)
                .foregroundStyle(Color.white.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    startNextRingButton(nextRing: nextRing, isBusy: isBusy, isStopping: isStopping)
                    finishAutoScanButton(state: state, isBusy: isBusy, isStopping: isStopping)
                    quietStopAutoScanButton(isStopping: isStopping)
                }
                VStack(alignment: .leading, spacing: 8) {
                    startNextRingButton(nextRing: nextRing, isBusy: isBusy, isStopping: isStopping)
                    HStack(spacing: 8) {
                        finishAutoScanButton(state: state, isBusy: isBusy, isStopping: isStopping)
                        quietStopAutoScanButton(isStopping: isStopping)
                    }
                }
            }
        }
        .padding(isLandscape ? 10 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(StudioTheme.amber.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(StudioTheme.amber.opacity(0.65), lineWidth: 1.5)
        )
        .accessibilityElement(children: .contain)
    }

    private func startNextRingButton(nextRing: Int, isBusy: Bool, isStopping: Bool) -> some View {
        Button {
            Task { await store.nextAutoScanRing() }
        } label: {
            HStack(spacing: 6) {
                if isBusy { ProgressView().tint(StudioTheme.inkOnCyan) }
                Text("Start Ring \(nextRing)")
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
            }
            .frame(minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .disabled(isBusy || isStopping)
        .accessibilityLabel("Start ring \(nextRing)")
    }

    private func finishAutoScanButton(state: AutoScanState, isBusy: Bool, isStopping: Bool) -> some View {
        Button {
            Task { await store.finishAutoScan(autoReconstruct: state.canBuildOnFinish) }
        } label: {
            Text(state.finishButtonTitle)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .frame(minHeight: 44)
        }
        .buttonStyle(.bordered)
        .tint(.white)
        .disabled(isBusy || isStopping)
        .accessibilityLabel(state.finishButtonTitle)
    }

    private func quietStopAutoScanButton(isStopping: Bool) -> some View {
        Button(role: .destructive) {
            Task { await store.stopAutoScan() }
        } label: {
            Group {
                if isStopping {
                    ProgressView().tint(StudioTheme.red)
                } else {
                    Text("Stop")
                        .font(.subheadline.weight(.semibold))
                }
            }
            .foregroundStyle(StudioTheme.red)
            .padding(.horizontal, 8)
            .frame(minHeight: 44)
        }
        .buttonStyle(.borderless)
        .disabled(isStopping)
        .accessibilityLabel("Stop turntable scan")
    }

    private var zoomControls: some View {
        VStack(spacing: 4) {
            if showZoomReadout {
                Text(CameraZoom.label(camera.zoomFactor))
                    .font(.headline.monospacedDigit())
                    .foregroundColor(.cyan)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.6))
                    .clipShape(Capsule())
                    .transition(.opacity)
                    .accessibilityHidden(true)
            }
            if camera.zoomStops.count > 1 {
                ZoomStrip(stops: camera.zoomStops, lens: camera.activeLens, zoom: camera.zoomFactor, onSelect: camera.select)
                    .disabled(camera.isCapturingBracket || camera.isSwitchingLens)
            }
        }
        .fixedSize()
    }

    private func quickButtons(isCompact: Bool) -> some View {
        HStack(spacing: 8) {
            if sync.isConnected && sync.studioSupportsLiveView {
                roundButton(
                    sync.liveViewEnabled ? "video.fill" : "video.slash.fill", tint: sync.liveViewEnabled ? .red : .white
                ) { sync.setLiveView(enabled: !sync.liveViewEnabled) }
                    .accessibilityLabel(sync.liveViewEnabled ? "Stop live view on Mac" : "Start live view on Mac")
            }
            if camera.torchAvailable {
                roundButton(
                    camera.torchEnabled ? "flashlight.on.fill" : "flashlight.off.fill", tint: camera.torchEnabled ? .yellow : .white
                ) { camera.setTorch(enabled: !camera.torchEnabled) }
                    .accessibilityLabel(camera.torchEnabled ? "Turn off camera light" : "Turn on camera light")
            }
            Button {
                camera.toggleHardwareLock()
            } label: {
                Label(allLocked ? "Locked" : (isCompact ? "Lock" : "Lock AE/AF"), systemImage: allLocked ? "lock.fill" : "lock.open")
                    .font(.caption.bold())
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundColor(allLocked ? .black : .white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(allLocked ? Color.orange : Color.black.opacity(0.55))
                    .clipShape(Capsule())
            }
            .accessibilityLabel(allLocked ? "Unlock focus, exposure and white balance" : "Lock focus, exposure and white balance")
        }
    }

    private func roundButton(_ icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.subheadline.bold())
                .foregroundColor(tint)
                .frame(width: 36, height: 36)
                .background(.ultraThinMaterial)
                .clipShape(Circle())
        }
    }

    private var topHeaderBar: some View {
        HStack(spacing: 10) {
            backButton
            studioButton
            Spacer()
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
            .accessibilityLabel("Camera Settings")
        }
    }

    private var backButton: some View {
        Button(action: onDone) {
            Image(systemName: "chevron.left")
                .font(.body.bold())
                .foregroundColor(.white)
                .frame(width: 36, height: 36)
                .background(.ultraThinMaterial)
                .clipShape(Circle())
        }
        .disabled(camera.isCapturingBracket)
        .accessibilityLabel("Done taking photos")
    }

    private var studioButton: some View {
        Button {
            link.openConnection()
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
            .frame(height: 36)
            .background(.ultraThinMaterial)
            .clipShape(Capsule())
        }
    }

    /// What to photograph next, replaced for a moment by a photo that has to be taken again.
    private var guidanceText: (text: String, isProblem: Bool)? {
        if let photoNote {
            let reason = photoNote.reason?.trimmingCharacters(in: CharacterSet(charactersIn: ". ")) ?? ""
            return ("\(reason.isEmpty ? "That photo is blurry" : reason). Take it again.", true)
        }
        return project.map { ($0.photoAdvice, false) }
    }

    private var guidance: some View {
        Group {
            if let guidanceText {
                if guidanceText.isProblem {
                    Label(guidanceText.text, systemImage: "exclamationmark.triangle.fill").foregroundColor(.orange)
                } else {
                    Text(guidanceText.text).foregroundColor(.white)
                }
            }
        }
        .font(.subheadline)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("guidance")
    }

    /// Lying on its side there is no room for two rows: the advice comes first, then the status.
    private var guidanceCapsule: some View {
        capsule(guidanceText?.text ?? sync.statusMessage, color: guidanceText?.isProblem == true ? .orange : .white)
            .accessibilityIdentifier("guidance")
    }

    @ViewBuilder
    private var noticeCapsule: some View {
        if let notice {
            capsule(notice.text, color: .orange)
                .transition(.opacity)
        }
    }

    private func capsule(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundColor(color)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.55))
            .clipShape(Capsule())
            .allowsHitTesting(false)
    }

    private var statusRow: some View {
        HStack {
            Text(sync.statusMessage)
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer()
            Text(exposureSummaryText)
                .font(.caption2.monospacedDigit())
                .foregroundColor(.cyan.opacity(0.9))
                .lineLimit(1)
                .layoutPriority(1)
        }
        .padding(.horizontal, 4)
    }

    private var bottomCaptureDock: some View {
        HStack(spacing: 16) {
            stackButton
            Spacer()
            shutterButton
            Spacer()
            rigButton
        }
        .padding(.vertical, 6)
    }

    /// The same controls for the thumb when the phone lies on its side.
    private var landscapeRail: some View {
        VStack(spacing: 8) {
            Button {
                showManualControls = true
            } label: {
                dockLabel("Settings", icon: "slider.horizontal.3", height: 44, fill: Color.white.opacity(0.08), tint: .white)
            }
            .accessibilityLabel("Camera Settings")
            stackButton
            Spacer(minLength: 0)
            shutterButton
            Spacer(minLength: 0)
            rigButton
            // As tall as the button above, so the shutter sits in the middle.
            Color.clear.frame(width: 72, height: 44).layoutPriority(-1)
        }
        .frame(width: 88)
    }

    private func dockLabel(_ text: String, icon: String, height: CGFloat, fill: Color, tint: Color) -> some View {
        VStack(spacing: 2) {
            Image(systemName: icon)
                .font(.subheadline)
            Text(text)
                .font(.caption2.bold())
        }
        .frame(width: 72, height: height)
        .background(fill)
        .foregroundColor(tint)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var stackButton: some View {
        Button {
            focusStackEnabled.toggle()
        } label: {
            dockLabel(
                focusStackEnabled ? "3× Stack" : "Single", icon: "square.stack.3d.up.fill", height: 44,
                fill: focusStackEnabled ? Color.cyan.opacity(0.25) : Color.white.opacity(0.08),
                tint: focusStackEnabled ? .cyan : .white
            )
        }
    }

    private var shutterButton: some View {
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
                        .tint(.white)
                }
            }
        }
        .disabled(!canCapture)
        .accessibilityLabel(focusStackEnabled ? "Capture 3× Focus Stack" : "Capture Photo")
    }

    /// Opens the Studio / AutoRig menu. It never takes a photo.
    private var rigButton: some View {
        Button {
            link.openConnection()
        } label: {
            dockLabel(
                sync.isConnected ? "Rig Sync" : "Pair",
                icon: sync.isConnected ? "bolt.horizontal.circle.fill" : "wifi.exclamationmark", height: 44,
                fill: sync.isConnected ? Color.green.opacity(0.22) : Color.orange.opacity(0.22),
                tint: sync.isConnected ? .green : .orange
            )
        }
        .accessibilityLabel(sync.isConnected
            ? "Open Rig Sync and Studio Connection menu"
            : "Pair with OrbitScan Studio")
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

    private func showNotice(_ new: CameraNotice) {
        withAnimation(.easeOut(duration: 0.15)) { notice = new }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if notice == new { withAnimation(.easeOut(duration: 0.3)) { notice = nil } }
        }
    }

    private func showPhotoNote(_ note: StudioStore.PhotoNote?) {
        guard let note, note.isRejected else {
            photoNote = nil
            return
        }
        photoNote = note
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if photoNote == note { photoNote = nil }
        }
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
    private func triggerShutterCapture(
        shotId: String?,
        skewMs: Double,
        target: CaptureTarget,
        remoteMeta: RemoteCaptureRequest? = nil
    ) {
        let syncRef = sync
        let onExposed: (() -> Void)? = shotId.map { remoteId in
            { [weak syncRef] in syncRef?.sendShutterCaptured(shotId: remoteId) }
        }
        if focusStackEnabled && remoteMeta == nil {
            camera.captureFocusBracket(shotId: shotId, started: photoStarted, exposed: onExposed) { name, imgs in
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
            let runCapture = {
                camera.captureFullResolutionPhoto(shotId: shotId, remoteMeta: remoteMeta, started: photoStarted, exposed: onExposed) { name, payload in
                    guard let name, let payload else {
                        photoNotTaken()
                        return
                    }
                    sync.uploadCapture(payload: payload, shotId: name, skewMs: skewMs, target: target)
                }
            }
            if remoteMeta?.refocusSweep == true {
                camera.focusOnPlatter(forCalibration: false) { _ in runCapture() }
            } else {
                runCapture()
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
}
