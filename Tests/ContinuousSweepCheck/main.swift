// SPDX-License-Identifier: MPL-2.0
// Runs Contract C continuous-sweep & AVCameraCalibrationData math/lifecycle checks on macOS:
//   swiftc Sources/ContinuousSweepSupport.swift Tests/ContinuousSweepCheck/main.swift -o /tmp/continuous-sweep-check && /tmp/continuous-sweep-check
import Foundation
import simd

func check(_ condition: Bool, _ name: String) {
    print(condition ? "PASS  \(name)" : "FAIL  \(name)")
    if !condition { exit(1) }
}

func approx(_ a: Double, _ b: Double, eps: Double = 1e-4) -> Bool {
    abs(a - b) <= eps
}

// 1. simd_float3x3 column-major -> row-major conversion
do {
    // Apple's AVCameraCalibrationData.intrinsicMatrix stores columns:
    // col0 = (fx, 0, 0), col1 = (0, fy, 0), col2 = (cx, cy, 1)
    let m = simd_float3x3(columns: (
        SIMD3<Float>(3024.5, 0.0, 0.0),
        SIMD3<Float>(0.0, 3020.25, 0.0),
        SIMD3<Float>(2016.0, 1512.0, 1.0)
    ))
    let rows = CalibrationIntrinsicsConverter.rowMajorIntrinsics(from: m)
    check(rows != nil, "valid simd_float3x3 converts to row-major")
    if let r = rows {
        check(r.count == 3 && r[0].count == 3 && r[1].count == 3 && r[2].count == 3, "row-major shape is 3x3")
        check(approx(r[0][0], 3024.5) && approx(r[0][1], 0.0) && approx(r[0][2], 2016.0), "row 0 is [fx, 0, cx]")
        check(approx(r[1][0], 0.0) && approx(r[1][1], 3020.25) && approx(r[1][2], 1512.0), "row 1 is [0, fy, cy]")
        check(approx(r[2][0], 0.0) && approx(r[2][1], 0.0) && approx(r[2][2], 1.0), "row 2 is [0, 0, 1]")
    }

    // Asymmetric entries verify exact transpose mapping [[c0.x, c1.x, c2.x], [c0.y, c1.y, c2.y], [c0.z, c1.z, c2.z]]
    let asym = simd_float3x3(columns: (
        SIMD3<Float>(10, 20, 30),
        SIMD3<Float>(40, 50, 60),
        SIMD3<Float>(70, 80, 90)
    ))
    let asymRows = CalibrationIntrinsicsConverter.rowMajorIntrinsics(from: asym)
    check(asymRows == [[10, 40, 70], [20, 50, 80], [30, 60, 90]], "asymmetric column-major matrix transposes to exact row-major")

    // NaN / Inf / non-positive focal length guards
    let nanMat = simd_float3x3(columns: (
        SIMD3<Float>(3000, 0, 0),
        SIMD3<Float>(0, 3000, 0),
        SIMD3<Float>(Float.nan, 1500, 1)
    ))
    check(CalibrationIntrinsicsConverter.rowMajorIntrinsics(from: nanMat) == nil, "NaN element rejected")

    let infMat = simd_float3x3(columns: (
        SIMD3<Float>(3000, 0, 0),
        SIMD3<Float>(0, Float.infinity, 0),
        SIMD3<Float>(2000, 1500, 1)
    ))
    check(CalibrationIntrinsicsConverter.rowMajorIntrinsics(from: infMat) == nil, "Inf element rejected")

    let zeroFx = simd_float3x3(columns: (
        SIMD3<Float>(0, 0, 0),
        SIMD3<Float>(0, 3000, 0),
        SIMD3<Float>(2000, 1500, 1)
    ))
    check(CalibrationIntrinsicsConverter.rowMajorIntrinsics(from: zeroFx) == nil, "fx == 0 rejected")

    let negFy = simd_float3x3(columns: (
        SIMD3<Float>(3000, 0, 0),
        SIMD3<Float>(0, -100, 0),
        SIMD3<Float>(2000, 1500, 1)
    ))
    check(CalibrationIntrinsicsConverter.rowMajorIntrinsics(from: negFy) == nil, "fy < 0 rejected")
}

// 2. Reference dimensions, server-aligned capture_t_ms, and exposure_s guards
do {
    check(CalibrationIntrinsicsConverter.validReferenceDimensions(width: 4032, height: 3024) == [4032, 3024], "valid ref dims accepted")
    check(CalibrationIntrinsicsConverter.validReferenceDimensions(width: 0, height: 3024) == nil, "zero ref width rejected")
    check(CalibrationIntrinsicsConverter.validReferenceDimensions(width: 4032, height: -1) == nil, "negative ref height rejected")
    check(CalibrationIntrinsicsConverter.validReferenceDimensions(width: .nan, height: 3024) == nil, "NaN ref width rejected")
    check(CalibrationIntrinsicsConverter.validReferenceDimensions(width: 4032, height: .infinity) == nil, "Inf ref height rejected")

    let tPos = CalibrationIntrinsicsConverter.serverAlignedCaptureTimestampMs(
        localEpochSeconds: 1_700_000_000.125,
        clockOffsetMs: 42.6
    )
    check(tPos == 1_700_000_000_168, "server-aligned capture_t_ms applies positive clockOffsetMs")

    let tNeg = CalibrationIntrinsicsConverter.serverAlignedCaptureTimestampMs(
        localEpochSeconds: 1_700_000_000.500,
        clockOffsetMs: -150.0
    )
    check(tNeg == 1_700_000_000_350, "server-aligned capture_t_ms applies negative clockOffsetMs")

    check(CalibrationIntrinsicsConverter.serverAlignedCaptureTimestampMs(localEpochSeconds: .nan, clockOffsetMs: 0) == nil, "NaN local time rejected")
    check(CalibrationIntrinsicsConverter.serverAlignedCaptureTimestampMs(localEpochSeconds: 1_700_000_000, clockOffsetMs: .infinity) == nil, "Inf clock offset rejected")

    check(CalibrationIntrinsicsConverter.validExposureSeconds(1.0 / 2000.0) == 0.0005, "positive finite exposure_s accepted")
    check(CalibrationIntrinsicsConverter.validExposureSeconds(0) == nil, "zero exposure_s rejected")
    check(CalibrationIntrinsicsConverter.validExposureSeconds(-0.001) == nil, "negative exposure_s rejected")
    check(CalibrationIntrinsicsConverter.validExposureSeconds(.nan) == nil, "NaN exposure_s rejected")
}

// 3. Crisp shutter <= 1/2000 s safely clamped to device format ranges
do {
    let normal = CalibrationIntrinsicsConverter.crispShutterSettings(
        targetShutterSeconds: 1.0 / 2000.0,
        minDuration: 1.0 / 8000.0,
        maxDuration: 0.5,
        currentDuration: 1.0 / 500.0,
        currentISO: 100,
        minISO: 32,
        maxISO: 3200
    )
    check(normal != nil, "crisp shutter succeeds within normal device format")
    if let s = normal {
        check(approx(s.duration, 1.0 / 2000.0, eps: 1e-7), "crisp shutter targets 1/2000 s")
        check(approx(Double(s.iso), 400.0, eps: 1e-2), "ISO scales 4x to compensate 1/500 -> 1/2000 s")
    }

    // Device whose minExposureDuration is slower than 1/2000 s clamps safely to minDuration and maxISO
    let clamped = CalibrationIntrinsicsConverter.crispShutterSettings(
        targetShutterSeconds: 1.0 / 2000.0,
        minDuration: 1.0 / 1000.0,
        maxDuration: 0.25,
        currentDuration: 1.0 / 50.0,
        currentISO: 400,
        minISO: 50,
        maxISO: 1600
    )
    check(clamped != nil, "crisp shutter clamps safely on slower sensor format")
    if let s = clamped {
        check(approx(s.duration, 1.0 / 1000.0, eps: 1e-7), "duration clamps to format minExposureDuration")
        check(s.iso == 1600, "compensated ISO clamps to format maxISO")
    }

    check(
        CalibrationIntrinsicsConverter.crispShutterSettings(
            minDuration: 0, maxDuration: 0.5, currentDuration: 0.01, currentISO: 100, minISO: 32, maxISO: 1600
        ) == nil,
        "invalid format bounds return nil"
    )
}

// 4. Contract C camera_meta JSON payload (stop-and-go & sweep)
do {
    let m = simd_float3x3(columns: (
        SIMD3<Float>(2800, 0, 0),
        SIMD3<Float>(0, 2800, 0),
        SIMD3<Float>(1920, 1080, 1)
    ))
    let intrinsics = CalibrationIntrinsicsConverter.rowMajorIntrinsics(from: m)
    let refDims = CalibrationIntrinsicsConverter.validReferenceDimensions(width: 3840, height: 2160)
    let json = CameraMetadataContractC.buildJSONString(
        iso: 250,
        shutterSeconds: 1.0 / 2000.0,
        lensPosition: 0.42,
        sensorMode: "rear_48mp",
        isProRAW: false,
        lidarAvailable: true,
        resolution: "3840×2160",
        zoomFactor: 1.0,
        lens: "wide",
        calibrationIntrinsics: intrinsics,
        calibrationRefDims: refDims,
        captureTimestampMs: 1_735_000_123_456,
        exposureSeconds: 0.0005
    )
    check(json != nil, "camera_meta JSON builds cleanly")
    let obj = (try? JSONSerialization.jsonObject(with: Data(json!.utf8)) as? [String: Any]) ?? [:]
    let k = obj["calibration_intrinsics"] as? [[Double]]
    let rd = obj["calibration_ref_dims"] as? [Double]
    let tMs = (obj["capture_t_ms"] as? NSNumber)?.int64Value
    let expS = (obj["exposure_s"] as? NSNumber)?.doubleValue
    check(k == [[2800, 0, 1920], [0, 2800, 1080], [0, 0, 1]], "camera_meta emits row-major calibration_intrinsics")
    check(rd == [3840, 2160], "camera_meta emits calibration_ref_dims")
    check(tMs == 1_735_000_123_456, "camera_meta emits Int64 capture_t_ms")
    check(expS != nil && approx(expS!, 0.0005, eps: 1e-7), "camera_meta emits positive finite exposure_s")

    // Invalid calibration fields are omitted while preserving valid capture_t_ms & exposure_s
    let stripped = CameraMetadataContractC.buildDictionary(
        iso: 100,
        shutterSeconds: 0.01,
        lensPosition: 0.5,
        sensorMode: "rear_48mp",
        isProRAW: false,
        lidarAvailable: false,
        resolution: "4032×3024",
        zoomFactor: 1.0,
        lens: "wide",
        calibrationIntrinsics: [[0, 0, 100], [0, 2800, 100], [0, 0, 1]],
        calibrationRefDims: [0, 3024],
        captureTimestampMs: 1_735_000_000_000,
        exposureSeconds: 0.01
    )
    check(stripped["calibration_intrinsics"] == nil, "invalid intrinsics omitted from camera_meta")
    check(stripped["calibration_ref_dims"] == nil, "invalid ref dims omitted from camera_meta")
    check((stripped["capture_t_ms"] as? Int64) == 1_735_000_000_000, "capture_t_ms retained when calibration absent")
    check((stripped["exposure_s"] as? Double) == 0.01, "exposure_s retained when calibration absent")
}

// 5. ContinuousSweepConfig WS payload parsing & security validation
do {
    let validPayload: [String: Any] = [
        "type": "start_continuous_sweep",
        "sweep_id": "sweep_2026_r0",
        "ring_index": 1,
        "total_rings": 3,
        "arm_deg": 35.0,
        "speed_deg_s": 36.0,
        "target_shots": 40,
    ]
    let cfg = ContinuousSweepConfig.parse(wsPayload: validPayload)
    check(cfg != nil, "valid start_continuous_sweep payload parses")
    if let cfg {
        check(cfg.sweepId == "sweep_2026_r0", "sweep_id preserved")
        check(cfg.ringIndex == 1 && cfg.totalRings == 3 && cfg.armDeg == 35.0, "ring metadata preserved")
        check(approx(cfg.sweepDurationSeconds, 10.0), "360 deg / 36 deg/s = 10 s")
        check(approx(cfg.frameIntervalSeconds, 0.25), "10 s / 40 shots = 0.25 s pacing interval")
        check(cfg.shotId(index: 7) == "sweep_2026_r0_r1_s007", "shotId formatting is deterministic and safe")
    }

    // Path traversal / control chars / missing sweep_id rejected
    check(ContinuousSweepConfig.parse(wsPayload: ["sweep_id": "../escape"]) == nil, "path traversal sweep_id rejected")
    check(ContinuousSweepConfig.parse(wsPayload: ["sweep_id": "a/b"]) == nil, "slash in sweep_id rejected")
    check(ContinuousSweepConfig.parse(wsPayload: ["sweep_id": ""]) == nil, "empty sweep_id rejected")
    check(ContinuousSweepConfig.parse(wsPayload: ["sweep_id": String(repeating: "a", count: 65)]) == nil, "oversized sweep_id rejected")
    check(ContinuousSweepConfig.parse(wsPayload: ["sweep_id": "ok", "speed_deg_s": 0.0]) == nil, "zero speed_deg_s rejected")
    check(ContinuousSweepConfig.parse(wsPayload: ["sweep_id": "ok", "arm_deg": Double.nan]) == nil, "NaN arm_deg rejected")
    check(ContinuousSweepConfig.parse(wsPayload: ["sweep_id": "ok", "target_shots": 0]) == nil, "zero target_shots rejected")
}

// 6. ContinuousSweepLifecycle state machine (start, frame pacing, stop, disconnect, session change, thermal, background)
do {
    var lc = ContinuousSweepLifecycle()
    let cfg = ContinuousSweepConfig(
        sweepId: "sw_01", ringIndex: 0, totalRings: 2, armDeg: 20, speedDegS: 30, targetShots: 6
    )

    // Refused when thermal state unsafe or camera closed
    let hotStart = lc.start(cfg, isThermalSafe: false, isCameraOpen: true)
    check(!hotStart.started && hotStart.refusalReason == .thermalThrottled && !lc.isActive, "thermal unsafe refuses sweep start")

    let closedStart = lc.start(cfg, isThermalSafe: true, isCameraOpen: false)
    check(!closedStart.started && closedStart.refusalReason == .cameraClosed && !lc.isActive, "closed camera refuses sweep start")

    // Valid start and frame counting to natural target completion
    let okStart = lc.start(cfg, isThermalSafe: true, isCameraOpen: true)
    check(okStart.started && lc.isActive && lc.activeSweepId == "sw_01", "valid sweep starts")
    for i in 0..<6 {
        let frame = lc.recordFrame()
        check(frame?.shotIndex == i && frame?.shotId == "sw_01_r0_s00\(i)", "frame \(i) recorded")
        check(frame?.reachedTarget == (i == 5), "target completion flagged on final shot \(i)")
    }
    check(lc.recordFrame() == nil, "extra frames beyond target_shots rejected")

    // Stale sweep_id stop is ignored; matching stop succeeds
    check(lc.stop(reason: .remoteStop, matchingSweepId: "wrong_id") == nil && lc.isActive, "stale sweep_id stop ignored")
    let completed = lc.stop(reason: .completed, matchingSweepId: "sw_01")
    check(completed?.sweepId == "sw_01" && completed?.shotsCaptured == 6 && !lc.isActive, "matching stop tears down sweep")
    check(lc.stop(reason: .remoteStop) == nil, "repeated stop is idempotent")

    // Disconnect, session change, background, interruption, and thermal stop reasons all cleanly tear down
    for reason in [
        ContinuousSweepLifecycle.StopReason.disconnected,
        .sessionChanged,
        .backgrounded,
        .cameraInterrupted,
        .thermalThrottled,
    ] {
        let res = lc.start(cfg, isThermalSafe: true, isCameraOpen: true)
        check(res.started, "restarted sweep for \(reason.rawValue) test")
        let stopped = lc.stop(reason: reason)
        check(stopped?.reason == reason && !lc.isActive, "sweep cleanly torn down on \(reason.rawValue)")
    }
}

print("All continuous sweep & calibration checks passed")
