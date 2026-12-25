// SPDX-License-Identifier: MPL-2.0
import Foundation
import simd

/// Validated parameters for a continuous-sweep capture ring requested by OrbitScan Studio (Contract C).
struct ContinuousSweepConfig: Equatable {
    static let minSpeedDegS: Double = 5.0
    static let maxSpeedDegS: Double = 90.0
    static let minTargetShots: Int = 6
    static let maxTargetShots: Int = 180
    static let minFrameIntervalSeconds: Double = 0.05

    let sweepId: String
    let ringIndex: Int
    let totalRings: Int
    let armDeg: Double
    let speedDegS: Double
    let targetShots: Int

    /// Expected duration of a full 360-degree sweep at `speedDegS`.
    var sweepDurationSeconds: Double {
        360.0 / speedDegS
    }

    /// Pacing interval between burst frames to hit `targetShots` evenly across 360 degrees.
    var frameIntervalSeconds: Double {
        max(Self.minFrameIntervalSeconds, sweepDurationSeconds / Double(targetShots))
    }

    /// Stable, filesystem-safe shot identifier for frame `index` (0-based) within this ring.
    func shotId(index: Int) -> String {
        let safeIndex = max(0, index)
        return String(format: "%@_r%d_s%03d", sweepId, ringIndex, safeIndex)
    }

    /// Validates a `sweep_id` so it can never inject path separators, control characters, or excessive length.
    static func isValidSweepId(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || scalar.value == 0x5F // _
                || scalar.value == 0x2D // -
        }
    }

    /// Parses and bounds-checks a Studio `start_continuous_sweep` WebSocket payload.
    static func parse(wsPayload msg: [String: Any]) -> ContinuousSweepConfig? {
        guard let rawId = msg["sweep_id"] as? String else { return nil }
        let trimmedId = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidSweepId(trimmedId) else { return nil }

        let ringIndex = max(0, min(99, parseInt(msg["ring_index"]) ?? 0))
        let totalRings = max(1, min(100, parseInt(msg["total_rings"]) ?? 1))

        let rawArm = parseDouble(msg["arm_deg"]) ?? 0.0
        guard rawArm.isFinite else { return nil }
        let armDeg = max(-90.0, min(90.0, rawArm))

        let rawSpeed = parseDouble(msg["speed_deg_s"]) ?? 30.0
        guard rawSpeed.isFinite, rawSpeed > 0 else { return nil }
        let speedDegS = max(minSpeedDegS, min(maxSpeedDegS, rawSpeed))

        let rawShots = parseInt(msg["target_shots"]) ?? 36
        guard rawShots > 0 else { return nil }
        let targetShots = max(minTargetShots, min(maxTargetShots, rawShots))

        return ContinuousSweepConfig(
            sweepId: trimmedId,
            ringIndex: ringIndex,
            totalRings: totalRings,
            armDeg: armDeg,
            speedDegS: speedDegS,
            targetShots: targetShots
        )
    }

    private static func parseDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }

    private static func parseInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double, d.isFinite { return Int(d.rounded()) }
        if let n = value as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? Int(d.rounded()) : nil
        }
        return nil
    }
}

/// Pure conversion & validation helpers for Contract C camera calibration, timestamp, and crisp shutter settings.
enum CalibrationIntrinsicsConverter {
    /// Converts Apple's column-major `simd_float3x3` (`AVCameraCalibrationData.intrinsicMatrix`)
    /// into a validated row-major 3x3 array: `[[c0.x, c1.x, c2.x], [c0.y, c1.y, c2.y], [c0.z, c1.z, c2.z]]`.
    /// Returns `nil` if any element is non-finite or if focal lengths `fx <= 0` or `fy <= 0`.
    static func rowMajorIntrinsics(from matrix: simd_float3x3) -> [[Double]]? {
        let c0 = matrix.columns.0
        let c1 = matrix.columns.1
        let c2 = matrix.columns.2

        let rows: [[Double]] = [
            [Double(c0.x), Double(c1.x), Double(c2.x)],
            [Double(c0.y), Double(c1.y), Double(c2.y)],
            [Double(c0.z), Double(c1.z), Double(c2.z)],
        ]
        for row in rows {
            for value in row where !value.isFinite {
                return nil
            }
        }
        guard rows[0][0] > 0, rows[1][1] > 0 else { return nil }
        return rows
    }

    /// Validates an already-converted row-major 3x3 intrinsics matrix.
    static func isValidRowMajorIntrinsics(_ rows: [[Double]]) -> Bool {
        guard rows.count == 3, rows.allSatisfy({ $0.count == 3 }) else { return false }
        for row in rows {
            for value in row where !value.isFinite {
                return false
            }
        }
        return rows[0][0] > 0 && rows[1][1] > 0
    }

    /// Validates `AVCameraCalibrationData.intrinsicMatrixReferenceDimensions` as `[width, height]`.
    static func validReferenceDimensions(width: Double, height: Double) -> [Double]? {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return [width, height]
    }

    /// Validates a 2-element `[width, height]` reference-dimensions pair.
    static func isValidReferenceDimensions(_ dims: [Double]) -> Bool {
        guard dims.count == 2 else { return false }
        return dims[0].isFinite && dims[1].isFinite && dims[0] > 0 && dims[1] > 0
    }

    /// Computes server-clock-aligned Unix epoch milliseconds (`Int64`).
    static func serverAlignedCaptureTimestampMs(localEpochSeconds: Double, clockOffsetMs: Double) -> Int64? {
        guard localEpochSeconds.isFinite, localEpochSeconds > 0, clockOffsetMs.isFinite else { return nil }
        let aligned = (localEpochSeconds * 1000.0 + clockOffsetMs).rounded()
        guard aligned.isFinite, aligned >= 0, aligned < Double(Int64.max) else { return nil }
        return Int64(aligned)
    }

    /// Returns a strictly positive finite exposure duration in seconds, or `nil`.
    static func validExposureSeconds(_ seconds: Double) -> Double? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    /// Computes safely clamped crisp-shutter duration (`<= 1/2000 s` target) and compensated ISO
    /// strictly within the device active format's `[minExposureDuration, maxExposureDuration]` and `[minISO, maxISO]`.
    static func crispShutterSettings(
        targetShutterSeconds: Double = 1.0 / 2000.0,
        minDuration: Double,
        maxDuration: Double,
        currentDuration: Double,
        currentISO: Float,
        minISO: Float,
        maxISO: Float
    ) -> (duration: Double, iso: Float)? {
        guard targetShutterSeconds.isFinite, targetShutterSeconds > 0,
              minDuration.isFinite, maxDuration.isFinite, minDuration > 0, maxDuration >= minDuration,
              minISO.isFinite, maxISO.isFinite, minISO > 0, maxISO >= minISO else {
            return nil
        }

        let clampedDuration = max(minDuration, min(maxDuration, targetShutterSeconds))
        let safeCurrentISO: Double = (currentISO.isFinite && currentISO > 0) ? Double(currentISO) : Double(minISO)
        let compensatedISO: Double
        if currentDuration.isFinite && currentDuration > clampedDuration {
            compensatedISO = safeCurrentISO * (currentDuration / clampedDuration)
        } else {
            compensatedISO = safeCurrentISO
        }
        let clampedISO = Float(max(Double(minISO), min(Double(maxISO), compensatedISO)))
        return (clampedDuration, clampedISO)
    }
}

/// Pure Contract C `camera_meta` serializer shared by stop-and-go photos, continuous-sweep frames, and macOS tests.
enum CameraMetadataContractC {
    static func attachContractCFields(
        to dict: inout [String: Any],
        calibrationIntrinsics: [[Double]]?,
        calibrationRefDims: [Double]?,
        captureTimestampMs: Int64?,
        exposureSeconds: Double?
    ) {
        if let intrinsics = calibrationIntrinsics,
           CalibrationIntrinsicsConverter.isValidRowMajorIntrinsics(intrinsics) {
            dict["calibration_intrinsics"] = intrinsics
        }
        if let refDims = calibrationRefDims,
           CalibrationIntrinsicsConverter.isValidReferenceDimensions(refDims) {
            dict["calibration_ref_dims"] = refDims
        }
        if let captureMs = captureTimestampMs {
            dict["capture_t_ms"] = captureMs
        }
        if let rawExp = exposureSeconds,
           let validExp = CalibrationIntrinsicsConverter.validExposureSeconds(rawExp) {
            let rounded = (validExp * 1_000_000.0).rounded() / 1_000_000.0
            dict["exposure_s"] = rounded > 0 ? rounded : validExp
        }
    }

    static func buildDictionary(
        iso: Float,
        shutterSeconds: Double,
        lensPosition: Float,
        sensorMode: String,
        isProRAW: Bool,
        lidarAvailable: Bool,
        resolution: String,
        zoomFactor: Double,
        lens: String,
        calibrationIntrinsics: [[Double]]? = nil,
        calibrationRefDims: [Double]? = nil,
        captureTimestampMs: Int64? = nil,
        exposureSeconds: Double? = nil
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "iso": round(Double(iso) * 10) / 10,
            "shutter_s": round(shutterSeconds * 1_000_000) / 1_000_000,
            "focus_lens_position": round(Double(lensPosition) * 1000) / 1000,
            "sensor_mode": sensorMode,
            "pro_raw": isProRAW,
            "lidar_available": lidarAvailable,
            "resolution": resolution,
            "zoom_factor": round(zoomFactor * 100) / 100,
            "lens": lens,
        ]
        attachContractCFields(
            to: &dict,
            calibrationIntrinsics: calibrationIntrinsics,
            calibrationRefDims: calibrationRefDims,
            captureTimestampMs: captureTimestampMs,
            exposureSeconds: exposureSeconds ?? shutterSeconds
        )
        return dict
    }

    static func buildJSONString(
        iso: Float,
        shutterSeconds: Double,
        lensPosition: Float,
        sensorMode: String,
        isProRAW: Bool,
        lidarAvailable: Bool,
        resolution: String,
        zoomFactor: Double,
        lens: String,
        calibrationIntrinsics: [[Double]]? = nil,
        calibrationRefDims: [Double]? = nil,
        captureTimestampMs: Int64? = nil,
        exposureSeconds: Double? = nil
    ) -> String? {
        let dict = buildDictionary(
            iso: iso,
            shutterSeconds: shutterSeconds,
            lensPosition: lensPosition,
            sensorMode: sensorMode,
            isProRAW: isProRAW,
            lidarAvailable: lidarAvailable,
            resolution: resolution,
            zoomFactor: zoomFactor,
            lens: lens,
            calibrationIntrinsics: calibrationIntrinsics,
            calibrationRefDims: calibrationRefDims,
            captureTimestampMs: captureTimestampMs,
            exposureSeconds: exposureSeconds
        )
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }
}

/// Pure, deterministic lifecycle state machine for continuous-sweep capture and guaranteed teardown.
struct ContinuousSweepLifecycle: Equatable {
    enum StopReason: String, Equatable {
        case remoteStop = "stop_continuous_sweep"
        case completed = "completed"
        case disconnected = "disconnected"
        case sessionChanged = "session_changed"
        case backgrounded = "backgrounded"
        case cameraInterrupted = "camera_interrupted"
        case thermalThrottled = "thermal_throttled"
        case cameraClosed = "camera_closed"
        case replaced = "replaced"
    }

    struct StartResult: Equatable {
        let started: Bool
        let replacedSweepId: String?
        let refusalReason: StopReason?
    }

    struct StopResult: Equatable {
        let sweepId: String
        let reason: StopReason
        let shotsCaptured: Int
    }

    private(set) var activeConfig: ContinuousSweepConfig?
    private(set) var shotsCaptured: Int = 0

    var isActive: Bool { activeConfig != nil }
    var activeSweepId: String? { activeConfig?.sweepId }

    /// Attempts to start a continuous sweep. Refuses cleanly when thermal state is serious/critical
    /// or the camera screen is closed, tearing down any prior sweep first.
    mutating func start(
        _ config: ContinuousSweepConfig,
        isThermalSafe: Bool,
        isCameraOpen: Bool
    ) -> StartResult {
        let replaced = activeConfig?.sweepId
        guard isThermalSafe else {
            activeConfig = nil
            shotsCaptured = 0
            return StartResult(started: false, replacedSweepId: replaced, refusalReason: .thermalThrottled)
        }
        guard isCameraOpen else {
            activeConfig = nil
            shotsCaptured = 0
            return StartResult(started: false, replacedSweepId: replaced, refusalReason: .cameraClosed)
        }
        activeConfig = config
        shotsCaptured = 0
        return StartResult(started: true, replacedSweepId: replaced, refusalReason: nil)
    }

    /// Records a captured frame if a sweep is active and below `targetShots`.
    mutating func recordFrame() -> (shotId: String, shotIndex: Int, reachedTarget: Bool)? {
        guard let config = activeConfig, shotsCaptured < config.targetShots else { return nil }
        let index = shotsCaptured
        shotsCaptured += 1
        let reachedTarget = shotsCaptured >= config.targetShots
        return (config.shotId(index: index), index, reachedTarget)
    }

    /// Stops the active sweep (optionally scoped to a specific `matchingSweepId`).
    /// Returns `nil` when idle or when `matchingSweepId` does not match the active sweep.
    mutating func stop(reason: StopReason, matchingSweepId: String? = nil) -> StopResult? {
        guard let current = activeConfig else { return nil }
        if let matchingSweepId, !matchingSweepId.isEmpty, matchingSweepId != current.sweepId {
            return nil
        }
        let captured = shotsCaptured
        activeConfig = nil
        shotsCaptured = 0
        return StopResult(sweepId: current.sweepId, reason: reason, shotsCaptured: captured)
    }
}
