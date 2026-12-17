// SPDX-License-Identifier: MPL-2.0
import AVFoundation
import CoreImage
import CoreMotion
import CoreVideo
import Foundation
import ImageIO
import UIKit
import os

enum CaptureSensorMode: String, CaseIterable, Identifiable {
    case rear48MP = "Rear 48MP + LiDAR"
    case frontTrueDepth = "Front TrueDepth IR"

    var id: String { rawValue }
}

/// Device orientation and gravity vector captured from CoreMotion for photogrammetry alignment.
struct MotionTelemetry: Equatable {
    var gravityX: Double = 0
    var gravityY: Double = 0
    var gravityZ: Double = -1
    var pitchDeg: Double = 0
    var rollDeg: Double = 0
    var yawDeg: Double = 0
    var tiltElevationDeg: Int = 0

    /// True when the phone roll is within ±2.5° of level.
    var isRollLevel: Bool {
        abs(rollDeg) <= 2.5
    }

    func toJSONDictionary() -> [String: Any] {
        [
            "gravity": [
                round(gravityX * 10_000) / 10_000,
                round(gravityY * 10_000) / 10_000,
                round(gravityZ * 10_000) / 10_000,
            ],
            "pitch_deg": round(pitchDeg * 100) / 100,
            "roll_deg": round(rollDeg * 100) / 100,
            "yaw_deg": round(yawDeg * 100) / 100,
            "tilt_elevation_deg": tiltElevationDeg,
        ]
    }

    func toJSONString() -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: toJSONDictionary()),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }
}

/// Snapshot of camera exposure, focus, white balance, and depth capability for frame metadata.
struct CameraCaptureMetadata {
    let iso: Float
    let shutterSeconds: Double
    let lensPosition: Float
    let sensorMode: String
    let isProRAW: Bool
    let lidarAvailable: Bool
    let resolution: String

    func toJSONString() -> String? {
        let dict: [String: Any] = [
            "iso": round(Double(iso) * 10) / 10,
            "shutter_s": round(shutterSeconds * 1_000_000) / 1_000_000,
            "focus_lens_position": round(Double(lensPosition) * 1000) / 1000,
            "sensor_mode": sensorMode,
            "pro_raw": isProRAW,
            "lidar_available": lidarAvailable,
            "resolution": resolution,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }
}

/// Result payload emitted after a full-resolution photo capture completes.
struct CapturedPhotoPayload {
    let imageData: Data
    let fileExtension: String
    let mimeType: String
    let depthBin: Data?
    let depthMeta: String?
    let motionMeta: String?
    let cameraMeta: String?
}

/// Native AVFoundation + CoreMotion camera controller supporting 48MP HEIF/ProRAW,
/// manual ISO/shutter/focus/white-balance lock, optional LiDAR/TrueDepth depth maps,
/// and 3-plane macro focus bracketing.
final class PrecisionCameraController: NSObject, ObservableObject {
    @Published var isRunning = false
    @Published var sensorMode: CaptureSensorMode = .rear48MP
    @Published var exposureLocked = false
    @Published var focusLocked = false
    @Published var whiteBalanceLocked = false
    @Published var proRAWSupported = false
    @Published var useAppleProRAW = false
    @Published var lidarAvailable = false
    /// Off by default: full-resolution photos give more surface detail, and the calibration mat gives the size.
    @Published var depthCaptureEnabled = UserDefaults.standard.bool(forKey: depthStorageKey) {
        didSet {
            UserDefaults.standard.set(depthCaptureEnabled, forKey: Self.depthStorageKey)
            updateResolution()
        }
    }
    private static let depthStorageKey = "org.orbitscan.ios.depthCapture.v1"
    @Published var liveCenterDepthMeters: Float?
    @Published var isCapturingBracket = false
    /// Photos the camera can work on at once: one exposing, the others being saved.
    static let maxInFlightCaptures = 4
    /// True while the sensor exposes a photo, or while `maxInFlightCaptures` photos are still being saved.
    @Published var isShutterBusy = false
    /// Photos taken but not handed over yet.
    @Published var inFlightCaptureCount = 0
    @Published var torchEnabled = false
    @Published var torchAvailable = false
    @Published var lastResolution = "--"
    @Published var lastStatus = "Idle"

    // Manual camera parameters (synchronized with active AVCaptureDevice)
    @Published var currentISO: Float = 100
    @Published var minISO: Float = 32
    @Published var maxISO: Float = 1600
    @Published var currentShutterSeconds: Double = 1.0 / 120.0
    @Published var minShutterSeconds: Double = 1.0 / 4000.0
    @Published var maxShutterSeconds: Double = 1.0 / 10.0
    @Published var currentLensPosition: Float = 0.5
    @Published var whiteBalanceTemperature: Float = 5200
    @Published var whiteBalanceTint: Float = 0

    // CoreMotion gravity & attitude telemetry
    @Published var motion = MotionTelemetry()

    var tiltElevationDeg: Int { motion.tiltElevationDeg }

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "org.orbitscan.ios.camera.session", qos: .userInitiated)
    /// Encodes photos and depth maps in order, so saving never holds up `sessionQueue` or the next photo.
    private let processingQueue = DispatchQueue(label: "org.orbitscan.ios.camera.processing", qos: .userInitiated)
    private let depthQueue = DispatchQueue(label: "org.orbitscan.ios.camera.depth", qos: .utility)
    private let photoOutput = AVCapturePhotoOutput()
    private let depthDataOutput = AVCaptureDepthDataOutput()
    private let motionManager = CMMotionManager()

    /// Receives small JPEG pictures for Studio's live view. Photos never go through this path.
    var onLiveFrame: ((Data) -> Void)?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let liveQueue = DispatchQueue(label: "org.orbitscan.ios.camera.live", qos: .utility)
    private let liveContext = CIContext(options: [.cacheIntermediates: false])
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var liveWanted = false        // sessionQueue
    private var liveInterval = 0.125      // liveQueue
    private var lastLiveFrameTime = 0.0   // liveQueue
    private var liveRotation = 90         // liveQueue

    private var activeDevice: AVCaptureDevice?
    private var fullPhotoDimensions: CMVideoDimensions?
    private var lastDepthSampleTime: CFTimeInterval = 0
    private var telemetryTimer: Timer?

    /// How the phone was held and set at the moment of the press.
    private struct CaptureSnapshot {
        let motion: MotionTelemetry
        let camera: CameraCaptureMetadata
    }

    private let pipeline = CapturePipeline<CaptureSnapshot>(maxInFlight: maxInFlightCaptures)
    /// Presses sent to `sessionQueue` and not yet accepted or refused. Main queue only.
    private var undecidedPresses = 0
    private static let logger = Logger(subsystem: "org.orbitscan.ios", category: "camera")

    override init() {
        super.init()
        pipeline.onChange = { [weak self] in
            DispatchQueue.main.async { self?.publishPipelineState() }
        }
        startMotionUpdates()
    }

    deinit {
        telemetryTimer?.invalidate()
        motionManager.stopDeviceMotionUpdates()
    }

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 0.06
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] dm, _ in
            guard let self = self, let dm = dm else { return }
            let g = dm.gravity
            let elev = Int(round(asin(min(1.0, max(0.0, abs(g.z)))) * 180.0 / .pi))
            let radToDeg = 180.0 / Double.pi
            self.motion = MotionTelemetry(
                gravityX: g.x,
                gravityY: g.y,
                gravityZ: g.z,
                pitchDeg: dm.attitude.pitch * radToDeg,
                rollDeg: dm.attitude.roll * radToDeg,
                yawDeg: dm.attitude.yaw * radToDeg,
                tiltElevationDeg: elev
            )
        }
    }

    func configure(mode: CaptureSensorMode) {
        DispatchQueue.main.async {
            self.sensorMode = mode
        }

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.session.beginConfiguration()
            self.session.sessionPreset = .photo

            for input in self.session.inputs {
                self.session.removeInput(input)
            }
            for output in self.session.outputs {
                self.session.removeOutput(output)
            }

            let device: AVCaptureDevice?
            var hasDepthHardware = false
            switch mode {
            case .rear48MP:
                if let lidarCam = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) {
                    device = lidarCam
                    hasDepthHardware = true
                } else {
                    device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    hasDepthHardware = false
                }
            case .frontTrueDepth:
                if let trueDepth = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) {
                    device = trueDepth
                    hasDepthHardware = true
                } else {
                    device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                    hasDepthHardware = false
                }
            }

            guard let cam = device, let input = try? AVCaptureDeviceInput(device: cam) else {
                self.session.commitConfiguration()
                DispatchQueue.main.async {
                    self.lastStatus = "Camera unavailable for \(mode.rawValue)"
                    self.lidarAvailable = false
                    self.isRunning = false
                }
                return
            }

            self.activeDevice = cam

            if self.session.canAddInput(input) {
                self.session.addInput(input)
            }

            var resolvedDimText = "--"
            var resolvedDimensions: CMVideoDimensions?
            var proRAWReady = false
            var photoDepthSupported = false

            if self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)

                // Must be raised before any capture requests `.quality`: the default ceiling is `.balanced`,
                // and AVFoundation throws (crashing the app) when a request exceeds it.
                self.photoOutput.maxPhotoQualityPrioritization = .quality

                if let maxDim = cam.activeFormat.supportedMaxPhotoDimensions.max(by: {
                    Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
                }) {
                    self.photoOutput.maxPhotoDimensions = maxDim
                    resolvedDimText = "\(maxDim.width)×\(maxDim.height)"
                    resolvedDimensions = maxDim
                }

                if self.photoOutput.isDepthDataDeliverySupported {
                    self.photoOutput.isDepthDataDeliveryEnabled = true
                    photoDepthSupported = true
                }

                if self.photoOutput.isAppleProRAWSupported {
                    self.photoOutput.isAppleProRAWEnabled = true
                    proRAWReady = true
                }
            }

            // Low-resolution pictures for Studio's live view. Idle until Studio asks for them.
            if self.session.canAddOutput(self.videoOutput) {
                self.session.addOutput(self.videoOutput)
                self.videoOutput.alwaysDiscardsLateVideoFrames = true
                self.videoOutput.automaticallyConfiguresOutputBufferDimensions = false
                self.videoOutput.deliversPreviewSizedOutputBuffers = true
                self.videoOutput.setSampleBufferDelegate(self, queue: self.liveQueue)
                self.videoOutput.connection(with: .video)?.isEnabled = self.liveWanted
            }

            // Optional live LiDAR / TrueDepth depth stream (gracefully skipped on non-Pro iPhones)
            if hasDepthHardware, self.session.canAddOutput(self.depthDataOutput) {
                self.session.addOutput(self.depthDataOutput)
                self.depthDataOutput.isFilteringEnabled = true
                self.depthDataOutput.setDelegate(self, callbackQueue: self.depthQueue)
                if let conn = self.depthDataOutput.connection(with: .depthData) {
                    conn.isEnabled = true
                }
            }

            self.enableFastCapture()
            self.session.commitConfiguration()

            let fmt = cam.activeFormat
            let minIsoVal = fmt.minISO
            let maxIsoVal = min(fmt.maxISO, 6400)
            let minExp = max(1.0 / 8000.0, CMTimeGetSeconds(fmt.minExposureDuration))
            let maxExp = min(0.5, CMTimeGetSeconds(fmt.maxExposureDuration))
            let hasTorch = cam.hasTorch && cam.isTorchAvailable

            if !self.session.isRunning {
                self.session.startRunning()
            }

            DispatchQueue.main.async {
                self.lastResolution = resolvedDimText
                self.proRAWSupported = proRAWReady
                if !proRAWReady {
                    self.useAppleProRAW = false
                }
                self.lidarAvailable = hasDepthHardware && photoDepthSupported
                self.fullPhotoDimensions = resolvedDimensions
                self.updateResolution()
                if !self.lidarAvailable {
                    self.liveCenterDepthMeters = nil
                }
                self.minISO = minIsoVal
                self.maxISO = max(minIsoVal + 1, maxIsoVal)
                self.minShutterSeconds = minExp
                self.maxShutterSeconds = max(minExp * 2, maxExp)
                self.torchAvailable = hasTorch
                self.torchEnabled = false
                self.exposureLocked = false
                self.focusLocked = false
                self.whiteBalanceLocked = false
                self.isRunning = self.session.isRunning
                self.lastStatus = self.lidarAvailable && self.depthCaptureEnabled
                    ? "Ready (\(self.lastResolution) + LiDAR)"
                    : "Ready (\(self.lastResolution))"
                self.rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: cam, previewLayer: nil)
                self.syncLiveCameraReadouts()
                self.startTelemetryTimer()
            }
        }
    }

    /// Turn on the iOS 17 fast shutter features this camera supports. Call before `commitConfiguration()`, once
    /// every output and photo option is set, because those change what is supported.
    /// Each feature needs the one before it, and turning on an unsupported one crashes the app.
    private func enableFastCapture() {
        if photoOutput.isZeroShutterLagSupported {
            photoOutput.isZeroShutterLagEnabled = true
        }
        if photoOutput.isResponsiveCaptureSupported {
            photoOutput.isResponsiveCaptureEnabled = true
        }
        if photoOutput.isFastCapturePrioritizationSupported {
            photoOutput.isFastCapturePrioritizationEnabled = true
        }
        let zeroLag = photoOutput.isZeroShutterLagEnabled
        let responsive = photoOutput.isResponsiveCaptureEnabled
        let fast = photoOutput.isFastCapturePrioritizationEnabled
        Self.logger.notice("Fast capture: zeroShutterLag=\(zeroLag) responsive=\(responsive) fastPrioritization=\(fast)")
    }

    /// Start or stop live view pictures without touching focus, exposure, or photo settings.
    func setLiveView(enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.liveWanted = enabled
            self.videoOutput.connection(with: .video)?.isEnabled = enabled
        }
    }

    /// Photos come first: send fewer live pictures while photos are uploading.
    func setLiveViewSlowed(_ slowed: Bool) {
        liveQueue.async { [weak self] in self?.liveInterval = slowed ? 0.4 : 0.125 }
    }

    /// Show the photo size the user will really get: iOS limits photos to 12 MP while a depth map is attached.
    private func updateResolution() {
        guard let full = fullPhotoDimensions else { return }
        let limited = lidarAvailable && depthCaptureEnabled && full.width > 4032
        lastResolution = limited ? "4032×3024" : "\(full.width)×\(full.height)"
    }

    /// Temporarily pause the main preview session (e.g. while the QR scanner sheet uses the camera).
    func pauseSession() {
        sessionQueue.async { [weak self] in
            guard let self = self, self.session.isRunning else { return }
            self.session.stopRunning()
            DispatchQueue.main.async {
                self.isRunning = false
            }
        }
    }

    /// Resume the main preview session after returning from an auxiliary camera sheet.
    func resumeSession() {
        sessionQueue.async { [weak self] in
            guard let self = self, !self.session.isRunning else { return }
            self.session.startRunning()
            DispatchQueue.main.async {
                self.isRunning = self.session.isRunning
            }
        }
    }

    private func startTelemetryTimer() {
        telemetryTimer?.invalidate()
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.syncLiveCameraReadouts()
        }
    }

    private func syncLiveCameraReadouts() {
        guard let dev = activeDevice else { return }
        if let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture {
            liveQueue.async { self.liveRotation = Int(angle.rounded()) }
        }
        if !exposureLocked {
            currentISO = max(minISO, min(maxISO, dev.iso))
            let dur = CMTimeGetSeconds(dev.exposureDuration)
            if dur.isFinite && dur > 0 {
                currentShutterSeconds = max(minShutterSeconds, min(maxShutterSeconds, dur))
            }
        }
        if !focusLocked {
            currentLensPosition = dev.lensPosition
        }
        if !whiteBalanceLocked {
            let gains = dev.deviceWhiteBalanceGains
            let clampedGains = clampedWhiteBalanceGains(gains, for: dev)
            let tt = dev.temperatureAndTintValues(for: clampedGains)
            if tt.temperature.isFinite {
                whiteBalanceTemperature = max(2500, min(9000, tt.temperature))
            }
            if tt.tint.isFinite {
                whiteBalanceTint = max(-100, min(100, tt.tint))
            }
        }
    }

    /// Lock or unlock focus, exposure, and white balance together so brightness and color never drift across turntable angles.
    func toggleHardwareLock() {
        guard let dev = activeDevice else { return }
        let shouldLock = !(exposureLocked && focusLocked && whiteBalanceLocked)
        do {
            try dev.lockForConfiguration()
            if dev.isFocusModeSupported(shouldLock ? .locked : .continuousAutoFocus) {
                dev.focusMode = shouldLock ? .locked : .continuousAutoFocus
                focusLocked = shouldLock
            }
            if dev.isExposureModeSupported(shouldLock ? .locked : .continuousAutoExposure) {
                dev.exposureMode = shouldLock ? .locked : .continuousAutoExposure
                exposureLocked = shouldLock
            }
            if dev.isWhiteBalanceModeSupported(shouldLock ? .locked : .continuousAutoWhiteBalance) {
                dev.whiteBalanceMode = shouldLock ? .locked : .continuousAutoWhiteBalance
                whiteBalanceLocked = shouldLock
            }
            dev.unlockForConfiguration()
            syncLiveCameraReadouts()
            lastStatus = shouldLock ? "AE / AF / WB Locked" : "Auto AE / AF / WB"
        } catch {
            lastStatus = "Lock error: \(error.localizedDescription)"
        }
    }

    /// Manually lock ISO and shutter duration for repeatable photogrammetry exposure.
    func applyManualExposure(iso: Float, shutterSeconds: Double) {
        guard let dev = activeDevice, dev.isExposureModeSupported(.custom) else { return }
        let clampedISO = max(dev.activeFormat.minISO, min(dev.activeFormat.maxISO, iso))
        let clampedDur = max(
            CMTimeGetSeconds(dev.activeFormat.minExposureDuration),
            min(CMTimeGetSeconds(dev.activeFormat.maxExposureDuration), shutterSeconds)
        )
        let durationTime = CMTimeMakeWithSeconds(clampedDur, preferredTimescale: 1_000_000)

        do {
            try dev.lockForConfiguration()
            dev.setExposureModeCustom(duration: durationTime, iso: clampedISO) { _ in
                DispatchQueue.main.async {
                    self.currentISO = clampedISO
                    self.currentShutterSeconds = clampedDur
                    self.exposureLocked = true
                    self.lastStatus = String(format: "Manual ISO %.0f · 1/%.0fs", clampedISO, max(1.0, 1.0 / clampedDur))
                }
            }
            dev.unlockForConfiguration()
        } catch {
            lastStatus = "Exposure error: \(error.localizedDescription)"
        }
    }

    /// Unlock exposure back to continuous auto-exposure.
    func unlockExposure() {
        guard let dev = activeDevice, dev.isExposureModeSupported(.continuousAutoExposure) else { return }
        do {
            try dev.lockForConfiguration()
            dev.exposureMode = .continuousAutoExposure
            dev.unlockForConfiguration()
            exposureLocked = false
            lastStatus = "Auto Exposure"
        } catch {
            lastStatus = "Exposure error: \(error.localizedDescription)"
        }
    }

    /// Manually lock focus lens position (0.0 near macro → 1.0 infinity).
    func applyManualFocus(lensPosition: Float) {
        guard let dev = activeDevice, dev.isLockingFocusWithCustomLensPositionSupported else { return }
        let clamped = max(0.0, min(1.0, lensPosition))
        do {
            try dev.lockForConfiguration()
            dev.setFocusModeLocked(lensPosition: clamped) { _ in
                DispatchQueue.main.async {
                    self.currentLensPosition = clamped
                    self.focusLocked = true
                    self.lastStatus = String(format: "Manual Focus %.2f", clamped)
                }
            }
            dev.unlockForConfiguration()
        } catch {
            lastStatus = "Focus error: \(error.localizedDescription)"
        }
    }

    /// Unlock focus back to continuous auto-focus.
    func unlockFocus() {
        guard let dev = activeDevice, dev.isFocusModeSupported(.continuousAutoFocus) else { return }
        do {
            try dev.lockForConfiguration()
            dev.focusMode = .continuousAutoFocus
            dev.unlockForConfiguration()
            focusLocked = false
            lastStatus = "Auto Focus"
        } catch {
            lastStatus = "Focus error: \(error.localizedDescription)"
        }
    }

    /// Manually lock white balance by Kelvin temperature and green-magenta tint.
    func applyManualWhiteBalance(temperature: Float, tint: Float) {
        guard let dev = activeDevice, dev.isWhiteBalanceModeSupported(.locked) else { return }
        let tt = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: temperature, tint: tint)
        let rawGains = dev.deviceWhiteBalanceGains(for: tt)
        let safeGains = clampedWhiteBalanceGains(rawGains, for: dev)
        do {
            try dev.lockForConfiguration()
            dev.setWhiteBalanceModeLocked(with: safeGains) { _ in
                DispatchQueue.main.async {
                    self.whiteBalanceTemperature = temperature
                    self.whiteBalanceTint = tint
                    self.whiteBalanceLocked = true
                    self.lastStatus = String(format: "WB Locked %.0fK", temperature)
                }
            }
            dev.unlockForConfiguration()
        } catch {
            lastStatus = "WB error: \(error.localizedDescription)"
        }
    }

    /// Unlock white balance back to continuous auto white balance.
    func unlockWhiteBalance() {
        guard let dev = activeDevice, dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) else { return }
        do {
            try dev.lockForConfiguration()
            dev.whiteBalanceMode = .continuousAutoWhiteBalance
            dev.unlockForConfiguration()
            whiteBalanceLocked = false
            lastStatus = "Auto White Balance"
        } catch {
            lastStatus = "WB error: \(error.localizedDescription)"
        }
    }

    /// Toggle or remotely set the rear LED torch (compatible with Studio's `set_torch` WS command).
    func setTorch(enabled: Bool) {
        guard let dev = activeDevice, dev.hasTorch, dev.isTorchAvailable else { return }
        do {
            try dev.lockForConfiguration()
            if enabled && dev.isTorchModeSupported(.on) {
                try dev.setTorchModeOn(level: 0.7)
                DispatchQueue.main.async { self.torchEnabled = true }
            } else {
                dev.torchMode = .off
                DispatchQueue.main.async { self.torchEnabled = false }
            }
            dev.unlockForConfiguration()
        } catch {
            DispatchQueue.main.async {
                self.lastStatus = "Torch error: \(error.localizedDescription)"
            }
        }
    }

    /// Capture a single full-resolution 48MP HEIF (or ProRAW pipeline HEIF) photo with optional LiDAR depth + motion telemetry.
    /// The next photo can be taken as soon as this one is exposed, while it is still being saved.
    /// `shotId` is the name Studio gave the shot; without one, an accepted photo gets the next number.
    /// `started` runs on the main queue only when the camera really takes the photo, never for a refused press.
    /// `completion` gets the name of the photo, and no payload when there is no photo.
    func captureFullResolutionPhoto(
        shotId: String? = nil,
        started: (() -> Void)? = nil,
        completion: @escaping (_ shotId: String?, _ payload: CapturedPhotoPayload?) -> Void
    ) {
        takePhoto(shotId: shotId, inBracket: false, started: started, completion: completion)
    }

    private func takePhoto(
        shotId: String?,
        inBracket: Bool,
        started: (() -> Void)?,
        completion: @escaping (_ shotId: String?, _ payload: CapturedPhotoPayload?) -> Void
    ) {
        let snapshot = CaptureSnapshot(
            motion: motion,
            camera: CameraCaptureMetadata(
                iso: currentISO,
                shutterSeconds: currentShutterSeconds,
                lensPosition: currentLensPosition,
                sensorMode: sensorMode.rawValue,
                isProRAW: useAppleProRAW && proRAWSupported,
                lidarAvailable: lidarAvailable,
                resolution: lastResolution
            )
        )
        // Close the shutter now, so a quick second tap waits for the answer to this one.
        onMain {
            self.undecidedPresses += 1
            self.publishPipelineState()
        }

        sessionQueue.async {
            let refusal = self.startPhoto(
                shotId: shotId, inBracket: inBracket, snapshot: snapshot, started: started, completion: completion
            )
            DispatchQueue.main.async {
                if let refusal { self.lastStatus = refusal }
                self.undecidedPresses -= 1
                self.publishPipelineState()
            }
            if refusal != nil { completion(nil, nil) }
        }
    }

    /// Runs on sessionQueue. Returns why the camera cannot take the photo, or nil when it is taking it.
    private func startPhoto(
        shotId: String?,
        inBracket: Bool,
        snapshot: CaptureSnapshot,
        started: (() -> Void)?,
        completion: @escaping (_ shotId: String?, _ payload: CapturedPhotoPayload?) -> Void
    ) -> String? {
        // capturePhoto(with:delegate:) throws when the camera is paused or interrupted.
        guard session.isRunning,
              let connection = photoOutput.connection(with: .video),
              connection.isEnabled, connection.isActive else {
            return "Camera not ready. Try again."
        }

        let settings = makePhotoSettings()
        // Accept last: from here on the photo is taken, so only real photos use a number.
        let accepted = pipeline.accept(
            photoID: settings.uniqueID, shotId: shotId, inBracket: inBracket, snapshot: snapshot
        ) { finished in
            if let problem = finished.problem {
                DispatchQueue.main.async { self.lastStatus = problem }
            }
            completion(finished.shotId, Self.payload(from: finished))
        }
        if case .failure(let refusal) = accepted { return refusal.message }

        if let started { DispatchQueue.main.async(execute: started) }
        photoOutput.capturePhoto(with: settings, delegate: self)
        return nil
    }

    private func makePhotoSettings() -> AVCapturePhotoSettings {
        let settings: AVCapturePhotoSettings
        let wantProRAW = useAppleProRAW && photoOutput.isAppleProRAWEnabled
        if wantProRAW,
           let rawType = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
               AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
           }) {
            // Capture Apple ProRAW alongside a full-res HEIC so Studio upload stays 100% format-compatible.
            settings = AVCapturePhotoSettings(
                rawPixelFormatType: rawType,
                processedFormat: [AVVideoCodecKey: AVVideoCodecType.hevc]
            )
        } else if photoOutput.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            settings = AVCapturePhotoSettings()
        }

        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        // `.quality` can hold the camera for seconds per photo, so use it only when the user asked for ProRAW.
        let wanted: AVCapturePhotoOutput.QualityPrioritization = wantProRAW ? .quality : .balanced
        let highest = photoOutput.maxPhotoQualityPrioritization
        settings.photoQualityPrioritization = wanted.rawValue <= highest.rawValue ? wanted : highest
        if depthCaptureEnabled && photoOutput.isDepthDataDeliveryEnabled {
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = true
        }
        return settings
    }

    /// Main queue only. Reads the pipeline here, so an older update can never replace a newer one.
    private func publishPipelineState() {
        let count = pipeline.inFlightCount
        let busy = undecidedPresses > 0 || pipeline.isShutterBusy
        if inFlightCaptureCount != count { inFlightCaptureCount = count }
        if isShutterBusy != busy { isShutterBusy = busy }
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// Capture a multi-plane 48MP macro focus bracket (near / mid / far) for zero-blur focus stacking.
    /// Waits until earlier photos are saved, then refuses other photos until the last plane is done.
    func captureFocusBracket(
        lensPositions: [Float] = [0.28, 0.48, 0.68],
        shotId: String? = nil,
        started: (() -> Void)? = nil,
        completion: @escaping (_ shotId: String?, _ images: [Data]) -> Void
    ) {
        // Remote shots arrive on another queue. Start on main, so the bracket's state changes stay in order.
        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                self.captureFocusBracket(
                    lensPositions: lensPositions, shotId: shotId, started: started, completion: completion
                )
            }
            return
        }
        guard let dev = activeDevice, dev.isLockingFocusWithCustomLensPositionSupported else {
            captureFullResolutionPhoto(shotId: shotId, started: started) { name, payload in
                completion(name, payload.map { [$0.imageData] } ?? [])
            }
            return
        }
        let reserved = pipeline.reserveForBracket { [weak self] in
            DispatchQueue.main.async {
                self?.runFocusBracket(
                    on: dev, lensPositions: lensPositions, shotId: shotId, started: started, completion: completion
                )
            }
        }
        guard reserved else {
            lastStatus = CapturePipeline<CaptureSnapshot>.Refusal.bracketRunning.message
            completion(nil, [])
            return
        }
        isCapturingBracket = true
        lastStatus = "Focus Bracketing (\(lensPositions.count)× 48MP)…"
    }

    /// Every step runs on the main queue.
    private func runFocusBracket(
        on dev: AVCaptureDevice,
        lensPositions: [Float],
        shotId: String?,
        started: (() -> Void)?,
        completion: @escaping (_ shotId: String?, _ images: [Data]) -> Void
    ) {
        let restoreAuto = !focusLocked
        let prevPosition = dev.lensPosition
        var captured: [Data] = []
        // All planes share one name: Studio's, or the number the first saved plane got.
        var name = shotId
        var hasStarted = false

        func finish() {
            if (try? dev.lockForConfiguration()) != nil {
                if restoreAuto && dev.isFocusModeSupported(.continuousAutoFocus) {
                    dev.focusMode = .continuousAutoFocus
                } else {
                    dev.setFocusModeLocked(lensPosition: prevPosition, completionHandler: nil)
                }
                dev.unlockForConfiguration()
            }
            pipeline.endBracket()
            isCapturingBracket = false
            // With no planes, keep the status that says why.
            if !captured.isEmpty { lastStatus = "Bracket Ready (\(captured.count) planes)" }
            completion(name, captured)
        }

        func step(_ idx: Int) {
            guard idx < lensPositions.count else {
                finish()
                return
            }
            var focused = false
            func takePlane() {
                guard !focused else { return }
                focused = true
                // 120 ms optical voice-coil settle before firing 48MP shutter
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    self.takePhoto(shotId: name, inBracket: true, started: {
                        if !hasStarted { started?() }
                        hasStarted = true
                    }) { planeName, payload in
                        DispatchQueue.main.async {
                            if let data = payload?.imageData {
                                captured.append(data)
                                name = planeName
                            }
                            step(idx + 1)
                        }
                    }
                }
            }
            do {
                try dev.lockForConfiguration()
                dev.setFocusModeLocked(lensPosition: max(0.0, min(1.0, lensPositions[idx]))) { _ in
                    DispatchQueue.main.async { takePlane() }
                }
                dev.unlockForConfiguration()
                // If iOS never reports the focus (for example after an interruption), do not keep the camera reserved.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { takePlane() }
            } catch {
                step(idx + 1)
            }
        }
        step(0)
    }

    private func clampedWhiteBalanceGains(
        _ gains: AVCaptureDevice.WhiteBalanceGains,
        for device: AVCaptureDevice
    ) -> AVCaptureDevice.WhiteBalanceGains {
        let maxGain = max(1.0, device.maxWhiteBalanceGain)
        return AVCaptureDevice.WhiteBalanceGains(
            redGain: max(1.0, min(maxGain, gains.redGain)),
            greenGain: max(1.0, min(maxGain, gains.greenGain)),
            blueGain: max(1.0, min(maxGain, gains.blueGain))
        )
    }

    private func extractFloat32Depth(_ depthData: AVDepthData, motionSnapshot: MotionTelemetry) -> (Data, String)? {
        let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let pb = converted.depthDataMap
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb), w > 0, h > 0 else { return nil }

        let rowBytes = w * MemoryLayout<Float32>.size
        var packed = Data(capacity: rowBytes * h)
        for y in 0..<h {
            packed.append(base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self), count: rowBytes)
        }

        var metaObj: [String: Any] = [
            "width": w,
            "height": h,
            "is_filtered": converted.isDepthDataFiltered,
            "accuracy": converted.depthDataAccuracy == .absolute ? "absolute" : "relative",
        ]
        for (k, v) in motionSnapshot.toJSONDictionary() {
            metaObj[k] = v
        }
        let metaData = try? JSONSerialization.data(withJSONObject: metaObj)
        let metaStr = metaData.flatMap { String(data: $0, encoding: .utf8) } ?? "{\"width\":\(w),\"height\":\(h)}"
        return (packed, metaStr)
    }
}

extension PrecisionCameraController: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings
    ) {
        pipeline.markExposureComplete(photoID: resolvedSettings.uniqueID)
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        pipeline.noteAnswer(photoID: photo.resolvedSettings.uniqueID)
        processingQueue.async { self.encode(photo, error: error) }
    }

    /// Runs on processingQueue.
    private func encode(_ photo: AVCapturePhoto, error: Error?) {
        let photoID = photo.resolvedSettings.uniqueID
        guard let snapshot = pipeline.snapshot(photoID: photoID) else { return } // it already timed out
        if let error = error {
            DispatchQueue.main.async {
                self.lastStatus = "Capture failed: \(error.localizedDescription)"
            }
            return
        }

        let depth = photo.depthData.flatMap { extractFloat32Depth($0, motionSnapshot: snapshot.motion) }
        let data = photo.fileDataRepresentation()
        pipeline.update(photoID: photoID) { parts in
            if let depth {
                parts.depthBin = depth.0
                parts.depthMeta = depth.1
            }
            guard let data else { return }
            if photo.isRawPhoto {
                parts.rawImage = data
            } else {
                parts.processedImage = data
            }
        }
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        let photoID = resolvedSettings.uniqueID
        let problem = error.map { "Capture failed: \($0.localizedDescription)" }
        pipeline.noteAnswer(photoID: photoID)
        // Behind this photo's encoding, so it finishes with all its files.
        processingQueue.async { self.pipeline.finish(photoID: photoID, problem: problem) }
    }

    private static func payload(from finished: CapturePipeline<CaptureSnapshot>.Finished) -> CapturedPhotoPayload? {
        guard finished.problem == nil else { return nil }
        let parts = finished.parts
        // Prefer the processed 48MP HEIC (compatible with OrbitScan Studio's upload allow-list);
        // fall back to RAW data only if no processed representation was delivered.
        guard let imageData = parts.processedImage ?? parts.rawImage else { return nil }
        let isProcessed = parts.processedImage != nil
        return CapturedPhotoPayload(
            imageData: imageData,
            fileExtension: isProcessed ? "heic" : "dng",
            mimeType: isProcessed ? "image/heic" : "image/x-adobe-dng",
            depthBin: parts.depthBin,
            depthMeta: parts.depthMeta,
            motionMeta: finished.snapshot.motion.toJSONString(),
            cameraMeta: finished.snapshot.camera.toJSONString()
        )
    }
}

extension PrecisionCameraController: AVCaptureDepthDataOutputDelegate {
    func depthDataOutput(
        _ output: AVCaptureDepthDataOutput,
        didOutput depthData: AVDepthData,
        timestamp: CMTime,
        connection: AVCaptureConnection
    ) {
        let now = CACurrentMediaTime()
        guard now - lastDepthSampleTime >= 0.25 else { return }
        lastDepthSampleTime = now

        let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let pb = converted.depthDataMap
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb), w > 0, h > 0 else { return }

        let centerRow = base.advanced(by: (h / 2) * bpr).assumingMemoryBound(to: Float32.self)
        let centerDepth = centerRow[w / 2]
        if centerDepth.isFinite && centerDepth > 0.05 && centerDepth < 8.0 {
            DispatchQueue.main.async {
                self.liveCenterDepthMeters = centerDepth
            }
        }
    }
}

extension PrecisionCameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = CACurrentMediaTime()
        guard now - lastLiveFrameTime >= liveInterval,
              let onLiveFrame,
              let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastLiveFrameTime = now

        let orientation: CGImagePropertyOrientation
        switch liveRotation {
        case 90: orientation = .right
        case 180: orientation = .down
        case 270: orientation = .left
        default: orientation = .up
        }
        let full = CIImage(cvPixelBuffer: pixels).oriented(orientation)
        let scale = min(1, 800 / max(full.extent.width, full.extent.height))
        let small = full.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = liveContext.jpegRepresentation(of: small, colorSpace: space, options: [quality: 0.5]) else { return }
        onLiveFrame(jpeg)
    }
}
