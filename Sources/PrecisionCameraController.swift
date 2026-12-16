// SPDX-License-Identifier: MPL-2.0
import AVFoundation
import CoreImage
import CoreMotion
import CoreVideo
import Foundation
import ImageIO
import UIKit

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
    /// True from the shutter press until the photo is in hand. The camera takes one photo at a time.
    @Published var isTakingPhoto = false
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

    // In-flight single-capture aggregation (handles ProRAW + processed HEVC dual callbacks cleanly)
    private var pendingCompletion: ((CapturedPhotoPayload?) -> Void)?
    private var pendingPhotoID: Int64?
    private static let photoTimeout: TimeInterval = 15
    private var pendingProcessedImageData: Data?
    private var pendingRawImageData: Data?
    private var pendingDepthBin: Data?
    private var pendingDepthMeta: String?
    private var pendingMotionSnapshot: MotionTelemetry?
    private var pendingCameraSnapshot: CameraCaptureMetadata?

    override init() {
        super.init()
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
    /// `started` runs on the main queue only when the camera really takes the photo, never for a refused press.
    func captureFullResolutionPhoto(
        started: (() -> Void)? = nil,
        completion: @escaping (CapturedPhotoPayload?) -> Void
    ) {
        let motionSnapshot = motion
        let cameraSnapshot = CameraCaptureMetadata(
            iso: currentISO,
            shutterSeconds: currentShutterSeconds,
            lensPosition: currentLensPosition,
            sensorMode: sensorMode.rawValue,
            isProRAW: useAppleProRAW && proRAWSupported,
            lidarAvailable: lidarAvailable,
            resolution: lastResolution
        )

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            // One capture at a time: a second press must not replace the first photo's completion handler.
            guard self.pendingCompletion == nil else {
                DispatchQueue.main.async { self.lastStatus = "Still saving the last photo…" }
                completion(nil)
                return
            }
            // capturePhoto(with:delegate:) throws when the camera is paused or interrupted.
            guard self.session.isRunning,
                  let connection = self.photoOutput.connection(with: .video),
                  connection.isEnabled, connection.isActive else {
                DispatchQueue.main.async {
                    self.lastStatus = "Camera not ready. Try again."
                    self.isTakingPhoto = false
                }
                completion(nil)
                return
            }
            DispatchQueue.main.async {
                self.isTakingPhoto = true
                started?()
            }
            self.pendingCompletion = completion
            self.pendingProcessedImageData = nil
            self.pendingRawImageData = nil
            self.pendingDepthBin = nil
            self.pendingDepthMeta = nil
            self.pendingMotionSnapshot = motionSnapshot
            self.pendingCameraSnapshot = cameraSnapshot

            let settings: AVCapturePhotoSettings
            let wantProRAW = self.useAppleProRAW && self.photoOutput.isAppleProRAWEnabled
            if wantProRAW,
               let rawType = self.photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
                   AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
               }) {
                // Capture Apple ProRAW alongside a full-res HEIC so Studio upload stays 100% format-compatible.
                settings = AVCapturePhotoSettings(
                    rawPixelFormatType: rawType,
                    processedFormat: [AVVideoCodecKey: AVVideoCodecType.hevc]
                )
            } else if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings()
            }

            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            settings.photoQualityPrioritization = self.photoOutput.maxPhotoQualityPrioritization
            if self.depthCaptureEnabled && self.photoOutput.isDepthDataDeliveryEnabled {
                settings.isDepthDataDeliveryEnabled = true
                settings.embedsDepthDataInPhoto = true
            }

            let photoID = settings.uniqueID
            self.pendingPhotoID = photoID
            self.photoOutput.capturePhoto(with: settings, delegate: self)

            // If iOS never reports back (for example after an interruption), free the shutter again.
            self.sessionQueue.asyncAfter(deadline: .now() + Self.photoTimeout) { [weak self] in
                self?.finishCapture(photoID, problem: "The camera did not answer. Try again.")
            }
        }
    }

    /// Capture a multi-plane 48MP macro focus bracket (near / mid / far) for zero-blur focus stacking.
    func captureFocusBracket(
        lensPositions: [Float] = [0.28, 0.48, 0.68],
        started: (() -> Void)? = nil,
        completion: @escaping ([Data]) -> Void
    ) {
        guard let dev = activeDevice, dev.isLockingFocusWithCustomLensPositionSupported else {
            captureFullResolutionPhoto(started: started) { payload in
                completion(payload.map { [$0.imageData] } ?? [])
            }
            return
        }
        let restoreAuto = !focusLocked
        let prevPosition = dev.lensPosition
        DispatchQueue.main.async {
            self.isCapturingBracket = true
            self.lastStatus = "Focus Bracketing (\(lensPositions.count)× 48MP)…"
        }

        var captured: [Data] = []
        func step(_ idx: Int) {
            if idx >= lensPositions.count {
                try? dev.lockForConfiguration()
                if restoreAuto && dev.isFocusModeSupported(.continuousAutoFocus) {
                    dev.focusMode = .continuousAutoFocus
                } else {
                    dev.setFocusModeLocked(lensPosition: prevPosition, completionHandler: nil)
                }
                dev.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.isCapturingBracket = false
                    self.isTakingPhoto = false
                    self.lastStatus = "Bracket Ready (\(captured.count) planes)"
                }
                completion(captured)
                return
            }

            let targetPos = max(0.0, min(1.0, lensPositions[idx]))
            do {
                try dev.lockForConfiguration()
                dev.setFocusModeLocked(lensPosition: targetPos) { _ in
                    // 120 ms optical voice-coil settle before firing 48MP shutter
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        self.captureFullResolutionPhoto(started: idx == 0 ? started : nil) { payload in
                            if let data = payload?.imageData {
                                captured.append(data)
                            }
                            step(idx + 1)
                        }
                    }
                }
                dev.unlockForConfiguration()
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

    private func extractFloat32Depth(_ depthData: AVDepthData, motionSnapshot: MotionTelemetry?) -> (Data, String)? {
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
        if let m = motionSnapshot {
            for (k, v) in m.toJSONDictionary() {
                metaObj[k] = v
            }
        }
        let metaData = try? JSONSerialization.data(withJSONObject: metaObj)
        let metaStr = metaData.flatMap { String(data: $0, encoding: .utf8) } ?? "{\"width\":\(w),\"height\":\(h)}"
        return (packed, metaStr)
    }
}

extension PrecisionCameraController: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        // Everything about the photo in progress is used only on sessionQueue, where captures start.
        sessionQueue.async { self.processed(photo, error: error) }
    }

    private func processed(_ photo: AVCapturePhoto, error: Error?) {
        guard photo.resolvedSettings.uniqueID == pendingPhotoID else { return } // it already timed out
        if let error = error {
            DispatchQueue.main.async {
                self.lastStatus = "Capture failed: \(error.localizedDescription)"
            }
            return
        }

        if let avDepth = photo.depthData,
           let extracted = extractFloat32Depth(avDepth, motionSnapshot: pendingMotionSnapshot) {
            pendingDepthBin = extracted.0
            pendingDepthMeta = extracted.1
        }

        guard let data = photo.fileDataRepresentation() else { return }
        if photo.isRawPhoto {
            pendingRawImageData = data
        } else {
            pendingProcessedImageData = data
        }
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        let problem = error.map { "Capture failed: \($0.localizedDescription)" }
        sessionQueue.async { self.finishCapture(resolvedSettings.uniqueID, problem: problem) }
    }

    private func finishCapture(_ photoID: Int64, problem: String?) {
        guard photoID == pendingPhotoID else { return } // finished or timed out before
        let callback = pendingCompletion
        pendingCompletion = nil
        pendingPhotoID = nil
        DispatchQueue.main.async { self.isTakingPhoto = false }

        let processed = pendingProcessedImageData
        let raw = pendingRawImageData
        let depthBin = pendingDepthBin
        let depthMeta = pendingDepthMeta
        let motionMeta = pendingMotionSnapshot?.toJSONString()
        let cameraMeta = pendingCameraSnapshot?.toJSONString()

        pendingProcessedImageData = nil
        pendingRawImageData = nil
        pendingDepthBin = nil
        pendingDepthMeta = nil
        pendingMotionSnapshot = nil
        pendingCameraSnapshot = nil

        if let problem {
            DispatchQueue.main.async { self.lastStatus = problem }
            callback?(nil)
            return
        }

        // Prefer the processed 48MP HEIC (compatible with OrbitScan Studio's upload allow-list);
        // fall back to RAW data only if no processed representation was delivered.
        if let imageData = processed {
            let payload = CapturedPhotoPayload(
                imageData: imageData,
                fileExtension: "heic",
                mimeType: "image/heic",
                depthBin: depthBin,
                depthMeta: depthMeta,
                motionMeta: motionMeta,
                cameraMeta: cameraMeta
            )
            callback?(payload)
        } else if let rawData = raw {
            let payload = CapturedPhotoPayload(
                imageData: rawData,
                fileExtension: "dng",
                mimeType: "image/x-adobe-dng",
                depthBin: depthBin,
                depthMeta: depthMeta,
                motionMeta: motionMeta,
                cameraMeta: cameraMeta
            )
            callback?(payload)
        } else {
            callback?(nil)
        }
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
