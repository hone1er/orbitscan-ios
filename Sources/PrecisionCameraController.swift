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

    func toJSONString() -> String? {
        let dict: [String: Any] = [
            "iso": round(Double(iso) * 10) / 10,
            "shutter_s": round(shutterSeconds * 1_000_000) / 1_000_000,
            "focus_lens_position": round(Double(lensPosition) * 1000) / 1000,
            "sensor_mode": sensorMode,
            "pro_raw": isProRAW,
            "lidar_available": lidarAvailable,
            "resolution": resolution,
            "zoom_factor": round(zoomFactor * 100) / 100,
            "lens": lens.rawValue,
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
    @Published var exposureLocked = false
    @Published var focusLocked = false
    @Published var whiteBalanceLocked = false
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

    /// Receives small JPEG pictures for Studio's live view. Photos never go through this path.
    var onLiveFrame: ((Data) -> Void)?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let liveQueue = DispatchQueue(label: "org.orbitscan.ios.camera.live", qos: .utility)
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
    }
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
            let r = dm.attitude.rotationMatrix
            let sign = (self.activeLens == .front) ? 1.0 : -1.0
            let camX = sign * r.m13
            let camY = sign * r.m23
            let az = hypot(camX, camY) >= 0.08
                ? (atan2(camY, camX) * radToDeg + 360.0).truncatingRemainder(dividingBy: 360.0)
                : self.motion.cameraAzimuthDeg
            self.motion = MotionTelemetry(
                gravityX: g.x,
                gravityY: g.y,
                gravityZ: g.z,
                pitchDeg: dm.attitude.pitch * radToDeg,
                rollDeg: dm.attitude.roll * radToDeg,
                yawDeg: dm.attitude.yaw * radToDeg,
                cameraAzimuthDeg: az,
                tiltElevationDeg: elev,
                uprightAngle: Horizon.uprightAngle(
                    cameraAngle: Double(self.captureRotationAngle), isFront: self.activeLens == .front
                )
            )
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
                    self.show(text)
                }
            }
            if onlyWhenIdle, self.pipeline.inFlightCount > 0 {
                giveUp(Self.stillSaving)
                return
            }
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
                self.videoOutput.connection(with: .video)?.isEnabled = self.liveWanted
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
            }
        }
    }

    /// A lens keeps its settings from the last time it was used. Start from automatic, as the screen shows.
    private static func startFresh(_ device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        device.videoZoomFactor = 1
        let center = CGPoint(x: 0.5, y: 0.5)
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
        guard !isCapturingBracket, !isSwitchingLens else { return }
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
        guard !isCapturingBracket else { return }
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

    /// A zoom asked for in Studio, as the user reads it. Takes the lens that has a button for it.
    func setRemoteZoom(_ requestedZoom: Double) {
        guard requestedZoom.isFinite, !isCapturingBracket, !isSwitchingLens else { return }
        if let stop = zoomStops.first(where: { CameraZoom.isSame($0.zoom, requestedZoom) }) {
            select(stop)
        } else {
            setLensZoom(requestedZoom / Self.fullViewZoom(of: activeLens))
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
        guard !isCapturingBracket, !isSwitchingLens else { return }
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
    /// `completion` runs on the main queue once the lens is free, also when the camera was not running.
    func pauseSession(completion: (() -> Void)? = nil) {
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

    /// Focus, exposure and white balance back to automatic, looking at the middle of the picture.
    func resetToAuto() {
        guard let dev = activeDevice, !isCapturingBracket, (try? dev.lockForConfiguration()) != nil else { return }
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
        guard let dev = activeDevice, let previewLayer, !isCapturingBracket, !isSwitchingLens else { return false }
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

    /// Capture a single full-resolution 48MP HEIF (or ProRAW pipeline HEIF) photo with optional LiDAR depth + motion telemetry.
    /// The next photo can be taken as soon as this one is exposed, while it is still being saved.
    /// `shotId` is the name Studio gave the shot; without one, an accepted photo gets the next number.
    /// `started` runs on the main queue only when the camera really takes the photo, never for a refused press.
    /// `completion` gets the name of the photo, and no payload when there is no photo.
    func captureFullResolutionPhoto(
        shotId: String? = nil,
        started: (() -> Void)? = nil,
        exposed: (() -> Void)? = nil,
        completion: @escaping (_ shotId: String?, _ payload: CapturedPhotoPayload?) -> Void
    ) {
        takePhoto(shotId: shotId, inBracket: false, started: started, exposed: exposed, completion: completion)
    }

    private func takePhoto(
        shotId: String?,
        inBracket: Bool,
        started: (() -> Void)?,
        exposed: (() -> Void)? = nil,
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
        guard !isSwitchingLens else {
            lastStatus = "Still changing the lens…"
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
