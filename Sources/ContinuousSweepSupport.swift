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

/// Validated Contract W3-B capture profile requested by OrbitScan Studio (`set_capture_profile`).
enum CaptureProfileMode: String, CaseIterable, Equatable {
    case standardRear1x = "standard_rear_1x"
    case frontTrueDepthIR = "front_truedepth_ir"
    case twoPassLidarMacro = "two_pass_lidar_macro"
    case photometric4Led = "photometric_4led"

    /// Canonical wire `sensor_mode` value reported in `device_status` and upload metadata.
    var wireSensorMode: String {
        self == .frontTrueDepthIR ? "frontTrueDepth" : "rear48MP"
    }

    /// Canonical `depth_source` string when depth data is captured under this profile.
    var defaultDepthSource: String {
        self == .frontTrueDepthIR ? "truedepth" : "lidar"
    }
}

/// Validated `set_capture_profile` WebSocket command (Contract W3-B).
struct CaptureProfileCommand: Equatable {
    let profile: CaptureProfileMode
    let lockAeWb: Bool

    static func parse(wsPayload msg: [String: Any]) -> CaptureProfileCommand? {
        guard let rawProfile = msg["profile"] as? String else { return nil }
        let normalized = rawProfile.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let mode = CaptureProfileMode(rawValue: normalized) else { return nil }
        let lockAeWb: Bool
        if let explicit = msg["lock_ae_wb"] as? Bool {
            lockAeWb = explicit
        } else {
            lockAeWb = (mode == .photometric4Led)
        }
        return CaptureProfileCommand(profile: mode, lockAeWb: lockAeWb)
    }
}

/// Validated Contract W3-B per-shot metadata for `capture_photo` / `fire_shutter` commands.
struct RemoteCaptureRequest: Equatable {
    static let allowedCalibrationUploadPath = "/api/rig/calibrate/upload"

    let shotId: String?
    let fireAtServerMs: Double?
    let ledMask: Int?
    let psGroupId: String?
    let lockAeWb: Bool?
    let depthSource: String?
    let purpose: String?
    let runId: String?
    let uploadPath: String?
    let refocusSweep: Bool

    var isRigCalibration: Bool {
        purpose == "rig_calibration" && uploadPath == Self.allowedCalibrationUploadPath && runId != nil
    }

    /// Returns true if the request requires thermal safety protection (TrueDepth IR or 4-LED PS burst).
    var requiresStrictThermalGuard: Bool {
        ledMask != nil || psGroupId != nil || depthSource == "truedepth"
    }

    static func normalizeDepthSource(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              trimmed == "truedepth" || trimmed == "lidar" else {
            return nil
        }
        return trimmed
    }

    static func resolveDepthSource(requested: String?, isFrontTrueDepth: Bool, hasDepthData: Bool) -> String? {
        if let explicit = normalizeDepthSource(requested) {
            return explicit
        }
        guard hasDepthData else { return nil }
        return isFrontTrueDepth ? "truedepth" : "lidar"
    }

    static func parse(wsPayload msg: [String: Any]) -> RemoteCaptureRequest? {
        let rawShotId = (msg["pair_id"] as? String) ?? (msg["shot_id"] as? String)
        let shotId: String?
        if let rawShotId {
            let trimmed = rawShotId.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                shotId = nil
            } else if ContinuousSweepConfig.isValidSweepId(trimmed) {
                shotId = trimmed
            } else {
                return nil
            }
        } else {
            shotId = nil
        }

        let fireAtServerMs: Double?
        if let d = msg["fire_at_server_ms"] as? Double, d.isFinite {
            fireAtServerMs = d
        } else if let n = msg["fire_at_server_ms"] as? NSNumber, n.doubleValue.isFinite {
            fireAtServerMs = n.doubleValue
        } else {
            fireAtServerMs = nil
        }

        let ledMask: Int?
        if let rawMask = msg["led_mask"] {
            if rawMask is NSNull {
                ledMask = nil
            } else if let i = rawMask as? Int {
                guard (0...15).contains(i) else { return nil }
                ledMask = i
            } else if let n = rawMask as? NSNumber, !(rawMask is Bool) {
                let i = n.intValue
                guard (0...15).contains(i) else { return nil }
                ledMask = i
            } else {
                return nil
            }
        } else {
            ledMask = nil
        }

        let psGroupId: String?
        if let rawGroup = msg["ps_group_id"] as? String {
            let trimmed = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                psGroupId = nil
            } else if ContinuousSweepConfig.isValidSweepId(trimmed) {
                psGroupId = trimmed
            } else {
                return nil
            }
        } else {
            psGroupId = nil
        }

        let lockAeWb = msg["lock_ae_wb"] as? Bool
        let depthSource = normalizeDepthSource(msg["depth_source"] as? String)

        let rawPurpose = (msg["purpose"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let purpose = (rawPurpose?.isEmpty == false) ? rawPurpose : nil

        let runId: String?
        if let rawRun = msg["run_id"] as? String {
            let trimmed = rawRun.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                runId = nil
            } else if ContinuousSweepConfig.isValidSweepId(trimmed) {
                runId = trimmed
            } else {
                return nil
            }
        } else {
            runId = nil
        }

        let rawUploadPath = (msg["upload_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let uploadPath: String?
        if purpose == "rig_calibration" {
            guard rawUploadPath == Self.allowedCalibrationUploadPath, runId != nil else { return nil }
            uploadPath = Self.allowedCalibrationUploadPath
        } else {
            uploadPath = nil
        }
        let refocusSweep = (msg["refocus_sweep"] as? Bool) ?? false

        return RemoteCaptureRequest(
            shotId: shotId,
            fireAtServerMs: fireAtServerMs,
            ledMask: ledMask,
            psGroupId: psGroupId,
            lockAeWb: lockAeWb,
            depthSource: depthSource,
            purpose: purpose,
            runId: runId,
            uploadPath: uploadPath,
            refocusSweep: refocusSweep
        )
    }
}

/// Validated remote `set_focus` command received from OrbitScan Studio over WebSocket.
enum RemoteFocusCommand: Equatable {
    case auto
    case platter
    case locked(Float)
    case point(x: Double, y: Double)

    static func parse(wsPayload msg: [String: Any]) -> RemoteFocusCommand? {
        guard let raw = msg["focus_position"] else { return nil }
        if raw is Bool || raw is NSNull { return nil }
        if let s = raw as? String {
            let low = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if low == "auto" { return .auto }
            if low == "platter" { return .platter }
            if low == "point" {
                guard let fx = parseUnitDouble(msg["x"]), let fy = parseUnitDouble(msg["y"]) else {
                    return nil
                }
                return .point(x: fx, y: fy)
            }
            return nil
        }
        if let d = parseUnitDouble(raw) {
            return .locked(Float(d))
        }
        return nil
    }

    private static func parseUnitDouble(_ raw: Any?) -> Double? {
        guard let raw, !(raw is Bool), !(raw is NSNull) else { return nil }
        let val: Double
        if let d = raw as? Double {
            val = d
        } else if let f = raw as? Float {
            val = Double(f)
        } else if let i = raw as? Int {
            val = Double(i)
        } else if let n = raw as? NSNumber {
            val = n.doubleValue
        } else {
            return nil
        }
        guard val.isFinite, val >= 0.0, val <= 1.0 else { return nil }
        return val
    }
}

/// Orientation-aware platter focus ROI mapper for `CVPixelBuffer` luma sharpness scoring.
/// Excludes the upper 20% of the visual frame (background room wall clutter) on low-elevation rings.
enum CalibrationFocusROI {
    struct PixelRect: Equatable {
        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int
    }

    struct FocusSweepPlan: Equatable {
        let coarse: [Float]
        let minPos: Float
        let maxPos: Float
        let fineDelta: Float
    }

    static func sweepPlan(isUltraWide: Bool, isTelephoto: Bool) -> FocusSweepPlan {
        if isUltraWide {
            return FocusSweepPlan(
                coarse: [0.58, 0.66, 0.74, 0.80, 0.86],
                minPos: 0.52,
                maxPos: 0.90,
                fineDelta: 0.03
            )
        }
        if isTelephoto {
            return FocusSweepPlan(
                coarse: [0.30, 0.42, 0.54, 0.64, 0.74],
                minPos: 0.24,
                maxPos: 0.80,
                fineDelta: 0.04
            )
        }
        return FocusSweepPlan(
            coarse: [0.34, 0.44, 0.52, 0.60, 0.68, 0.76],
            minPos: 0.28,
            maxPos: 0.80,
            fineDelta: 0.04
        )
    }

    static func platterSensorRect(width: Int, height: Int, rotationDegrees: Int) -> PixelRect {
        guard width >= 16, height >= 16 else {
            return PixelRect(minX: 0, maxX: max(0, width - 2), minY: 0, maxY: max(0, height - 2))
        }
        let q = (((rotationDegrees % 360) + 360 + 45) / 90) % 4 * 90
        let xFracLo: Double
        let xFracHi: Double
        let yFracLo: Double
        let yFracHi: Double
        switch q {
        case 0:
            xFracLo = 0.10; xFracHi = 0.90
            yFracLo = 0.22; yFracHi = 0.94
        case 90:
            xFracLo = 0.22; xFracHi = 0.94
            yFracLo = 0.10; yFracHi = 0.90
        case 180:
            xFracLo = 0.10; xFracHi = 0.90
            yFracLo = 0.06; yFracHi = 0.78
        case 270:
            xFracLo = 0.06; xFracHi = 0.78
            yFracLo = 0.10; yFracHi = 0.90
        default:
            xFracLo = 0.10; xFracHi = 0.90
            yFracLo = 0.22; yFracHi = 0.94
        }

        let maxXLimit = width - 2
        let maxYLimit = height - 2
        let minX = max(2, min(maxXLimit - 1, Int((Double(width) * xFracLo).rounded(.down))))
        let maxX = max(minX + 1, min(maxXLimit, Int((Double(width) * xFracHi).rounded(.down))))
        let minY = max(2, min(maxYLimit - 1, Int((Double(height) * yFracLo).rounded(.down))))
        let maxY = max(minY + 1, min(maxYLimit, Int((Double(height) * yFracHi).rounded(.down))))
        return PixelRect(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
    }

    static func visualPointToSensorPoint(x: Double, y: Double, rotationDegrees: Int) -> (sx: Double, sy: Double)? {
        guard x.isFinite, y.isFinite, x >= 0.0, x <= 1.0, y >= 0.0, y <= 1.0 else {
            return nil
        }
        let q = (((rotationDegrees % 360) + 360 + 45) / 90) % 4 * 90
        switch q {
        case 0: return (x, y)
        case 90: return (y, 1.0 - x)
        case 180: return (1.0 - x, 1.0 - y)
        case 270: return (1.0 - y, x)
        default: return (x, y)
        }
    }

    static func sensorRect(width: Int, height: Int, rotationDegrees: Int) -> PixelRect {
        guard width >= 16, height >= 16 else {
            return PixelRect(minX: 0, maxX: max(0, width - 2), minY: 0, maxY: max(0, height - 2))
        }
        let q = (((rotationDegrees % 360) + 360 + 45) / 90) % 4 * 90
        let xFracLo: Double
        let xFracHi: Double
        let yFracLo: Double
        let yFracHi: Double
        switch q {
        case 0:
            xFracLo = 0.06; xFracHi = 0.94
            yFracLo = 0.20; yFracHi = 0.94
        case 90:
            xFracLo = 0.20; xFracHi = 0.94
            yFracLo = 0.06; yFracHi = 0.94
        case 180:
            xFracLo = 0.06; xFracHi = 0.94
            yFracLo = 0.06; yFracHi = 0.80
        case 270:
            xFracLo = 0.06; xFracHi = 0.80
            yFracLo = 0.06; yFracHi = 0.94
        default:
            xFracLo = 0.06; xFracHi = 0.94
            yFracLo = 0.20; yFracHi = 0.94
        }

        let maxXLimit = width - 2
        let maxYLimit = height - 2
        let minX = max(2, min(maxXLimit - 1, Int((Double(width) * xFracLo).rounded(.down))))
        let maxX = max(minX + 1, min(maxXLimit, Int((Double(width) * xFracHi).rounded(.down))))
        let minY = max(2, min(maxYLimit - 1, Int((Double(height) * yFracLo).rounded(.down))))
        let maxY = max(minY + 1, min(maxYLimit, Int((Double(height) * yFracHi).rounded(.down))))
        return PixelRect(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
    }
}

/// Pure, macOS-testable formatter for iOS battery telemetry reported to OrbitScan Studio.
enum BatteryTelemetryFormatter {
    static func normalizedPercent(level: Float) -> Int? {
        guard level.isFinite, level >= 0.0, level <= 1.0 else {
            return nil
        }
        return max(0, min(100, Int((Double(level) * 100.0).rounded())))
    }

    static func wireState(rawState: String) -> String? {
        let low = rawState.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch low {
        case "charging", "full", "unplugged":
            return low
        default:
            return nil
        }
    }
}

/// Pure, macOS-testable snapshot of an active or completed Studio AutoRig calibration run.
struct RigCalibrationRunState: Equatable {
    let active: Bool
    let phase: String
    let status: String
    let runId: String?
    let ringIndex: Int
    let ringCount: Int
    let shotIndex: Int
    let totalShots: Int
    let completedShots: Int
    let validShots: Int
    let lastDetectedMarkers: Int
    let pct: Int
    let message: String
    let rmsMm: Double?
    let poseCount: Int?
    let focal35mmEquiv: Double?
    let markerPolarity: String?
    let matLayout: String?
    let calStatus: String?
    let kinematicReprojRms4kPx: Double?
    let rotationRmsDeg: Double?
    let camCenterRmsMm: Double?
    let armAngleScale: Double?
    let armSagCosDeg: Double?
    let armScaleNote: String?
    let turntableSlipWarning: String?

    private static func finiteDouble(_ raw: Any?) -> Double? {
        if raw is Bool { return nil }
        guard let num = raw as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let val = num.doubleValue
        return val.isFinite ? val : nil
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            return nil
        }
        return s
    }

    static func parse(_ dict: [String: Any]) -> RigCalibrationRunState {
        let active = (dict["active"] as? Bool) ?? false
        let phase = (dict["phase"] as? String) ?? "idle"
        let status = (dict["status"] as? String) ?? phase
        let runId = dict["run_id"] as? String
        let ringIndex = (dict["ring_index"] as? NSNumber)?.intValue ?? 0
        let ringCount = (dict["ring_count"] as? NSNumber)?.intValue ?? 3
        let shotIndex = (dict["shot_index"] as? NSNumber)?.intValue ?? 0
        let totalShots = (dict["total_shots"] as? NSNumber)?.intValue ?? 18
        let completedShots = (dict["completed_shots"] as? NSNumber)?.intValue ?? 0
        let validShots = (dict["valid_shots"] as? NSNumber)?.intValue ?? 0
        let lastMarkers = (dict["last_detected_markers"] as? NSNumber)?.intValue ?? 0
        let pct = max(0, min(100, (dict["pct"] as? NSNumber)?.intValue ?? 0))
        let message = (dict["message"] as? String) ?? ""

        let cal = dict["rig_calibration"] as? [String: Any]
        let rmsMm = finiteDouble(cal?["kinematic_surface_rms_mm"])
            ?? finiteDouble(cal?["reprojection_rms_mm"])
            ?? finiteDouble(cal?["rms_mm"])
        let poseCount = (cal?["pose_count"] as? NSNumber)?.intValue
            ?? (cal?["observation_count"] as? NSNumber)?.intValue
        let solved = cal?["solved_intrinsics"] as? [String: Any]
        let focal35 = finiteDouble(solved?["focal_35mm_equiv"])
        let polarity = nonEmptyString(cal?["marker_polarity"]) ?? nonEmptyString(solved?["marker_polarity"])
        let matLayout = nonEmptyString(cal?["mat_layout"]) ?? nonEmptyString(solved?["mat_layout"])
        let calStatus = nonEmptyString(cal?["status"])
        let kinReproj4k = finiteDouble(cal?["kinematic_reproj_rms_4k_px"])
        let rotRmsDeg = finiteDouble(cal?["rotation_rms_deg"])
        let camCenterRmsMm = finiteDouble(cal?["rms_mm"])
        let elevArm = cal?["elevation_arm"] as? [String: Any]
        let armAngleScale = finiteDouble(elevArm?["angle_scale"])
        let armSagCosDeg = finiteDouble(elevArm?["sag_cos_deg"])
        let armScaleNote = nonEmptyString(cal?["arm_scale_note"])
        let turntableSlipWarning = nonEmptyString(cal?["turntable_slip_warning"])

        return RigCalibrationRunState(
            active: active,
            phase: phase,
            status: status,
            runId: runId,
            ringIndex: ringIndex,
            ringCount: ringCount,
            shotIndex: shotIndex,
            totalShots: totalShots,
            completedShots: completedShots,
            validShots: validShots,
            lastDetectedMarkers: lastMarkers,
            pct: pct,
            message: message,
            rmsMm: rmsMm,
            poseCount: poseCount,
            focal35mmEquiv: focal35,
            markerPolarity: polarity,
            matLayout: matLayout,
            calStatus: calStatus,
            kinematicReprojRms4kPx: kinReproj4k,
            rotationRmsDeg: rotRmsDeg,
            camCenterRmsMm: camCenterRmsMm,
            armAngleScale: armAngleScale,
            armSagCosDeg: armSagCosDeg,
            armScaleNote: armScaleNote,
            turntableSlipWarning: turntableSlipWarning
        )
    }
}

/// Pure Contract C `camera_meta` serializer shared by stop-and-go photos, continuous-sweep frames, and macOS tests.
enum CameraMetadataContractC {
    static func attachContractCFields(
        to dict: inout [String: Any],
        calibrationIntrinsics: [[Double]]?,
        calibrationRefDims: [Double]?,
        captureTimestampMs: Int64?,
        exposureSeconds: Double?,
        depthSource: String? = nil,
        ledMask: Int? = nil,
        psGroupId: String? = nil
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
        if let ds = RemoteCaptureRequest.normalizeDepthSource(depthSource) {
            dict["depth_source"] = ds
        }
        if let mask = ledMask, (0...15).contains(mask) {
            dict["led_mask"] = mask
        }
        if let gid = psGroupId, ContinuousSweepConfig.isValidSweepId(gid) {
            dict["ps_group_id"] = gid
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
        exposureSeconds: Double? = nil,
        depthSource: String? = nil,
        ledMask: Int? = nil,
        psGroupId: String? = nil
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
            exposureSeconds: exposureSeconds ?? shutterSeconds,
            depthSource: depthSource,
            ledMask: ledMask,
            psGroupId: psGroupId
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
        exposureSeconds: Double? = nil,
        depthSource: String? = nil,
        ledMask: Int? = nil,
        psGroupId: String? = nil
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
            exposureSeconds: exposureSeconds,
            depthSource: depthSource,
            ledMask: ledMask,
            psGroupId: psGroupId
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
