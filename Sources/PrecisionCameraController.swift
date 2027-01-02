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

    /// For the screen. The raw value is sent to Studio with each photo.
    var title: String { self == .rear48MP ? "Rear" : "Front TrueDepth" }

    /// Canonical Contract W3-B wire token (`"rear48MP"` or `"frontTrueDepth"`).
    var wireValue: String { self == .frontTrueDepth ? "frontTrueDepth" : "rear48MP" }
}

/// Device orientation and gravity vector captured from CoreMotion for photogrammetry alignment.
struct MotionTelemetry: Equatable {
    var gravityX: Double = 0
    var gravityY: Double = 0
    var gravityZ: Double = -1
    var pitchDeg: Double = 0
    var rollDeg: Double = 0
    var yawDeg: Double = 0
    var cameraAzimuthDeg: Double = 0
    var tiltElevationDeg: Int = 0
    /// How the phone is held, as the rear camera's turn angle. Only for the level on screen: Studio gets the raw values.
    var uprightAngle: Int = 90

    /// How far the picture leans, whichever way the phone is held.
    var horizonRollDeg: Double {
        Horizon.rollDeg(gravityX: gravityX, gravityY: gravityY, uprightAngle: uprightAngle)
    }

    var isHorizonLevel: Bool { Horizon.isLevel(horizonRollDeg) }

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
            "camera_azimuth_deg": round(cameraAzimuthDeg * 100) / 100,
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
    /// Filled in when the camera takes the photo, because a lens change can come between the press and the photo.
    var zoomFactor: Double = 1
    var lens = CameraLens.wide
    /// Contract C calibrated camera metadata (populated on both stop-and-go photos and continuous-sweep frames).
    var calibrationIntrinsics: [[Double]]?
    var calibrationRefDims: [Double]?
    var captureTimestampMs: Int64?
    var exposureSeconds: Double?
    /// Contract W3-B per-shot metadata (TrueDepth/LiDAR depth source and 4-LED Photometric Stereo burst tags).
    var depthSource: String?
    var ledMask: Int?
    var psGroupId: String?

    func toJSONString() -> String? {
        CameraMetadataContractC.buildJSONString(
            iso: iso,
            shutterSeconds: shutterSeconds,
            lensPosition: lensPosition,
            sensorMode: sensorMode,
            isProRAW: isProRAW,
            lidarAvailable: lidarAvailable,
            resolution: resolution,
            zoomFactor: zoomFactor,
            lens: lens.rawValue,
            calibrationIntrinsics: calibrationIntrinsics,
            calibrationRefDims: calibrationRefDims,
            captureTimestampMs: captureTimestampMs,
            exposureSeconds: exposureSeconds,
            depthSource: depthSource,
            ledMask: ledMask,
            psGroupId: psGroupId
        )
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
    var sensorMode: String? = nil
    var depthSource: String? = nil
    var ledMask: Int? = nil
    var psGroupId: String? = nil
    var exposureSeconds: Double? = nil
    var iso: Double? = nil
}

/// A short message for the viewfinder.
struct CameraNotice: Equatable {
    let id = UUID()
    let text: String
}

/// Native AVFoundation + CoreMotion camera controller supporting 48MP HEIF/ProRAW,
/// manual ISO/shutter/focus/white-balance lock, optional LiDAR/TrueDepth depth maps,
/// and 3-plane macro focus bracketing.
final class PrecisionCameraController: NSObject, ObservableObject {
    @Published var isRunning = false
    @Published var sensorMode: CaptureSensorMode = .rear48MP
    /// Active Studio capture profile (Contract W3-B).
    @Published private(set) var activeCaptureProfile: CaptureProfileMode = .standardRear1x
    /// Hardware availability of `.builtInTrueDepthCamera` (AVFoundation depth only; zero biometric APIs).
    @Published private(set) var trueDepthAvailable: Bool = PrecisionCameraController.frontHasTrueDepth
    @Published var exposureLocked = false
    @Published var focusLocked = false
    @Published var whiteBalanceLocked = false
    @Published private(set) var focusSupported = false
    @Published private(set) var exposureBiasSupported = false
    @Published private(set) var currentExposureBias: Float = 0.0
    @Published private(set) var focusSource: String = "auto"
    var aeWbLocked: Bool { exposureLocked && whiteBalanceLocked }
    /// Called on the main thread when `.serious`/`.critical` thermal state aborts TrueDepth IR or a 4-LED burst.
    var onThermalAbort: ((String) -> Void)?
    /// Automatically locks exposure and white balance when an auto-turntable scan ring begins,
    /// keeping lighting and color consistent across rings and unlocking cleanly when the scan ends.
    @Published var lockExposureAndWBForRings: Bool = {
        let key = "org.orbitscan.ios.lockAEWBForRings.v1"
        if UserDefaults.standard.object(forKey: key) == nil { return true }
        return UserDefaults.standard.bool(forKey: key)
    }() {
        didSet {
            UserDefaults.standard.set(lockExposureAndWBForRings, forKey: Self.ringLockStorageKey)
            if !lockExposureAndWBForRings && ringLockActive {
                unlockRingExposureAndWhiteBalance()
            }
        }
    }
    private static let ringLockStorageKey = "org.orbitscan.ios.lockAEWBForRings.v1"
    /// True while exposure/WB were locked automatically for an active scan ring.
    @Published private(set) var ringLockActive = false
    private var ringLockedExposure = false
    private var ringLockedWhiteBalance = false
    private var ringLockGeneration = 0
    @Published var proRAWSupported = false
    @Published var useAppleProRAW = false
    /// Depth works right now, with this lens and zoom.
    @Published var lidarAvailable = false
    /// This camera can measure depth, at least with its main lens.
    @Published private(set) var depthHardwarePresent = false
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
    /// True while sweeping lens positions to lock sharp focus on the calibration platter rim.
    @Published private(set) var isFocusingForCalibration = false
    /// True while a continuous 4K synchronized sweep burst is actively running.
    @Published private(set) var isContinuousSweepActive = false
    /// Count of frames emitted in the active continuous sweep ring.
    @Published private(set) var continuousSweepShotsCaptured = 0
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
    @Published private(set) var notice: CameraNotice?

    // Lens and zoom
    /// What the user reads: 1 is the main camera's full view.
    @Published private(set) var zoomFactor = 1.0
    @Published private(set) var activeLens = CameraLens.wide
    @Published private(set) var zoomStops = CameraZoom.mainStops(lens: .wide, limit: 2)
    @Published private(set) var isSwitchingLens = false
    @Published private(set) var framing = loadFraming()

    /// False on the ultra wide and telephoto lenses. The saved LiDAR choice stays as it is.
    var depthSupportedOnCurrentLens: Bool { activeLens.hasDepthSensor }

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
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "org.orbitscan.ios.motion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()

    /// Receives small JPEG pictures for Studio's live view. Photos never go through this path.
    var onLiveFrame: ((Data) -> Void)?
    /// Thread-safe provider returning Studio's synced clock offset in ms for server-aligned `capture_t_ms`.
    var clockOffsetProvider: (() -> Double)?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let liveQueue = DispatchQueue(label: "org.orbitscan.ios.camera.live", qos: .utility)
    private let sweepSyncQueue = DispatchQueue(label: "org.orbitscan.ios.camera.sweep-sync", qos: .userInitiated)
    private let liveContext = CIContext(options: [.cacheIntermediates: false])
    // Main queue only.
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationWatchers: [NSKeyValueObservation] = []
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var lensZoomLimit = 4.0
    /// The main lens's zoom, kept while another lens or the front camera is used.
    private var mainLensZoom = 1.0

    private var liveWanted = false        // sessionQueue
    private var liveInterval = 0.125      // liveQueue
    private var lastLiveFrameTime = 0.0   // liveQueue
    private var liveRotation = 90         // liveQueue

    /// Read and written on more than one queue.
    private struct Shared {
        var device: AVCaptureDevice?
        var captureRotationAngle: CGFloat = 90
        /// The newest zoom asked for. Pinching asks faster than the camera answers, so older ones are skipped.
        var wantedZoom: (lens: CameraLens, lensZoom: Double)?
        var latestMotion = MotionTelemetry()
        var imuStreamHandler: ((ImuSample) -> Void)?
        var imuTimestampMapper = ImuTimestampMapper()
        var lastUiMotionPublishAt: CFTimeInterval = 0
        var currentLens = CameraLens.wide
        var currentZoomFactor = 1.0
        var cachedIntrinsics: [[Double]]?
        var cachedRefDims: [Double]?
        var cachedIntrinsicsAt: CFTimeInterval = 0
        var focusSweepSampling = false
        var focusSweepForCalibration = true
        var focusSweepScoreAccum: Double = 0
        var focusSweepScoreCount: Int = 0
        var sweepActive = false
        var sweepUsesSynchronizer = false
        var sweepConfig: ContinuousSweepConfig?
        var sweepTarget: CaptureTarget?
        var sweepShotsCaptured = 0
        var sweepLastFrameTime: CFTimeInterval = 0
        var sweepInFlightEncodes = 0
        var sweepPendingUploadCount: (() -> Int)?
        var sweepOnFrame: ((_ shotId: String, _ payload: CapturedPhotoPayload, _ target: CaptureTarget, _ config: ContinuousSweepConfig) -> Void)?
        var sweepOnEnded: ((_ sweepId: String, _ reason: ContinuousSweepLifecycle.StopReason) -> Void)?
    }

    private struct SavedPreSweepCameraState {
        let focusMode: AVCaptureDevice.FocusMode
        let lensPosition: Float
        let exposureMode: AVCaptureDevice.ExposureMode
        let exposureDuration: CMTime
        let iso: Float
        let whiteBalanceMode: AVCaptureDevice.WhiteBalanceMode
        let whiteBalanceGains: AVCaptureDevice.WhiteBalanceGains
        let wasExposureLocked: Bool
        let wasFocusLocked: Bool
        let wasWhiteBalanceLocked: Bool
    }

    private static let maxSweepInFlightEncodes = 3
    private static let sweepUploadHeadroomReserve = 12
    private var sweepSynchronizer: AVCaptureDataOutputSynchronizer? // sessionQueue only
    private var savedPreSweepState: SavedPreSweepCameraState?       // sessionQueue only
    private var sessionObservers: [NSObjectProtocol] = []
    private let shared = OSAllocatedUnfairLock(uncheckedState: Shared())
    private var activeDevice: AVCaptureDevice? {
        get { shared.withLockUnchecked { $0.device } }
        set { shared.withLockUnchecked { $0.device = newValue } }
    }
    private var captureRotationAngle: CGFloat {
        get { shared.withLockUnchecked { $0.captureRotationAngle } }
        set { shared.withLockUnchecked { $0.captureRotationAngle = newValue } }
    }

    // sessionQueue only.
    private var lensInUse = CameraLens.wide
    private var lensZoom = 1.0
    private var depthOnLens = false
    private var depthIsOn = false
    private var depthRule = DepthZoomRule.fullViewOnly
    private var bracketRotationAngle: CGFloat?

    /// The zooms of the rear lenses, 1 being the main one. The lenses of a phone never change, so look once.
    private static let rearLensZooms: [CameraLens: Double] = {
        let found = AVCaptureDevice.DiscoverySession(
            deviceTypes: [
                .builtInUltraWideCamera, .builtInTelephotoCamera,
                .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera,
            ],
            mediaType: .video, position: .back
        ).devices
        func device(_ type: AVCaptureDevice.DeviceType) -> AVCaptureDevice? { found.first { $0.deviceType == type } }
        let combined = device(.builtInTripleCamera) ?? device(.builtInDualWideCamera) ?? device(.builtInDualCamera)
        let zooms = CameraZoom.lensZooms(
            switchPoints: combined?.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue) ?? [],
            hasUltraWide: device(.builtInUltraWideCamera) != nil,
            hasTelephoto: device(.builtInTelephotoCamera) != nil
        )
        var lenses: [CameraLens: Double] = [.wide: 1]
        lenses[.ultraWide] = zooms.ultraWide
        lenses[.telephoto] = zooms.telephoto
        return lenses
    }()
    private static let rearHasLiDAR = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) != nil
    private static let frontHasTrueDepth = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) != nil
    private static func fullViewZoom(of lens: CameraLens) -> Double { rearLensZooms[lens] ?? 1 }

    private var fullPhotoDimensions: CMVideoDimensions?
    private var lastDepthSampleTime: CFTimeInterval = 0
    private var telemetryTimer: Timer?

    /// How the phone was held and set at the moment of the press.
    private struct CaptureSnapshot {
        let motion: MotionTelemetry
        var camera: CameraCaptureMetadata
        var captureRotationAngle: Double = 90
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
        installSafetyObservers()
        startMotionUpdates()
    }

    deinit {
        telemetryTimer?.invalidate()
        motionManager.stopDeviceMotionUpdates()
        for token in sessionObservers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func installSafetyObservers() {
        let center = NotificationCenter.default
        let interruptObs = center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            self?.stopContinuousSweep(reason: .cameraInterrupted)
        }
        let thermalObs = center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            let state = ProcessInfo.processInfo.thermalState
            if state == .serious || state == .critical {
                self?.stopContinuousSweep(reason: .thermalThrottled)
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.sensorMode == .frontTrueDepth
                        || self.activeCaptureProfile == .frontTrueDepthIR
                        || self.activeCaptureProfile == .photometric4Led {
                        self.activeCaptureProfile = .standardRear1x
                        self.unlockRingExposureAndWhiteBalance()
                        self.lastStatus = "Thermal limit reached — switched to safe standard mode"
                        if self.sensorMode == .frontTrueDepth {
                            self.configure(mode: .rear48MP)
                        }
                        self.onThermalAbort?("thermal_serious")
                    }
                }
            }
        }
        sessionObservers = [interruptObs, thermalObs]
    }

    private func currentServerAlignedTimestampMs() -> Int64 {
        let offsetMs = clockOffsetProvider?() ?? 0
        let nowSec = Date().timeIntervalSince1970
        return CalibrationIntrinsicsConverter.serverAlignedCaptureTimestampMs(
            localEpochSeconds: nowSec,
            clockOffsetMs: offsetMs
        ) ?? Int64((nowSec * 1000.0).rounded())
    }

    var isImuAvailable: Bool {
        motionManager.isDeviceMotionAvailable
    }

    func setHighRateImuStream(enabled: Bool, rateHz: Int = 100, onSample: ((ImuSample) -> Void)? = nil) {
        guard motionManager.isDeviceMotionAvailable else { return }
        let clampedHz = max(ImuStreamCommand.minRateHz, min(ImuStreamCommand.maxRateHz, rateHz))
        shared.withLockUnchecked { state in
            state.imuStreamHandler = enabled ? onSample : nil
            state.imuTimestampMapper.reset()
        }
        motionManager.deviceMotionUpdateInterval = enabled ? (1.0 / Double(clampedHz)) : 0.06
        if !motionManager.isDeviceMotionActive {
            startMotionUpdates()
        }
    }

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 0.06
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: motionQueue) { [weak self] dm, _ in
            guard let self = self, let dm = dm else { return }
            let nowMono = CACurrentMediaTime()
            let serverNowMs = Date().timeIntervalSince1970 * 1000.0 + (self.clockOffsetProvider?() ?? 0.0)

            let imuWork: (((ImuSample) -> Void), ImuSample)? = self.shared.withLockUnchecked { state in
                guard let handler = state.imuStreamHandler else { return nil }
                let tsMs = state.imuTimestampMapper.map(hardwareSeconds: dm.timestamp, serverNowMs: serverNowMs)
                guard let sample = ImuSample.fromCoreMotion(
                    timestampMs: tsMs,
                    rotXRadS: dm.rotationRate.x,
                    rotYRadS: dm.rotationRate.y,
                    rotZRadS: dm.rotationRate.z,
                    accXG: dm.userAcceleration.x,
                    accYG: dm.userAcceleration.y,
                    accZG: dm.userAcceleration.z
                ) else { return nil }
                return (handler, sample)
            }
            if let (handler, sample) = imuWork {
                handler(sample)
            }

            let updatedMotion: MotionTelemetry? = self.shared.withLockUnchecked { state in
                guard nowMono - state.lastUiMotionPublishAt >= 0.055 else { return nil }
                let g = dm.gravity
                let elev = Int(round(asin(min(1.0, max(0.0, abs(g.z)))) * 180.0 / .pi))
                let radToDeg = 180.0 / Double.pi
                let r = dm.attitude.rotationMatrix
                let sign = (state.currentLens == .front) ? 1.0 : -1.0
                let camX = sign * r.m13
                let camY = sign * r.m23
                let az = hypot(camX, camY) >= 0.08
                    ? (atan2(camY, camX) * radToDeg + 360.0).truncatingRemainder(dividingBy: 360.0)
                    : state.latestMotion.cameraAzimuthDeg
                let nextMotion = MotionTelemetry(
                    gravityX: g.x,
                    gravityY: g.y,
                    gravityZ: g.z,
                    pitchDeg: dm.attitude.pitch * radToDeg,
                    rollDeg: dm.attitude.roll * radToDeg,
                    yawDeg: dm.attitude.yaw * radToDeg,
                    cameraAzimuthDeg: az,
                    tiltElevationDeg: elev,
                    uprightAngle: Horizon.uprightAngle(
                        cameraAngle: Double(state.captureRotationAngle), isFront: state.currentLens == .front
                    )
                )
                state.latestMotion = nextMotion
                state.lastUiMotionPublishAt = nowMono
                return nextMotion
            }
            if let updatedMotion {
                DispatchQueue.main.async { [weak self] in
                    self?.motion = updatedMotion
                }
            }
        }
    }

    func configure(mode: CaptureSensorMode) {
        onMain {
            self.sensorMode = mode
            let lens: CameraLens = mode == .rear48MP ? .wide : .front
            self.setUp(lens: lens, lensZoom: lens == .wide ? self.mainLensZoom : 1, onlyWhenIdle: false)
        }
    }

    private static func device(for lens: CameraLens) -> AVCaptureDevice? {
        switch lens {
        case .wide:
            return .default(.builtInLiDARDepthCamera, for: .video, position: .back)
                ?? .default(.builtInWideAngleCamera, for: .video, position: .back)
        case .ultraWide: return .default(.builtInUltraWideCamera, for: .video, position: .back)
        case .telephoto: return .default(.builtInTelephotoCamera, for: .video, position: .back)
        case .front:
            return .default(.builtInTrueDepthCamera, for: .video, position: .front)
                ?? .default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    /// Main queue. Connects the session to a lens. With `onlyWhenIdle`, photos still being taken keep the old lens.
    private func setUp(lens: CameraLens, lensZoom: Double, onlyWhenIdle: Bool) {
        let previousLens = activeLens
        let previousZoom = zoomFactor
        let restoreTorch = onlyWhenIdle && torchEnabled
        isSwitchingLens = true
        activeLens = lens
        zoomFactor = lensZoom * Self.fullViewZoom(of: lens)

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            func giveUp(_ text: String) {
                DispatchQueue.main.async {
                    self.activeLens = previousLens
                    self.zoomFactor = previousZoom
                    self.isSwitchingLens = false
                    self.pendingRemoteZoom = nil
                    self.show(text)
                }
            }
            if onlyWhenIdle, self.pipeline.inFlightCount > 0 || self.shared.withLockUnchecked({ $0.sweepActive }) {
                giveUp(Self.stillSaving)
                return
            }
            self.teardownContinuousSweepOnSessionQueue(reason: .cameraInterrupted)
            guard let cam = Self.device(for: lens), let input = try? AVCaptureDeviceInput(device: cam) else {
                if onlyWhenIdle {
                    giveUp("This lens is not available right now.")
                    return
                }
                DispatchQueue.main.async {
                    self.lastStatus = "Camera unavailable"
                    self.lidarAvailable = false
                    self.depthHardwarePresent = false
                    self.isSwitchingLens = false
                    self.pendingRemoteZoom = nil
                    self.isRunning = false
                }
                return
            }
            let hasDepthHardware = cam.deviceType == .builtInLiDARDepthCamera || cam.deviceType == .builtInTrueDepthCamera

            self.session.beginConfiguration()
            self.session.sessionPreset = .photo

            for input in self.session.inputs {
                self.session.removeInput(input)
            }
            for output in self.session.outputs {
                self.session.removeOutput(output)
            }

            guard self.session.canAddInput(input) else {
                self.session.commitConfiguration()
                DispatchQueue.main.async {
                    guard onlyWhenIdle else {
                        self.lastStatus = "Camera unavailable"
                        self.isSwitchingLens = false
                        self.pendingRemoteZoom = nil
                        self.isRunning = false
                        return
                    }
                    self.show("This lens is not available right now.")
                    self.setUp(lens: .wide, lensZoom: self.mainLensZoom, onlyWhenIdle: false)
                }
                return
            }
            self.session.addInput(input)
            self.activeDevice = cam
            self.lensInUse = lens
            self.lensZoom = 1
            self.shared.withLockUnchecked { $0.currentLens = lens }
            Self.startFresh(cam)

            var resolvedDimText = "--"
            var resolvedDimensions: CMVideoDimensions?
            var proRAWReady = false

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
                if let videoConn = self.videoOutput.connection(with: .video) {
                    if videoConn.isCameraIntrinsicMatrixDeliverySupported {
                        videoConn.isCameraIntrinsicMatrixDeliveryEnabled = true
                        videoConn.isEnabled = true
                    } else {
                        videoConn.isEnabled = self.liveWanted
                    }
                }
            }

            // Optional LiDAR / TrueDepth depth (gracefully skipped on non-Pro iPhones)
            self.depthOnLens = hasDepthHardware && self.photoOutput.isDepthDataDeliverySupported
            self.depthRule = Self.depthRule(for: cam)
            let zoom = CameraZoom.clamped(lensZoom, limit: Double(cam.activeFormat.videoMaxZoomFactor))
            self.setDepthDelivery(self.depthOnLens && self.depthRule.allows(1) && self.depthRule.allows(zoom))

            self.enableFastCapture()
            self.session.commitConfiguration()
            // The format is final only now, so read its limits again.
            self.depthRule = Self.depthRule(for: cam)
            self.applyZoom(zoom)

            let fmt = cam.activeFormat
            let minIsoVal = fmt.minISO
            let maxIsoVal = min(fmt.maxISO, 6400)
            let minExp = max(1.0 / 8000.0, CMTimeGetSeconds(fmt.minExposureDuration))
            let maxExp = min(0.5, CMTimeGetSeconds(fmt.maxExposureDuration))
            let maxZoom = Double(fmt.videoMaxZoomFactor)
            let hasTorch = cam.hasTorch && cam.isTorchAvailable
            let hasFocusLock = cam.isLockingFocusWithCustomLensPositionSupported
            let hasEvBias = cam.minExposureTargetBias < cam.maxExposureTargetBias
            let initialEvBias = cam.exposureTargetBias
            let depthOnLens = self.depthOnLens
            let lensZooms = Self.rearLensZooms

            if !self.session.isRunning {
                self.session.startRunning()
            }

            DispatchQueue.main.async {
                self.lastResolution = resolvedDimText
                self.proRAWSupported = proRAWReady
                if !proRAWReady {
                    self.useAppleProRAW = false
                }
                self.depthHardwarePresent = depthOnLens || (!lens.hasDepthSensor && Self.rearHasLiDAR)
                self.fullPhotoDimensions = resolvedDimensions
                self.updateResolution()
                self.lensZoomLimit = maxZoom
                self.zoomStops = lens == .front
                    ? CameraZoom.mainStops(lens: .front, limit: maxZoom)
                    : CameraZoom.rearStops(
                        ultraWide: lensZooms[.ultraWide], telephoto: lensZooms[.telephoto],
                        wideLimit: lens == .wide ? maxZoom : 2
                    )
                self.minISO = minIsoVal
                self.maxISO = max(minIsoVal + 1, maxIsoVal)
                self.minShutterSeconds = minExp
                self.maxShutterSeconds = max(minExp * 2, maxExp)
                self.torchAvailable = hasTorch
                self.torchEnabled = false
                self.focusSupported = hasFocusLock
                self.exposureBiasSupported = hasEvBias
                self.currentExposureBias = initialEvBias
                self.focusSource = "auto"
                self.exposureLocked = false
                self.focusLocked = false
                self.whiteBalanceLocked = false
                self.isSwitchingLens = false
                self.isRunning = self.session.isRunning
                self.lastStatus = self.lidarAvailable && self.depthCaptureEnabled
                    ? "Ready (\(self.lastResolution) + LiDAR)"
                    : "Ready (\(self.lastResolution))"
                if restoreTorch { self.setTorch(enabled: true) }
                self.followRotation()
                self.syncLiveCameraReadouts()
                self.startTelemetryTimer()
                if let queuedZoom = self.pendingRemoteZoom {
                    self.pendingRemoteZoom = nil
                    self.setRemoteZoom(queuedZoom)
                }
            }
        }
    }

    /// A lens keeps its settings from the last time it was used. Start from automatic, as the screen shows.
    private static func startFresh(_ device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        device.videoZoomFactor = 1
        let center = CGPoint(x: 0.5, y: 0.5)
        if device.position == .back && device.isAutoFocusRangeRestrictionSupported {
            device.autoFocusRangeRestriction = .near
        }
        if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = center }
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = center }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        device.unlockForConfiguration()
    }

    // MARK: - Lens and zoom

    private static let stillSaving = "Still saving the last photos. Try again in a moment."

    private var noticeTime = 0.0
    private var pendingRemoteZoom: Double?

    private func show(_ text: String) {
        lastStatus = text
        // Pinching can fail many times a second. Say it once.
        guard notice?.text != text || CACurrentMediaTime() - noticeTime > 3 else { return }
        notice = CameraNotice(text: text)
        noticeTime = CACurrentMediaTime()
    }

    /// The zoom of the lens in use, counted from its own full view.
    var currentLensZoom: Double { zoomFactor / Self.fullViewZoom(of: activeLens) }

    /// A zoom button. Main queue, like everything about zoom that is not marked otherwise.
    func select(_ stop: ZoomStop) {
        guard !isCapturingBracket, !isContinuousSweepActive, !isSwitchingLens else { return }
        let zoom = stop.zoom / Self.fullViewZoom(of: stop.lens)
        if stop.lens == activeLens {
            setLensZoom(zoom)
        } else {
            guard switchLens(to: stop.lens, lensZoom: zoom) else { return }
        }
        rememberZoomByHand()
    }

    /// Pinching. Call `rememberZoomByHand()` when the fingers lift.
    func setLensZoom(_ zoom: Double) {
        guard !isCapturingBracket, !isContinuousSweepActive else { return }
        let lens = activeLens
        let wanted = CameraZoom.clamped(zoom, limit: lensZoomLimit)
        if lens == .wide { mainLensZoom = wanted }
        let shown = wanted * Self.fullViewZoom(of: lens)
        if shown != zoomFactor { zoomFactor = shown }
        shared.withLockUnchecked { $0.wantedZoom = (lens, wanted) }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let next = self.shared.withLockUnchecked { shared in
                defer { shared.wantedZoom = nil }
                return shared.wantedZoom
            }
            guard let next, next.lens == self.lensInUse else { return }
            self.applyZoom(next.lensZoom)
        }
    }

    /// A zoom asked for in Studio or by an AI agent, as the user reads it.
    /// Switches physical rear lenses for `<1.0×` ultra-wide and `>= telephoto` zooms, preserves exact
    /// continuous zoom precision on the target lens, and queues updates arriving mid-lens-switch.
    func setRemoteZoom(_ requestedZoom: Double) {
        guard requestedZoom.isFinite, !isCapturingBracket, !isContinuousSweepActive else { return }
        if isSwitchingLens {
            pendingRemoteZoom = requestedZoom
            return
        }
        let target = CameraZoom.remoteTarget(
            requestedZoom: requestedZoom,
            activeLens: activeLens,
            stops: zoomStops,
            lensZooms: Self.rearLensZooms
        )
        if target.lens == activeLens {
            setLensZoom(target.lensZoom)
            rememberZoomByHand()
        } else if switchLens(to: target.lens, lensZoom: target.lensZoom) {
            rememberZoomByHand()
        }
    }

    func rememberZoomByHand() {
        guard sensorMode == .rear48MP else { return }
        framing.zoomedByHand(to: mainLensZoom)
        saveFraming()
    }

    @discardableResult
    private func switchLens(to lens: CameraLens, lensZoom: Double) -> Bool {
        guard !isCapturingBracket, inFlightCaptureCount == 0, !isShutterBusy else {
            show(Self.stillSaving)
            return false
        }
        if lens == .wide { mainLensZoom = lensZoom }
        setUp(lens: lens, lensZoom: lensZoom, onlyWhenIdle: true)
        return true
    }

    /// Use the main lens at this zoom. The front camera keeps its own.
    private func frame(at zoom: Double) {
        guard sensorMode == .rear48MP else {
            mainLensZoom = zoom
            return
        }
        if activeLens == .wide { setLensZoom(zoom) } else { switchLens(to: .wide, lensZoom: zoom) }
    }

    /// The camera shows this project. Sets its zoom once; after that the user decides.
    func showProject(id: String, matPreset: String?, hasPhotos: Bool) {
        let zoom = framing.open(projectId: id, matPreset: matPreset, hasPhotos: hasPhotos)
        saveFraming()
        if let zoom { frame(at: zoom) }
    }

    func chooseFraming(_ preset: FramingPreset) {
        frame(at: framing.choose(preset))
        saveFraming()
    }

    /// Set everything the preset decides, except the focus stack, which the caller owns.
    func apply(_ preset: CameraPreset, isXL: Bool) {
        guard !isCapturingBracket, !isContinuousSweepActive, !isSwitchingLens else { return }
        useAppleProRAW = false
        depthCaptureEnabled = preset.usesDepth(hasDepthSensor: Self.rearHasLiDAR)
        resetToAuto()
        chooseFraming(preset.framing(isXL: isXL))
        if sensorMode != .rear48MP { configure(mode: .rear48MP) }
    }

    /// How the settings look now, to see which preset they match.
    func settings(focusStack: Bool, isXL: Bool) -> CameraSettingsSnapshot {
        CameraSettingsSnapshot(
            isRear: sensorMode == .rear48MP, lens: activeLens, zoom: zoomFactor,
            proRAW: useAppleProRAW && proRAWSupported, depth: depthCaptureEnabled, focusStack: focusStack,
            exposureLocked: exposureLocked, focusLocked: focusLocked, whiteBalanceLocked: whiteBalanceLocked,
            hasDepthSensor: depthHardwarePresent, isXL: isXL
        )
    }

    private static let framingPresetKey = "orbitscan.framingPreset"
    private static let framingMemoryKey = "orbitscan.framingByProject.v1"

    private static func loadFraming() -> FramingMemory {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: framingMemoryKey),
           let saved = try? JSONDecoder().decode(FramingMemory.self, from: data) { return saved }
        return FramingMemory(preset: defaults.string(forKey: framingPresetKey).flatMap(FramingPreset.init) ?? .standard)
    }

    private func saveFraming() {
        UserDefaults.standard.set(framing.preset.rawValue, forKey: Self.framingPresetKey)
        if let data = try? JSONEncoder().encode(framing) { UserDefaults.standard.set(data, forKey: Self.framingMemoryKey) }
    }

    private static func depthRule(for device: AVCaptureDevice) -> DepthZoomRule {
        let format = device.activeFormat
        if #available(iOS 17.2, *) {
            return DepthZoomRule(
                ranges: format.supportedVideoZoomRangesForDepthDataDelivery.map { Double($0.lowerBound)...Double($0.upperBound) },
                pausesOutside: format.zoomFactorsOutsideOfVideoZoomRangesForDepthDeliverySupported
            )
        }
        // Before 17.2, iOS changes any other zoom to the nearest of these while depth is on.
        return DepthZoomRule(
            ranges: format.supportedVideoZoomFactorsForDepthDataDelivery.map { Double($0)...Double($0) },
            pausesOutside: false
        )
    }

    /// sessionQueue, between `beginConfiguration()` and `commitConfiguration()`.
    private func setDepthDelivery(_ on: Bool) {
        if photoOutput.isDepthDataDeliverySupported {
            photoOutput.isDepthDataDeliveryEnabled = on
        }
        let isConnected = session.outputs.contains(depthDataOutput)
        if on, !isConnected, session.canAddOutput(depthDataOutput) {
            session.addOutput(depthDataOutput)
            depthDataOutput.isFilteringEnabled = true
            depthDataOutput.setDelegate(self, callbackQueue: depthQueue)
            depthDataOutput.connection(with: .depthData)?.isEnabled = true
        } else if !on, isConnected {
            session.removeOutput(depthDataOutput)
        }
        depthIsOn = on && photoOutput.isDepthDataDeliveryEnabled
    }

    /// sessionQueue. Depth goes off before a zoom it does not support, and comes back afterwards.
    private func applyZoom(_ wanted: Double) {
        guard let cam = activeDevice else { return }
        let clamped = CameraZoom.clamped(wanted, limit: Double(cam.activeFormat.videoMaxZoomFactor))
        let zoom = depthOnLens ? depthRule.snapped(clamped) : clamped
        let mustStop = depthIsOn && !depthRule.allows(zoom)
        let canStart = depthOnLens && !depthIsOn && depthRule.delivers(at: zoom)
        if mustStop || canStart, pipeline.inFlightCount > 0 {
            // Changing depth now could lose photos that are still being saved.
            publishZoom()
            DispatchQueue.main.async { self.show(Self.stillSaving) }
            return
        }
        if mustStop { changeDepthDelivery(false) }
        do {
            try cam.lockForConfiguration()
            cam.videoZoomFactor = CGFloat(zoom)
            cam.unlockForConfiguration()
            lensZoom = zoom
        } catch {
            DispatchQueue.main.async { self.lastStatus = "Zoom error: \(error.localizedDescription)" }
            publishZoom()
        }
        if canStart, depthRule.delivers(at: lensZoom) { changeDepthDelivery(true) }
        publishDepthState()
    }

    private func changeDepthDelivery(_ on: Bool) {
        session.beginConfiguration()
        setDepthDelivery(on)
        enableFastCapture()
        session.commitConfiguration()
    }

    /// sessionQueue. Photos can carry a depth map right now.
    private var depthWorksNow: Bool { depthIsOn && depthRule.delivers(at: lensZoom) }

    /// The zoom could not be set: show the real one.
    private func publishZoom() {
        let (lens, zoom) = (lensInUse, lensZoom)
        DispatchQueue.main.async {
            guard self.activeLens == lens else { return }
            self.zoomFactor = zoom * Self.fullViewZoom(of: lens)
            if lens == .wide { self.mainLensZoom = zoom }
        }
    }

    private func publishDepthState() {
        let works = depthWorksNow
        DispatchQueue.main.async {
            if !works, self.liveCenterDepthMeters != nil { self.liveCenterDepthMeters = nil }
            guard self.lidarAvailable != works else { return }
            self.lidarAvailable = works
            self.updateResolution()
        }
    }

    // MARK: - Turning the phone

    /// Call once the layer is on screen: iOS reports no angle for a layer outside a window.
    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        followRotation()
    }

    func detachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        guard previewLayer === layer else { return }
        previewLayer = nil
        followRotation()
    }

    /// Main queue. Keeps the preview, the photos and the live view upright. Needed again for each lens and preview.
    private func followRotation() {
        rotationWatchers = []
        rotationCoordinator = nil
        guard let device = activeDevice else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = coordinator
        rotationWatchers = [
            coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                self?.onMain { self?.turnPreview(to: angle) }
            },
            coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] coordinator, _ in
                guard let self else { return }
                let angle = coordinator.videoRotationAngleForHorizonLevelCapture
                self.captureRotationAngle = angle
                self.liveQueue.async { self.liveRotation = Int(angle.rounded()) }
            },
        ]
    }

    private func turnPreview(to angle: CGFloat) {
        guard let connection = previewLayer?.connection, connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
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
            let sweepActive = self.shared.withLockUnchecked { $0.sweepActive }
            if !sweepActive {
                self.videoOutput.connection(with: .video)?.isEnabled = enabled
            }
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
    /// `completion` runs on the main queue once the lens is free, also when the camera was not running.
    func pauseSession(completion: (() -> Void)? = nil) {
        stopContinuousSweep(reason: .cameraInterrupted)
        sessionQueue.async { [weak self] in
            if let self, self.session.isRunning {
                self.session.stopRunning()
            }
            DispatchQueue.main.async {
                self?.isRunning = false
                completion?()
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
            ringLockGeneration += 1
            ringLockActive = false
            ringLockedExposure = false
            ringLockedWhiteBalance = false
            syncLiveCameraReadouts()
            lastStatus = shouldLock ? "AE / AF / WB Locked" : "Auto AE / AF / WB"
        } catch {
            lastStatus = "Lock error: \(error.localizedDescription)"
        }
    }

    /// Lock exposure and white balance across scan rings after initial metering settles.
    /// Safe on devices/simulators that lack WB lock support; preserves any pre-existing manual lock.
    func lockExposureAndWhiteBalanceForRing() {
        guard lockExposureAndWBForRings, !ringLockActive else { return }
        guard activeDevice != nil else { return }
        ringLockGeneration += 1
        let gen = ringLockGeneration
        let settleDeadline = Date().addingTimeInterval(0.45)

        func applyRingLock() {
            guard gen == self.ringLockGeneration, self.lockExposureAndWBForRings else { return }
            guard let dev = self.activeDevice else { return }
            if (dev.isAdjustingExposure || dev.isAdjustingWhiteBalance), Date() < settleDeadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { applyRingLock() }
                return
            }
            let lockExp = !self.exposureLocked && dev.isExposureModeSupported(.locked)
            let lockWB = !self.whiteBalanceLocked && dev.isWhiteBalanceModeSupported(.locked)
            guard lockExp || lockWB else { return }
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                if lockExp {
                    dev.exposureMode = .locked
                    self.exposureLocked = true
                    self.ringLockedExposure = true
                }
                if lockWB {
                    dev.whiteBalanceMode = .locked
                    self.whiteBalanceLocked = true
                    self.ringLockedWhiteBalance = true
                }
                self.ringLockActive = self.ringLockedExposure || self.ringLockedWhiteBalance
                self.syncLiveCameraReadouts()
                if self.ringLockActive {
                    self.lastStatus = self.ringLockedWhiteBalance ? "Ring AE / WB Locked" : "Ring AE Locked"
                }
            } catch {
                self.unlockRingExposureAndWhiteBalance()
            }
        }

        applyRingLock()
    }

    /// Safely unlocks only the exposure/WB axes locked automatically by an active scan ring.
    func unlockRingExposureAndWhiteBalance() {
        ringLockGeneration += 1
        let restoreExp = ringLockedExposure
        let restoreWB = ringLockedWhiteBalance
        ringLockActive = false
        ringLockedExposure = false
        ringLockedWhiteBalance = false
        guard restoreExp || restoreWB, let dev = activeDevice else { return }
        do {
            try dev.lockForConfiguration()
            defer { dev.unlockForConfiguration() }
            if restoreExp, dev.isExposureModeSupported(.continuousAutoExposure) {
                dev.exposureMode = .continuousAutoExposure
                exposureLocked = false
            }
            if restoreWB, dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                dev.whiteBalanceMode = .continuousAutoWhiteBalance
                whiteBalanceLocked = false
            }
        } catch {
            // Best-effort cleanup; keep flags consistent if the device is unavailable.
            if restoreExp { exposureLocked = false }
            if restoreWB { whiteBalanceLocked = false }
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
                    self.focusSource = "manual"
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
            if dev.position == .back && dev.isAutoFocusRangeRestrictionSupported {
                dev.autoFocusRangeRestriction = .near
            }
            dev.focusMode = .continuousAutoFocus
            dev.unlockForConfiguration()
            focusLocked = false
            focusSource = "auto"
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

    /// Focus, exposure and white balance back to automatic, looking at the middle of the picture.
    func resetToAuto() {
        guard let dev = activeDevice, !isCapturingBracket, !isContinuousSweepActive, (try? dev.lockForConfiguration()) != nil else { return }
        let center = CGPoint(x: 0.5, y: 0.5)
        if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = center }
        if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = center }
        dev.unlockForConfiguration()
        ringLockGeneration += 1
        ringLockActive = false
        ringLockedExposure = false
        ringLockedWhiteBalance = false
        unlockExposure()
        unlockFocus()
        unlockWhiteBalance()
        lastStatus = "Auto AE / AF / WB"
    }

    /// Tap to focus and expose. What the user locked stays locked, so a stray touch cannot spoil a turntable scan.
    /// `point` is in the preview layer. Returns whether the camera reacts, so the caller can show where.
    func focusAndExpose(atLayerPoint point: CGPoint) -> Bool {
        guard let dev = activeDevice, let previewLayer, !isCapturingBracket, !isContinuousSweepActive, !isSwitchingLens else { return false }
        if focusLocked && exposureLocked {
            show("Focus and exposure are locked. Unlock them to focus by tapping.")
            return false
        }
        let place = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
        let target = CGPoint(x: min(1, max(0, place.x)), y: min(1, max(0, place.y)))
        guard (try? dev.lockForConfiguration()) != nil else { return false }
        defer { dev.unlockForConfiguration() }
        var reacts = false
        // Setting the point does nothing by itself: the mode has to be set after it.
        if !focusLocked, dev.isFocusPointOfInterestSupported, dev.isFocusModeSupported(.continuousAutoFocus) {
            dev.focusPointOfInterest = target
            dev.focusMode = .continuousAutoFocus
            reacts = true
        }
        if !exposureLocked, dev.isExposurePointOfInterestSupported, dev.isExposureModeSupported(.continuousAutoExposure) {
            dev.exposurePointOfInterest = target
            dev.exposureMode = .continuousAutoExposure
            reacts = true
        }
        return reacts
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

    /// Applies a Studio Contract W3-B capture profile (`standard_rear_1x`, `front_truedepth_ir`,
    /// `two_pass_lidar_macro`, or `photometric_4led`) with `.serious`/`.critical` thermal safety guard.
    /// TrueDepth uses ONLY `AVCaptureDevice.default(.builtInTrueDepthCamera, ...)` + `AVDepthData`.
    func applyCaptureProfile(_ command: CaptureProfileCommand) {
        onMain {
            let thermal = ProcessInfo.processInfo.thermalState
            if (thermal == .serious || thermal == .critical),
               (command.profile == .frontTrueDepthIR || command.profile == .photometric4Led) {
                self.lastStatus = "Thermal limit reached — \(command.profile.rawValue) aborted"
                self.onThermalAbort?("thermal_serious")
                return
            }

            if command.profile == .frontTrueDepthIR {
                guard Self.frontHasTrueDepth else {
                    self.lastStatus = "Front TrueDepth camera unavailable on this device"
                    return
                }
                self.activeCaptureProfile = .frontTrueDepthIR
                self.depthCaptureEnabled = true
                let needsSwitch = self.sensorMode != .frontTrueDepth
                if needsSwitch {
                    self.configure(mode: .frontTrueDepth)
                }
                if command.lockAeWb {
                    self.applyProfileAeWbLock(afterSwitchDelay: needsSwitch ? 0.55 : 0.0)
                } else {
                    self.unlockRingExposureAndWhiteBalance()
                }
                return
            }

            self.activeCaptureProfile = command.profile
            let needsSwitch = self.sensorMode != .rear48MP
            switch command.profile {
            case .standardRear1x:
                self.depthCaptureEnabled = Self.rearHasLiDAR
                if needsSwitch {
                    self.configure(mode: .rear48MP)
                } else if self.activeLens != .wide || abs(self.currentLensZoom - 1.0) > 0.02 {
                    self.setRemoteZoom(1.0)
                }
            case .twoPassLidarMacro:
                self.depthCaptureEnabled = Self.rearHasLiDAR
                if needsSwitch {
                    self.configure(mode: .rear48MP)
                }
            case .photometric4Led:
                self.depthCaptureEnabled = Self.rearHasLiDAR
                if needsSwitch {
                    self.configure(mode: .rear48MP)
                }
            case .frontTrueDepthIR:
                break
            }

            if command.lockAeWb {
                self.applyProfileAeWbLock(afterSwitchDelay: needsSwitch ? 0.55 : 0.0)
            } else {
                self.unlockRingExposureAndWhiteBalance()
            }
        }
    }

    /// Locks AE and WB cleanly for 4-LED photometric bursts or locked capture profiles.
    private func applyProfileAeWbLock(afterSwitchDelay delay: TimeInterval) {
        let performLock = { [weak self] in
            guard let self, let dev = self.activeDevice else { return }
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                if dev.isExposureModeSupported(.locked) {
                    dev.exposureMode = .locked
                    self.exposureLocked = true
                    self.ringLockedExposure = true
                }
                if dev.isWhiteBalanceModeSupported(.locked) {
                    let safeGains = self.clampedWhiteBalanceGains(dev.deviceWhiteBalanceGains, for: dev)
                    dev.setWhiteBalanceModeLocked(with: safeGains, completionHandler: nil)
                    self.whiteBalanceLocked = true
                    self.ringLockedWhiteBalance = true
                }
                self.ringLockActive = self.ringLockedExposure || self.ringLockedWhiteBalance
                self.syncLiveCameraReadouts()
            } catch {
                self.lastStatus = "AE/WB lock error: \(error.localizedDescription)"
            }
        }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: performLock)
        } else {
            performLock()
        }
    }

    /// Runs a fast platter-weighted luma-gradient focus sweep across working distances and locks focus.
    /// Solves empty black platters and prevents distant room walls from stealing focus on low-elevation rings.
    func runCalibrationFocusSweep(completion: ((Float) -> Void)? = nil) {
        focusOnPlatter(forCalibration: true, completion: completion)
    }

    func focusOnPlatter(forCalibration: Bool = false, completion: ((Float) -> Void)? = nil) {
        onMain {
            if self.isFocusingForCalibration {
                completion?(self.currentLensPosition)
                return
            }
            self.isFocusingForCalibration = true
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                guard let dev = self.activeDevice, dev.isLockingFocusWithCustomLensPositionSupported else {
                    DispatchQueue.main.async {
                        self.isFocusingForCalibration = false
                        completion?(self.currentLensPosition)
                    }
                    return
                }
                if let videoConn = self.videoOutput.connection(with: .video) {
                    videoConn.isEnabled = true
                    if videoConn.isCameraIntrinsicMatrixDeliverySupported {
                        videoConn.isCameraIntrinsicMatrixDeliveryEnabled = true
                    }
                }
                func waitForRunningAndSweep(_ attempt: Int) {
                    if self.session.isRunning || attempt >= 14 {
                        startSweepLoop()
                        return
                    }
                    self.sessionQueue.asyncAfter(deadline: .now() + 0.15) {
                        waitForRunningAndSweep(attempt + 1)
                    }
                }

                func startSweepLoop() {
                    let plan = CalibrationFocusROI.sweepPlan(
                        isUltraWide: self.lensInUse == .ultraWide,
                        isTelephoto: self.lensInUse == .telephoto
                    )
                    let coarseCandidates = plan.coarse

                    do {
                        try dev.lockForConfiguration()
                        if dev.isAutoFocusRangeRestrictionSupported {
                            dev.autoFocusRangeRestriction = .near
                        }
                        dev.unlockForConfiguration()
                    } catch {}

                    var bestPos: Float = max(plan.minPos, min(plan.maxPos, dev.lensPosition))
                    var bestScore: Double = -1.0

                    func finishSweep() {
                        let finalPos = max(plan.minPos, min(plan.maxPos, bestPos))
                        do {
                            try dev.lockForConfiguration()
                            dev.setFocusModeLocked(lensPosition: finalPos, completionHandler: nil)
                            dev.unlockForConfiguration()
                        } catch {}
                        if let videoConn = self.videoOutput.connection(with: .video),
                           !self.liveWanted && !videoConn.isCameraIntrinsicMatrixDeliverySupported {
                            videoConn.isEnabled = false
                        }
                        self.sessionQueue.asyncAfter(deadline: .now() + 0.14) {
                            DispatchQueue.main.async {
                                self.currentLensPosition = finalPos
                                self.focusLocked = true
                                self.focusSource = "platter"
                                self.isFocusingForCalibration = false
                                self.lastStatus = String(
                                    format: forCalibration ? "Cal Focus Locked %.2f" : "Platter Focus Locked %.2f",
                                    finalPos
                                )
                                completion?(finalPos)
                            }
                        }
                    }

                    func samplePositions(_ positions: [Float], _ idx: Int, done: @escaping () -> Void) {
                        guard idx < positions.count else {
                            done()
                            return
                        }
                        let pos = positions[idx]
                        do {
                            try dev.lockForConfiguration()
                            dev.setFocusModeLocked(lensPosition: max(0.0, min(1.0, pos)), completionHandler: nil)
                            dev.unlockForConfiguration()
                        } catch {
                            samplePositions(positions, idx + 1, done: done)
                            return
                        }
                        self.sessionQueue.asyncAfter(deadline: .now() + 0.11) {
                            self.shared.withLockUnchecked { s in
                                s.focusSweepForCalibration = forCalibration
                                s.focusSweepScoreAccum = 0
                                s.focusSweepScoreCount = 0
                                s.focusSweepSampling = true
                            }
                            self.sessionQueue.asyncAfter(deadline: .now() + 0.11) {
                                let score = self.shared.withLockUnchecked { s -> Double in
                                    s.focusSweepSampling = false
                                    guard s.focusSweepScoreCount > 0 else { return -1.0 }
                                    return s.focusSweepScoreAccum / Double(s.focusSweepScoreCount)
                                }
                                if score > bestScore {
                                    bestScore = score
                                    bestPos = pos
                                }
                                samplePositions(positions, idx + 1, done: done)
                            }
                        }
                    }

                    samplePositions(coarseCandidates, 0) {
                        let lo = max(plan.minPos, bestPos - plan.fineDelta)
                        let hi = min(plan.maxPos, bestPos + plan.fineDelta)
                        var fine: [Float] = []
                        if abs(lo - bestPos) >= 0.005 { fine.append(lo) }
                        if abs(hi - bestPos) >= 0.005 { fine.append(hi) }
                        samplePositions(fine, 0) {
                            finishSweep()
                        }
                    }
                }

                waitForRunningAndSweep(0)
            }
        }
    }

    /// Focus at normalized visual coordinates `(x, y)` in `[0, 1]` and lock the resulting lens position.
    func focusAndLockAtVisualPoint(x: Double, y: Double, completion: ((Float?, Bool) -> Void)? = nil) {
        onMain {
            guard !self.isFocusingForCalibration else {
                completion?(self.currentLensPosition, self.focusLocked)
                return
            }
            self.isFocusingForCalibration = true
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                guard let dev = self.activeDevice, dev.isFocusPointOfInterestSupported else {
                    DispatchQueue.main.async {
                        self.isFocusingForCalibration = false
                        completion?(nil, false)
                    }
                    return
                }
                let rot = Int(self.shared.withLockUnchecked { $0.captureRotationAngle }.rounded())
                guard let sp = CalibrationFocusROI.visualPointToSensorPoint(x: x, y: y, rotationDegrees: rot) else {
                    DispatchQueue.main.async {
                        self.isFocusingForCalibration = false
                        completion?(nil, false)
                    }
                    return
                }
                do {
                    try dev.lockForConfiguration()
                    if dev.position == .back && dev.isAutoFocusRangeRestrictionSupported {
                        dev.autoFocusRangeRestriction = .near
                    }
                    dev.focusPointOfInterest = CGPoint(x: sp.sx, y: sp.sy)
                    if dev.isFocusModeSupported(.autoFocus) {
                        dev.focusMode = .autoFocus
                    } else if dev.isFocusModeSupported(.continuousAutoFocus) {
                        dev.focusMode = .continuousAutoFocus
                    }
                    dev.unlockForConfiguration()
                } catch {
                    DispatchQueue.main.async {
                        self.isFocusingForCalibration = false
                        completion?(nil, false)
                    }
                    return
                }

                let deadline = Date().addingTimeInterval(1.2)
                func waitAndLock() {
                    if dev.isAdjustingFocus && Date() < deadline {
                        self.sessionQueue.asyncAfter(deadline: .now() + 0.05) { waitAndLock() }
                        return
                    }
                    let pos = max(0.0, min(1.0, dev.lensPosition))
                    var locked = false
                    do {
                        try dev.lockForConfiguration()
                        if dev.isLockingFocusWithCustomLensPositionSupported {
                            dev.setFocusModeLocked(lensPosition: pos, completionHandler: nil)
                            locked = true
                        } else if dev.isFocusModeSupported(.locked) {
                            dev.focusMode = .locked
                            locked = true
                        }
                        dev.unlockForConfiguration()
                    } catch {}
                    DispatchQueue.main.async {
                        self.currentLensPosition = pos
                        self.focusLocked = locked
                        self.focusSource = locked ? "point" : "auto"
                        self.isFocusingForCalibration = false
                        self.lastStatus = locked ? String(format: "Focus Locked %.2f", pos) : "Auto Focus"
                        completion?(pos, locked)
                    }
                }

                self.sessionQueue.asyncAfter(deadline: .now() + 0.12) { waitAndLock() }
            }
        }
    }

    /// Execute a Studio WebSocket `set_focus` command (`auto`, `platter`, `point`, or locked lens position).
    func applyRemoteFocus(_ command: RemoteFocusCommand, completion: ((Float?, Bool, String) -> Void)? = nil) {
        onMain {
            switch command {
            case .auto:
                self.unlockFocus()
                completion?(nil, false, "auto")
            case .platter:
                self.focusOnPlatter(forCalibration: false) { pos in
                    completion?(pos, self.focusLocked, self.focusSource)
                }
            case .locked(let pos):
                let clamped = max(0.0, min(1.0, pos))
                guard let dev = self.activeDevice, dev.isLockingFocusWithCustomLensPositionSupported else {
                    completion?(nil, false, "auto")
                    return
                }
                do {
                    try dev.lockForConfiguration()
                    dev.setFocusModeLocked(lensPosition: clamped) { _ in
                        DispatchQueue.main.async {
                            self.currentLensPosition = clamped
                            self.focusLocked = true
                            self.focusSource = "manual"
                            self.lastStatus = String(format: "Manual Focus %.2f", clamped)
                            completion?(clamped, true, "manual")
                        }
                    }
                    dev.unlockForConfiguration()
                } catch {
                    self.lastStatus = "Focus error: \(error.localizedDescription)"
                    completion?(nil, false, "auto")
                }
            case .point(let x, let y):
                self.focusAndLockAtVisualPoint(x: x, y: y) { pos, locked in
                    completion?(pos, locked, locked ? "point" : "auto")
                }
            }
        }
    }

    /// Execute a Studio WebSocket `set_exposure_bias` command in EV stops.
    func applyRemoteExposureBias(_ evBias: Float) {
        onMain {
            guard evBias.isFinite, let dev = self.activeDevice else { return }
            let clamped = max(dev.minExposureTargetBias, min(dev.maxExposureTargetBias, evBias))
            guard dev.minExposureTargetBias < dev.maxExposureTargetBias else { return }
            do {
                try dev.lockForConfiguration()
                dev.setExposureTargetBias(clamped) { _ in
                    DispatchQueue.main.async {
                        self.currentExposureBias = clamped
                    }
                }
                dev.unlockForConfiguration()
            } catch {
                self.lastStatus = "EV error: \(error.localizedDescription)"
            }
        }
    }

    private static func computeFullFrameLumaSharpness(
        _ pixelBuffer: CVPixelBuffer,
        rotationDegrees: Int = 90,
        forCalibration: Bool = true
    ) -> Double {
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 1 else { return 0.0 }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return 0.0 }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard width >= 16, height >= 16 else { return 0.0 }

        let roi = forCalibration
            ? CalibrationFocusROI.sensorRect(width: width, height: height, rotationDegrees: rotationDegrees)
            : CalibrationFocusROI.platterSensorRect(width: width, height: height, rotationDegrees: rotationDegrees)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var energy: Double = 0.0
        var count: Double = 0.0
        let stepY = max(2, (roi.maxY - roi.minY) / 90)
        let stepX = max(2, (roi.maxX - roi.minX) / 120)
        var y = roi.minY
        while y < roi.maxY {
            let row = ptr.advanced(by: y * bpr)
            let rowDown = ptr.advanced(by: (y + 2) * bpr)
            var x = roi.minX
            while x < roi.maxX {
                let v = Double(row[x])
                let dx = Double(row[x + 2]) - v
                let dy = Double(rowDown[x]) - v
                energy += dx * dx + dy * dy
                count += 1.0
                x += stepX
            }
            y += stepY
        }
        return count > 0 ? energy / count : 0.0
    }

    /// Capture a single full-resolution 48MP HEIF (or ProRAW pipeline HEIF) photo with optional LiDAR/TrueDepth depth + motion telemetry.
    /// The next photo can be taken as soon as this one is exposed, while it is still being saved.
    /// `shotId` is the name Studio gave the shot; without one, an accepted photo gets the next number.
    /// `started` runs on the main queue only when the camera really takes the photo, never for a refused press.
    /// `completion` gets the name of the photo, and no payload when there is no photo.
    func captureFullResolutionPhoto(
        shotId: String? = nil,
        remoteMeta: RemoteCaptureRequest? = nil,
        started: (() -> Void)? = nil,
        exposed: (() -> Void)? = nil,
        completion: @escaping (_ shotId: String?, _ payload: CapturedPhotoPayload?) -> Void
    ) {
        takePhoto(shotId: shotId, remoteMeta: remoteMeta, inBracket: false, started: started, exposed: exposed, completion: completion)
    }

    private func takePhoto(
        shotId: String?,
        remoteMeta: RemoteCaptureRequest? = nil,
        inBracket: Bool,
        started: (() -> Void)?,
        exposed: (() -> Void)? = nil,
        completion: @escaping (_ shotId: String?, _ payload: CapturedPhotoPayload?) -> Void
    ) {
        let thermal = ProcessInfo.processInfo.thermalState
        if (thermal == .serious || thermal == .critical),
           (sensorMode == .frontTrueDepth || activeCaptureProfile == .frontTrueDepthIR || activeCaptureProfile == .photometric4Led || remoteMeta?.requiresStrictThermalGuard == true) {
            onMain {
                self.lastStatus = "Thermal limit reached — capture aborted"
                self.onThermalAbort?("thermal_serious")
            }
            completion(nil, nil)
            return
        }

        if let reqLock = remoteMeta?.lockAeWb {
            if reqLock && !(exposureLocked && whiteBalanceLocked) {
                onMain { self.applyProfileAeWbLock(afterSwitchDelay: 0.0) }
            } else if !reqLock && ringLockActive {
                onMain { self.unlockRingExposureAndWhiteBalance() }
            }
        }

        let snapshot = CaptureSnapshot(
            motion: motion,
            camera: CameraCaptureMetadata(
                iso: currentISO,
                shutterSeconds: currentShutterSeconds,
                lensPosition: currentLensPosition,
                sensorMode: sensorMode.wireValue,
                isProRAW: useAppleProRAW && proRAWSupported,
                lidarAvailable: lidarAvailable,
                resolution: lastResolution,
                depthSource: remoteMeta?.depthSource,
                ledMask: remoteMeta?.ledMask,
                psGroupId: remoteMeta?.psGroupId
            )
        )
        // Close the shutter now, so a quick second tap waits for the answer to this one.
        onMain {
            self.undecidedPresses += 1
            self.publishPipelineState()
        }

        let waitForFocus = (shotId != nil && !inBracket && !focusLocked)
        let focusDeadline = Date().addingTimeInterval(0.35)

        func proceed() {
            let refusal = self.startPhoto(
                shotId: shotId, inBracket: inBracket, snapshot: snapshot, started: started, exposed: exposed, completion: completion
            )
            DispatchQueue.main.async {
                if let refusal { self.lastStatus = refusal }
                self.undecidedPresses -= 1
                self.publishPipelineState()
            }
            if refusal != nil { completion(nil, nil) }
        }

        func waitAndProceed() {
            if waitForFocus, let dev = self.activeDevice, dev.isAdjustingFocus, Date() < focusDeadline {
                self.sessionQueue.asyncAfter(deadline: .now() + 0.025) { waitAndProceed() }
                return
            }
            proceed()
        }

        sessionQueue.async { waitAndProceed() }
    }

    /// Runs on sessionQueue. Returns why the camera cannot take the photo, or nil when it is taking it.
    private func startPhoto(
        shotId: String?,
        inBracket: Bool,
        snapshot: CaptureSnapshot,
        started: (() -> Void)?,
        exposed: (() -> Void)? = nil,
        completion: @escaping (_ shotId: String?, _ payload: CapturedPhotoPayload?) -> Void
    ) -> String? {
        // capturePhoto(with:delegate:) throws when the camera is paused or interrupted.
        guard !shared.withLockUnchecked({ $0.sweepActive }) else {
            return "Continuous sweep running."
        }
        guard session.isRunning,
              let connection = photoOutput.connection(with: .video),
              connection.isEnabled, connection.isActive else {
            return "Camera not ready. Try again."
        }

        // All pictures of a focus stack are turned the same way, or they could not be combined.
        let angle = inBracket ? bracketRotationAngle ?? captureRotationAngle : captureRotationAngle
        if inBracket { bracketRotationAngle = angle }
        if connection.videoRotationAngle != angle, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }

        var snapshot = snapshot
        snapshot.camera.lens = lensInUse
        snapshot.camera.zoomFactor = lensZoom * Self.fullViewZoom(of: lensInUse)
        snapshot.camera.captureTimestampMs = currentServerAlignedTimestampMs()
        if let dev = activeDevice {
            let dur = CMTimeGetSeconds(dev.exposureDuration)
            if let valid = CalibrationIntrinsicsConverter.validExposureSeconds(dur) {
                snapshot.camera.exposureSeconds = valid
            }
        }
        snapshot.captureRotationAngle = Double(angle)

        let settings = makePhotoSettings()
        // Accept last: from here on the photo is taken, so only real photos use a number.
        let accepted = pipeline.accept(
            photoID: settings.uniqueID, shotId: shotId, inBracket: inBracket, snapshot: snapshot, onExposed: exposed
        ) { finished in
            if let problem = finished.problem {
                DispatchQueue.main.async { self.lastStatus = problem }
            }
            completion(finished.shotId, Self.payload(from: finished))
        }
        if case .failure(let refusal) = accepted { return refusal.message }

        DispatchQueue.main.async {
            let before = self.framing
            self.framing.photoTaken()
            if self.framing != before { self.saveFraming() }
            started?()
        }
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
        if depthCaptureEnabled && depthWorksNow {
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
        exposed: (() -> Void)? = nil,
        completion: @escaping (_ shotId: String?, _ images: [Data]) -> Void
    ) {
        // Remote shots arrive on another queue. Start on main, so the bracket's state changes stay in order.
        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                self.captureFocusBracket(
                    lensPositions: lensPositions, shotId: shotId, started: started, exposed: exposed, completion: completion
                )
            }
            return
        }
        guard !isSwitchingLens, !isContinuousSweepActive else {
            lastStatus = isContinuousSweepActive ? "Continuous sweep running…" : "Still changing the lens…"
            completion(nil, [])
            return
        }
        guard let dev = activeDevice, dev.isLockingFocusWithCustomLensPositionSupported else {
            captureFullResolutionPhoto(shotId: shotId, started: started, exposed: exposed) { name, payload in
                completion(name, payload.map { [$0.imageData] } ?? [])
            }
            return
        }
        let reserved = pipeline.reserveForBracket { [weak self] in
            DispatchQueue.main.async {
                self?.runFocusBracket(
                    on: dev, lensPositions: lensPositions, shotId: shotId, started: started, exposed: exposed, completion: completion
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
        exposed: (() -> Void)? = nil,
        completion: @escaping (_ shotId: String?, _ images: [Data]) -> Void
    ) {
        sessionQueue.async { self.bracketRotationAngle = nil }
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
                    let isFinalPlane = (idx == lensPositions.count - 1)
                    self.takePhoto(
                        shotId: name,
                        inBracket: true,
                        started: {
                            if !hasStarted { started?() }
                            hasStarted = true
                        },
                        exposed: isFinalPlane ? exposed : nil
                    ) { planeName, payload in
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

    // MARK: - Continuous 4K Zero-Blur Sweep (Contract C)

    /// Starts a paced continuous 4K + optional synchronized LiDAR depth burst capture.
    /// Locks focus, white balance, and crisp shutter (`<= 1/2000 s` clamped to device format ranges),
    /// saving pre-sweep camera settings for guaranteed restoration on stop, disconnect, interruption, or thermal backoff.
    func startContinuousSweep(
        config: ContinuousSweepConfig,
        target: CaptureTarget,
        pendingUploadCount: @escaping () -> Int,
        onFrame: @escaping (_ shotId: String, _ payload: CapturedPhotoPayload, _ target: CaptureTarget, _ config: ContinuousSweepConfig) -> Void,
        onEnded: @escaping (_ sweepId: String, _ reason: ContinuousSweepLifecycle.StopReason) -> Void
    ) {
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal != .serious && thermal != .critical else {
            onEnded(config.sweepId, .thermalThrottled)
            return
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.teardownContinuousSweepOnSessionQueue(reason: .replaced)

            guard self.session.isRunning, let dev = self.activeDevice else {
                DispatchQueue.main.async {
                    self.lastStatus = "Camera not ready for continuous sweep"
                    onEnded(config.sweepId, .cameraInterrupted)
                }
                return
            }

            let preLockFlags: (Bool, Bool, Bool) = DispatchQueue.main.sync {
                (self.exposureLocked, self.focusLocked, self.whiteBalanceLocked)
            }
            let savedState = SavedPreSweepCameraState(
                focusMode: dev.focusMode,
                lensPosition: dev.lensPosition,
                exposureMode: dev.exposureMode,
                exposureDuration: dev.exposureDuration,
                iso: dev.iso,
                whiteBalanceMode: dev.whiteBalanceMode,
                whiteBalanceGains: self.clampedWhiteBalanceGains(dev.deviceWhiteBalanceGains, for: dev),
                wasExposureLocked: preLockFlags.0,
                wasFocusLocked: preLockFlags.1,
                wasWhiteBalanceLocked: preLockFlags.2
            )
            self.savedPreSweepState = savedState

            // Lock AF, WB, and crisp <= 1/2000 s shutter safely clamped to the device's active format.
            var lockedExposureSeconds = CMTimeGetSeconds(dev.exposureDuration)
            var lockedISO = dev.iso
            do {
                try dev.lockForConfiguration()
                if dev.isLockingFocusWithCustomLensPositionSupported {
                    dev.setFocusModeLocked(lensPosition: max(0.0, min(1.0, dev.lensPosition)), completionHandler: nil)
                } else if dev.isFocusModeSupported(.locked) {
                    dev.focusMode = .locked
                }
                if dev.isWhiteBalanceModeSupported(.locked) {
                    let safeGains = self.clampedWhiteBalanceGains(dev.deviceWhiteBalanceGains, for: dev)
                    dev.setWhiteBalanceModeLocked(with: safeGains, completionHandler: nil)
                }
                let fmt = dev.activeFormat
                if dev.isExposureModeSupported(.custom),
                   let crisp = CalibrationIntrinsicsConverter.crispShutterSettings(
                       targetShutterSeconds: 1.0 / 2000.0,
                       minDuration: CMTimeGetSeconds(fmt.minExposureDuration),
                       maxDuration: CMTimeGetSeconds(fmt.maxExposureDuration),
                       currentDuration: CMTimeGetSeconds(dev.exposureDuration),
                       currentISO: dev.iso,
                       minISO: fmt.minISO,
                       maxISO: fmt.maxISO
                   ) {
                    let durTime = CMTimeMakeWithSeconds(crisp.duration, preferredTimescale: 1_000_000)
                    dev.setExposureModeCustom(duration: durTime, iso: crisp.iso, completionHandler: nil)
                    lockedExposureSeconds = crisp.duration
                    lockedISO = crisp.iso
                } else if dev.isExposureModeSupported(.locked) {
                    dev.exposureMode = .locked
                }
                dev.unlockForConfiguration()
            } catch {
                Self.logger.error("Continuous sweep camera lock failed: \(error.localizedDescription, privacy: .public)")
                self.restorePreSweepCameraStateOnSessionQueue()
                DispatchQueue.main.async {
                    self.lastStatus = "Sweep lock error: \(error.localizedDescription)"
                    onEnded(config.sweepId, .cameraInterrupted)
                }
                return
            }

            let useDepthSync = self.depthCaptureEnabled
                && self.depthWorksNow
                && self.session.outputs.contains(self.depthDataOutput)

            self.session.beginConfiguration()
            self.videoOutput.alwaysDiscardsLateVideoFrames = true
            self.videoOutput.automaticallyConfiguresOutputBufferDimensions = true
            self.videoOutput.deliversPreviewSizedOutputBuffers = false
            if let videoConn = self.videoOutput.connection(with: .video) {
                videoConn.isEnabled = true
                if videoConn.isCameraIntrinsicMatrixDeliverySupported {
                    videoConn.isCameraIntrinsicMatrixDeliveryEnabled = true
                }
            }
            if useDepthSync {
                self.depthDataOutput.connection(with: .depthData)?.isEnabled = true
                self.videoOutput.setSampleBufferDelegate(nil, queue: nil)
                self.depthDataOutput.setDelegate(nil, callbackQueue: nil)
                let sync = AVCaptureDataOutputSynchronizer(dataOutputs: [self.videoOutput, self.depthDataOutput])
                sync.setDelegate(self, queue: self.sweepSyncQueue)
                self.sweepSynchronizer = sync
            } else {
                self.sweepSynchronizer = nil
                self.videoOutput.setSampleBufferDelegate(self, queue: self.liveQueue)
            }
            self.session.commitConfiguration()

            self.shared.withLockUnchecked { s in
                s.sweepActive = true
                s.sweepUsesSynchronizer = useDepthSync
                s.sweepConfig = config
                s.sweepTarget = target
                s.sweepShotsCaptured = 0
                s.sweepLastFrameTime = 0
                s.sweepInFlightEncodes = 0
                s.currentLens = self.lensInUse
                s.currentZoomFactor = self.lensZoom * Self.fullViewZoom(of: self.lensInUse)
                s.sweepPendingUploadCount = pendingUploadCount
                s.sweepOnFrame = onFrame
                s.sweepOnEnded = onEnded
            }

            DispatchQueue.main.async {
                self.isContinuousSweepActive = true
                self.continuousSweepShotsCaptured = 0
                self.exposureLocked = true
                self.focusLocked = true
                self.whiteBalanceLocked = true
                if lockedExposureSeconds.isFinite && lockedExposureSeconds > 0 {
                    self.currentShutterSeconds = lockedExposureSeconds
                }
                if lockedISO.isFinite && lockedISO > 0 {
                    self.currentISO = lockedISO
                }
                let displayRing = max(1, min(config.totalRings, config.ringIndex > 0 ? config.ringIndex : 1))
                self.lastStatus = "Continuous Sweep · Ring \(displayRing)/\(config.totalRings)"
            }
        }
    }

    /// Idempotently stops any active continuous sweep and restores camera exposure, focus, WB, and outputs.
    func stopContinuousSweep(reason: ContinuousSweepLifecycle.StopReason) {
        // Immediately gate further frame admission before sessionQueue runs.
        shared.withLockUnchecked { $0.sweepActive = false }
        sessionQueue.async { [weak self] in
            self?.teardownContinuousSweepOnSessionQueue(reason: reason)
        }
    }

    /// sessionQueue only.
    private func teardownContinuousSweepOnSessionQueue(reason: ContinuousSweepLifecycle.StopReason) {
        let endedInfo: (String, ((String, ContinuousSweepLifecycle.StopReason) -> Void)?)? = shared.withLockUnchecked { s in
            guard let config = s.sweepConfig else {
                s.sweepActive = false
                s.sweepUsesSynchronizer = false
                return nil
            }
            let cb = s.sweepOnEnded
            s.sweepActive = false
            s.sweepUsesSynchronizer = false
            s.sweepConfig = nil
            s.sweepTarget = nil
            s.sweepShotsCaptured = 0
            s.sweepLastFrameTime = 0
            s.sweepPendingUploadCount = nil
            s.sweepOnFrame = nil
            s.sweepOnEnded = nil
            return (config.sweepId, cb)
        }

        guard endedInfo != nil || sweepSynchronizer != nil || savedPreSweepState != nil else { return }

        sweepSynchronizer?.setDelegate(nil, queue: nil)
        sweepSynchronizer = nil

        session.beginConfiguration()
        videoOutput.automaticallyConfiguresOutputBufferDimensions = false
        videoOutput.deliversPreviewSizedOutputBuffers = true
        videoOutput.setSampleBufferDelegate(self, queue: liveQueue)
        if let videoConn = videoOutput.connection(with: .video) {
            if videoConn.isCameraIntrinsicMatrixDeliverySupported {
                videoConn.isCameraIntrinsicMatrixDeliveryEnabled = false
            }
            videoConn.isEnabled = liveWanted
        }
        if session.outputs.contains(depthDataOutput) {
            depthDataOutput.setDelegate(self, callbackQueue: depthQueue)
            depthDataOutput.connection(with: .depthData)?.isEnabled = depthIsOn
        }
        session.commitConfiguration()

        restorePreSweepCameraStateOnSessionQueue()

        DispatchQueue.main.async {
            self.isContinuousSweepActive = false
            self.continuousSweepShotsCaptured = 0
            if let endedInfo {
                self.lastStatus = reason == .completed
                    ? "Sweep ring complete"
                    : "Sweep stopped (\(reason.rawValue))"
                endedInfo.1?(endedInfo.0, reason)
            }
        }
    }

    /// sessionQueue only. Restores prior focus, exposure, and white balance modes & values.
    private func restorePreSweepCameraStateOnSessionQueue() {
        guard let saved = savedPreSweepState else { return }
        savedPreSweepState = nil
        guard let dev = activeDevice else {
            DispatchQueue.main.async {
                self.exposureLocked = saved.wasExposureLocked
                self.focusLocked = saved.wasFocusLocked
                self.whiteBalanceLocked = saved.wasWhiteBalanceLocked
            }
            return
        }
        do {
            try dev.lockForConfiguration()
            defer { dev.unlockForConfiguration() }
            if saved.wasFocusLocked {
                if dev.isLockingFocusWithCustomLensPositionSupported {
                    dev.setFocusModeLocked(lensPosition: max(0.0, min(1.0, saved.lensPosition)), completionHandler: nil)
                } else if dev.isFocusModeSupported(.locked) {
                    dev.focusMode = .locked
                }
            } else if dev.isFocusModeSupported(.continuousAutoFocus) {
                dev.focusMode = .continuousAutoFocus
            }

            if saved.wasExposureLocked {
                if saved.exposureMode == .custom, dev.isExposureModeSupported(.custom) {
                    let fmt = dev.activeFormat
                    let clampedISO = max(fmt.minISO, min(fmt.maxISO, saved.iso))
                    let durSec = max(
                        CMTimeGetSeconds(fmt.minExposureDuration),
                        min(CMTimeGetSeconds(fmt.maxExposureDuration), CMTimeGetSeconds(saved.exposureDuration))
                    )
                    if durSec.isFinite && durSec > 0 {
                        let durTime = CMTimeMakeWithSeconds(durSec, preferredTimescale: 1_000_000)
                        dev.setExposureModeCustom(duration: durTime, iso: clampedISO, completionHandler: nil)
                    } else if dev.isExposureModeSupported(.locked) {
                        dev.exposureMode = .locked
                    }
                } else if dev.isExposureModeSupported(.locked) {
                    dev.exposureMode = .locked
                }
            } else if dev.isExposureModeSupported(.continuousAutoExposure) {
                dev.exposureMode = .continuousAutoExposure
            }

            if saved.wasWhiteBalanceLocked {
                if dev.isWhiteBalanceModeSupported(.locked) {
                    let safeGains = clampedWhiteBalanceGains(saved.whiteBalanceGains, for: dev)
                    dev.setWhiteBalanceModeLocked(with: safeGains, completionHandler: nil)
                }
            } else if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                dev.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        } catch {
            Self.logger.error("Restore pre-sweep camera state failed: \(error.localizedDescription, privacy: .public)")
        }

        DispatchQueue.main.async {
            self.exposureLocked = saved.wasExposureLocked
            self.focusLocked = saved.wasFocusLocked
            self.whiteBalanceLocked = saved.wasWhiteBalanceLocked
            self.syncLiveCameraReadouts()
        }
    }

    private func extractCalibrationMetadata(
        from calibrationData: AVCameraCalibrationData?
    ) -> (intrinsics: [[Double]]?, refDims: [Double]?) {
        guard let cal = calibrationData else { return (nil, nil) }
        let intrinsics = CalibrationIntrinsicsConverter.rowMajorIntrinsics(from: cal.intrinsicMatrix)
        let dims = cal.intrinsicMatrixReferenceDimensions
        let refDims = CalibrationIntrinsicsConverter.validReferenceDimensions(
            width: Double(dims.width),
            height: Double(dims.height)
        )
        return (intrinsics, refDims)
    }

    private func extractSampleBufferIntrinsics(
        _ sampleBuffer: CMSampleBuffer,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> (intrinsics: [[Double]]?, refDims: [Double]?) {
        guard let rawAttachment = CMGetAttachment(
            sampleBuffer,
            key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
            attachmentModeOut: nil
        ) as? Data,
              rawAttachment.count == MemoryLayout<matrix_float3x3>.size else {
            return (nil, nil)
        }
        var matrix = matrix_float3x3()
        _ = withUnsafeMutableBytes(of: &matrix) { dst in
            rawAttachment.copyBytes(to: dst)
        }
        guard let intrinsics = CalibrationIntrinsicsConverter.rowMajorIntrinsics(from: matrix) else {
            return (nil, nil)
        }
        let refDims = CalibrationIntrinsicsConverter.validReferenceDimensions(
            width: Double(pixelWidth),
            height: Double(pixelHeight)
        )
        return (intrinsics, refDims)
    }

    private func handleSweepSampleBuffer(_ sampleBuffer: CMSampleBuffer, depthData: AVDepthData?) {
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical {
            stopContinuousSweep(reason: .thermalThrottled)
            return
        }

        let now = CACurrentMediaTime()
        let admission: (
            config: ContinuousSweepConfig,
            target: CaptureTarget,
            shotId: String,
            shotCountAfter: Int,
            reachedTarget: Bool,
            motion: MotionTelemetry,
            rotationAngle: Double,
            onFrame: (_ shotId: String, _ payload: CapturedPhotoPayload, _ target: CaptureTarget, _ config: ContinuousSweepConfig) -> Void
        )? = shared.withLockUnchecked { s in
            guard s.sweepActive,
                  let config = s.sweepConfig,
                  let target = s.sweepTarget,
                  let onFrame = s.sweepOnFrame,
                  s.sweepShotsCaptured < config.targetShots else {
                return nil
            }
            if s.sweepLastFrameTime > 0 && (now - s.sweepLastFrameTime) < config.frameIntervalSeconds {
                return nil
            }
            guard s.sweepInFlightEncodes < Self.maxSweepInFlightEncodes else {
                return nil
            }
            if let pendingCount = s.sweepPendingUploadCount?(),
               pendingCount >= UploadQueue.defaultMaxQueuedCount - Self.sweepUploadHeadroomReserve {
                return nil
            }
            let shotIdx = s.sweepShotsCaptured
            s.sweepShotsCaptured += 1
            s.sweepLastFrameTime = now
            s.sweepInFlightEncodes += 1
            let reached = s.sweepShotsCaptured >= config.targetShots
            return (
                config,
                target,
                config.shotId(index: shotIdx),
                s.sweepShotsCaptured,
                reached,
                s.latestMotion,
                Double(s.captureRotationAngle),
                onFrame
            )
        }

        guard let job = admission else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            shared.withLockUnchecked { $0.sweepInFlightEncodes = max(0, $0.sweepInFlightEncodes - 1) }
            return
        }

        let captureMs = currentServerAlignedTimestampMs()
        let dev = activeDevice
        let isoVal = dev?.iso ?? 100
        let exposureDur = dev.map { CMTimeGetSeconds($0.exposureDuration) } ?? (1.0 / 2000.0)
        let validExposure = CalibrationIntrinsicsConverter.validExposureSeconds(exposureDur)
        let lensPos = dev?.lensPosition ?? 0.5
        let pixW = CVPixelBufferGetWidth(pixelBuffer)
        let pixH = CVPixelBufferGetHeight(pixelBuffer)

        var calMeta = extractCalibrationMetadata(from: depthData?.cameraCalibrationData)
        if calMeta.intrinsics == nil {
            calMeta = extractSampleBufferIntrinsics(sampleBuffer, pixelWidth: pixW, pixelHeight: pixH)
        }

        let cameraState = shared.withLockUnchecked { ($0.currentLens, $0.currentZoomFactor) }
        let isFrontTD = (cameraState.0 == .front)
        let resolvedDepthSource = RemoteCaptureRequest.resolveDepthSource(
            requested: nil,
            isFrontTrueDepth: isFrontTD,
            hasDepthData: depthData != nil
        )
        let sensorWire = isFrontTD ? CaptureSensorMode.frontTrueDepth.wireValue : CaptureSensorMode.rear48MP.wireValue
        let cameraMeta = CameraCaptureMetadata(
            iso: isoVal,
            shutterSeconds: validExposure ?? (1.0 / 2000.0),
            lensPosition: lensPos,
            sensorMode: sensorWire,
            isProRAW: false,
            lidarAvailable: depthData != nil,
            resolution: "\(pixW)×\(pixH)",
            zoomFactor: cameraState.1,
            lens: cameraState.0,
            calibrationIntrinsics: calMeta.intrinsics,
            calibrationRefDims: calMeta.refDims,
            captureTimestampMs: captureMs,
            exposureSeconds: validExposure,
            depthSource: resolvedDepthSource
        )

        // Encode outside the camera callback queue inside an autoreleasepool to bound peak RAM.
        processingQueue.async { [weak self] in
            defer {
                self?.shared.withLockUnchecked { s in
                    s.sweepInFlightEncodes = max(0, s.sweepInFlightEncodes - 1)
                }
            }
            guard let self else { return }
            autoreleasepool {
                let orientation: CGImagePropertyOrientation
                switch Int(job.rotationAngle.rounded()) {
                case 90: orientation = .right
                case 180: orientation = .down
                case 270: orientation = .left
                default: orientation = .up
                }
                let ciImage = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
                guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return }
                let qualityKey = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)

                let encodedData: Data
                let fileExt: String
                let mimeType: String
                if let heif = self.liveContext.heifRepresentation(
                    of: ciImage,
                    format: .RGBA8,
                    colorSpace: colorSpace,
                    options: [qualityKey: 0.88]
                ) {
                    encodedData = heif
                    fileExt = "heic"
                    mimeType = "image/heic"
                } else if let jpeg = self.liveContext.jpegRepresentation(
                    of: ciImage,
                    colorSpace: colorSpace,
                    options: [qualityKey: 0.90]
                ) {
                    encodedData = jpeg
                    fileExt = "jpg"
                    mimeType = "image/jpeg"
                } else {
                    return
                }

                let depthTuple = depthData.flatMap {
                    self.extractFloat32Depth(
                        $0,
                        motionSnapshot: job.motion,
                        captureRotationAngle: job.rotationAngle
                    )
                }
                let payload = CapturedPhotoPayload(
                    imageData: encodedData,
                    fileExtension: fileExt,
                    mimeType: mimeType,
                    depthBin: depthTuple?.0,
                    depthMeta: depthTuple?.1,
                    motionMeta: job.motion.toJSONString(),
                    cameraMeta: cameraMeta.toJSONString(),
                    sensorMode: sensorWire,
                    depthSource: resolvedDepthSource,
                    ledMask: nil,
                    psGroupId: nil,
                    exposureSeconds: validExposure,
                    iso: isoVal.isFinite && isoVal > 0 ? Double(isoVal) : nil
                )
                DispatchQueue.main.async {
                    if self.isContinuousSweepActive {
                        self.continuousSweepShotsCaptured = job.shotCountAfter
                    }
                    job.onFrame(job.shotId, payload, job.target, job.config)
                }
            }
        }

        if job.reachedTarget {
            stopContinuousSweep(reason: .completed)
        }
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

    private func extractFloat32Depth(
        _ depthData: AVDepthData,
        motionSnapshot: MotionTelemetry,
        captureRotationAngle: Double
    ) -> (Data, String)? {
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

        let metaObj = CaptureTelemetry.depthMetadataDictionary(
            width: w,
            height: h,
            isFiltered: converted.isDepthDataFiltered,
            accuracy: converted.depthDataAccuracy == .absolute ? "absolute" : "relative",
            captureRotationAngle: captureRotationAngle,
            motion: motionSnapshot.toJSONDictionary()
        )
        let metaData = try? JSONSerialization.data(withJSONObject: metaObj)
        let fallbackOrientation = CaptureTelemetry.exifOrientation(forCaptureRotationAngle: captureRotationAngle)
        let metaStr = metaData.flatMap { String(data: $0, encoding: .utf8) }
            ?? "{\"width\":\(w),\"height\":\(h),\"orientation\":\(fallbackOrientation)}"
        return (packed, metaStr)
    }
}

extension PrecisionCameraController: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings
    ) {
        let exposureMs = currentServerAlignedTimestampMs()
        pipeline.update(photoID: resolvedSettings.uniqueID) { parts in
            parts.captureTimestampMs = exposureMs
        }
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

        let depth = photo.depthData.flatMap {
            extractFloat32Depth(
                $0,
                motionSnapshot: snapshot.motion,
                captureRotationAngle: snapshot.captureRotationAngle
            )
        }
        var calMeta = extractCalibrationMetadata(from: photo.cameraCalibrationData ?? photo.depthData?.cameraCalibrationData)
        if calMeta.intrinsics == nil {
            let cached = shared.withLockUnchecked { ($0.cachedIntrinsics, $0.cachedRefDims) }
            if let k = cached.0 {
                calMeta = (k, cached.1)
            }
        }
        let exifExposure: Double? = {
            if let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any],
               let num = exif[kCGImagePropertyExifExposureTime as String] as? NSNumber {
                return CalibrationIntrinsicsConverter.validExposureSeconds(num.doubleValue)
            }
            return nil
        }()
        let fallbackExposure = activeDevice.flatMap {
            CalibrationIntrinsicsConverter.validExposureSeconds(CMTimeGetSeconds($0.exposureDuration))
        } ?? CalibrationIntrinsicsConverter.validExposureSeconds(snapshot.camera.shutterSeconds)
        let resolvedExposure = exifExposure ?? fallbackExposure
        let exifISO: Float? = {
            if let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any],
               let ratings = exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber],
               let first = ratings.first,
               first.floatValue.isFinite, first.floatValue > 0 {
                return first.floatValue
            }
            return nil
        }()
        let resolvedISO = exifISO ?? activeDevice.flatMap { ($0.iso.isFinite && $0.iso > 0) ? $0.iso : nil }
        let fallbackTimestampMs = snapshot.camera.captureTimestampMs ?? currentServerAlignedTimestampMs()

        let data = photo.fileDataRepresentation()
        pipeline.update(photoID: photoID) { parts in
            if let depth {
                parts.depthBin = depth.0
                parts.depthMeta = depth.1
            }
            if let intrinsics = calMeta.intrinsics {
                parts.calibrationIntrinsics = intrinsics
            }
            if let refDims = calMeta.refDims {
                parts.calibrationRefDims = refDims
            }
            if parts.captureTimestampMs == nil {
                parts.captureTimestampMs = fallbackTimestampMs
            }
            if let resolvedExposure {
                parts.actualExposureSeconds = resolvedExposure
            }
            if let resolvedISO {
                parts.actualISO = resolvedISO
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
        var camera = finished.snapshot.camera
        if let intrinsics = parts.calibrationIntrinsics {
            camera.calibrationIntrinsics = intrinsics
        }
        if let refDims = parts.calibrationRefDims {
            camera.calibrationRefDims = refDims
        }
        if let captureMs = parts.captureTimestampMs {
            camera.captureTimestampMs = captureMs
        }
        if let actualExposure = parts.actualExposureSeconds {
            camera.exposureSeconds = actualExposure
        }
        let effectiveISO = parts.actualISO ?? camera.iso
        let isFrontTD = (camera.lens == .front || camera.sensorMode == CaptureSensorMode.frontTrueDepth.wireValue)
        let resolvedDepthSource = RemoteCaptureRequest.resolveDepthSource(
            requested: camera.depthSource,
            isFrontTrueDepth: isFrontTD,
            hasDepthData: parts.depthBin != nil
        )
        camera.depthSource = resolvedDepthSource
        let resolvedCamera = CameraCaptureMetadata(
            iso: effectiveISO,
            shutterSeconds: camera.shutterSeconds,
            lensPosition: camera.lensPosition,
            sensorMode: camera.sensorMode,
            isProRAW: camera.isProRAW,
            lidarAvailable: camera.lidarAvailable,
            resolution: camera.resolution,
            zoomFactor: camera.zoomFactor,
            lens: camera.lens,
            calibrationIntrinsics: camera.calibrationIntrinsics,
            calibrationRefDims: camera.calibrationRefDims,
            captureTimestampMs: camera.captureTimestampMs,
            exposureSeconds: camera.exposureSeconds,
            depthSource: resolvedDepthSource,
            ledMask: camera.ledMask,
            psGroupId: camera.psGroupId
        )
        return CapturedPhotoPayload(
            imageData: imageData,
            fileExtension: isProcessed ? "heic" : "dng",
            mimeType: isProcessed ? "image/heic" : "image/x-adobe-dng",
            depthBin: parts.depthBin,
            depthMeta: parts.depthMeta,
            motionMeta: finished.snapshot.motion.toJSONString(),
            cameraMeta: resolvedCamera.toJSONString(),
            sensorMode: resolvedCamera.sensorMode,
            depthSource: resolvedDepthSource,
            ledMask: resolvedCamera.ledMask,
            psGroupId: resolvedCamera.psGroupId,
            exposureSeconds: resolvedCamera.exposureSeconds ?? resolvedCamera.shutterSeconds,
            iso: effectiveISO.isFinite && effectiveISO > 0 ? Double(effectiveISO) : nil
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

extension PrecisionCameraController: AVCaptureDataOutputSynchronizerDelegate {
    func dataOutputSynchronizer(
        _ synchronizer: AVCaptureDataOutputSynchronizer,
        didOutput synchronizedDataCollection: AVCaptureSynchronizedDataCollection
    ) {
        guard let syncedVideo = synchronizedDataCollection.synchronizedData(for: videoOutput) as? AVCaptureSynchronizedSampleBufferData,
              !syncedVideo.sampleBufferWasDropped else {
            return
        }
        let syncedDepth = synchronizedDataCollection.synchronizedData(for: depthDataOutput) as? AVCaptureSynchronizedDepthData
        let depthData = (syncedDepth?.depthDataWasDropped == false) ? syncedDepth?.depthData : nil
        handleSweepSampleBuffer(syncedVideo.sampleBuffer, depthData: depthData)
    }
}

extension PrecisionCameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = CACurrentMediaTime()
        if let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) {
            let shouldCache = shared.withLockUnchecked {
                $0.cachedIntrinsics == nil || (now - $0.cachedIntrinsicsAt) >= 0.35
            }
            if shouldCache {
                let meta = extractSampleBufferIntrinsics(
                    sampleBuffer,
                    pixelWidth: CVPixelBufferGetWidth(pixels),
                    pixelHeight: CVPixelBufferGetHeight(pixels)
                )
                if let k = meta.intrinsics {
                    shared.withLockUnchecked { s in
                        s.cachedIntrinsics = k
                        s.cachedRefDims = meta.refDims
                        s.cachedIntrinsicsAt = now
                    }
                }
            }
            let sweepInfo = shared.withLockUnchecked { ($0.focusSweepSampling, $0.focusSweepForCalibration) }
            if sweepInfo.0 {
                let score = Self.computeFullFrameLumaSharpness(
                    pixels,
                    rotationDegrees: liveRotation,
                    forCalibration: sweepInfo.1
                )
                shared.withLockUnchecked { s in
                    s.focusSweepScoreAccum += score
                    s.focusSweepScoreCount += 1
                }
            }
        }
        let sweepFallback = shared.withLockUnchecked { $0.sweepActive && !$0.sweepUsesSynchronizer }
        if sweepFallback {
            handleSweepSampleBuffer(sampleBuffer, depthData: nil)
            return
        }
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
