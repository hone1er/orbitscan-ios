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

// 7. Contract W3-B: set_capture_profile parsing & wire sensor modes
do {
    let pStd = CaptureProfileCommand.parse(wsPayload: ["type": "set_capture_profile", "profile": "standard_rear_1x", "lock_ae_wb": false])
    check(pStd == CaptureProfileCommand(profile: .standardRear1x, lockAeWb: false), "standard_rear_1x parses")
    check(pStd?.profile.wireSensorMode == "rear48MP", "standard_rear_1x maps to rear48MP")

    let pTd = CaptureProfileCommand.parse(wsPayload: ["type": "set_capture_profile", "profile": "front_truedepth_ir", "lock_ae_wb": true])
    check(pTd == CaptureProfileCommand(profile: .frontTrueDepthIR, lockAeWb: true), "front_truedepth_ir parses")
    check(pTd?.profile.wireSensorMode == "frontTrueDepth", "front_truedepth_ir maps to frontTrueDepth")
    check(pTd?.profile.defaultDepthSource == "truedepth", "front_truedepth_ir defaultDepthSource is truedepth")

    let pTwo = CaptureProfileCommand.parse(wsPayload: ["type": "set_capture_profile", "profile": "two_pass_lidar_macro", "lock_ae_wb": true])
    check(pTwo == CaptureProfileCommand(profile: .twoPassLidarMacro, lockAeWb: true), "two_pass_lidar_macro parses")

    // photometric_4led defaults lock_ae_wb to true when omitted
    let pPs = CaptureProfileCommand.parse(wsPayload: ["type": "set_capture_profile", "profile": "photometric_4led"])
    check(pPs == CaptureProfileCommand(profile: .photometric4Led, lockAeWb: true), "photometric_4led defaults lock_ae_wb=true")

    check(CaptureProfileCommand.parse(wsPayload: ["profile": "unknown_profile"]) == nil, "unknown profile rejected")
    check(CaptureProfileCommand.parse(wsPayload: [:]) == nil, "missing profile rejected")
}

// 8. Contract W3-B: capture_photo metadata parsing, depth_source resolution, and camera_meta serialization
do {
    let req = RemoteCaptureRequest.parse(wsPayload: [
        "type": "capture_photo",
        "pair_id": "ps_ring0_s004_l2",
        "led_mask": 4,
        "ps_group_id": "ring0_pose04",
        "lock_ae_wb": true,
        "depth_source": "lidar",
    ])
    check(req != nil, "valid Contract W3-B capture_photo payload parses")
    if let req {
        check(req.shotId == "ps_ring0_s004_l2", "shotId preserved")
        check(req.ledMask == 4 && req.psGroupId == "ring0_pose04", "led_mask and ps_group_id preserved")
        check(req.lockAeWb == true && req.depthSource == "lidar", "lock_ae_wb and depth_source preserved")
        check(req.requiresStrictThermalGuard, "4-LED PS capture enables strict thermal guard")
    }

    // Invalid led_mask / path-traversal ps_group_id rejected
    check(RemoteCaptureRequest.parse(wsPayload: ["led_mask": 16]) == nil, "led_mask > 15 rejected")
    check(RemoteCaptureRequest.parse(wsPayload: ["led_mask": -1]) == nil, "led_mask < 0 rejected")
    check(RemoteCaptureRequest.parse(wsPayload: ["ps_group_id": "../escape"]) == nil, "traversal ps_group_id rejected")
    check(RemoteCaptureRequest.parse(wsPayload: ["pair_id": "bad/id"]) == nil, "slash pair_id rejected")

    // Depth source resolution
    check(RemoteCaptureRequest.resolveDepthSource(requested: nil, isFrontTrueDepth: true, hasDepthData: true) == "truedepth",
          "front TrueDepth with depth resolves to truedepth")
    check(RemoteCaptureRequest.resolveDepthSource(requested: nil, isFrontTrueDepth: false, hasDepthData: true) == "lidar",
          "rear with depth resolves to lidar")
    check(RemoteCaptureRequest.resolveDepthSource(requested: nil, isFrontTrueDepth: false, hasDepthData: false) == nil,
          "no depth resolves to nil")
    check(RemoteCaptureRequest.resolveDepthSource(requested: "truedepth", isFrontTrueDepth: false, hasDepthData: false) == "truedepth",
          "explicit depth_source preserved")

    // Contract W3-B camera_meta JSON output
    let json = CameraMetadataContractC.buildJSONString(
        iso: 125,
        shutterSeconds: 0.002,
        lensPosition: 0.5,
        sensorMode: "frontTrueDepth",
        isProRAW: false,
        lidarAvailable: true,
        resolution: "4032×3024",
        zoomFactor: 1.0,
        lens: "front",
        captureTimestampMs: 1_735_000_555_000,
        exposureSeconds: 0.002,
        depthSource: "truedepth",
        ledMask: 8,
        psGroupId: "grp_td_01"
    )
    check(json != nil, "W3-B camera_meta JSON builds")
    let obj = (try? JSONSerialization.jsonObject(with: Data(json!.utf8)) as? [String: Any]) ?? [:]
    check((obj["sensor_mode"] as? String) == "frontTrueDepth", "camera_meta emits sensor_mode=frontTrueDepth")
    check((obj["depth_source"] as? String) == "truedepth", "camera_meta emits depth_source=truedepth")
    check((obj["led_mask"] as? Int) == 8, "camera_meta emits led_mask=8")
    check((obj["ps_group_id"] as? String) == "grp_td_01", "camera_meta emits ps_group_id")
    check((obj["iso"] as? Double) == 125.0, "camera_meta emits iso")
    check((obj["exposure_s"] as? Double) == 0.002, "camera_meta emits exposure_s")
}

// 9. Dedicated non-project AutoRig calibration capture request & state parsing
do {
    let calReq = RemoteCaptureRequest.parse(wsPayload: [
        "type": "capture_photo",
        "purpose": "rig_calibration",
        "run_id": "rcal_abc123",
        "upload_path": "/api/rig/calibrate/upload",
        "pair_id": "rcal_r1_01",
        "lock_ae_wb": true,
        "refocus_sweep": true,
    ])
    check(calReq != nil && calReq!.isRigCalibration, "valid rig_calibration capture request parses")
    check(calReq?.refocusSweep == true, "refocus_sweep preserved on rig_calibration request")
    check(calReq?.uploadPath == "/api/rig/calibrate/upload", "allowlisted calibration upload path preserved")

    check(RemoteCaptureRequest.parse(wsPayload: [
        "type": "capture_photo",
        "purpose": "rig_calibration",
        "run_id": "rcal_abc123",
        "upload_path": "/api/sessions/evil/upload",
        "pair_id": "rcal_r1_01",
    ]) == nil, "non-allowlisted calibration upload_path rejected")
    check(RemoteCaptureRequest.parse(wsPayload: [
        "type": "capture_photo",
        "purpose": "rig_calibration",
        "upload_path": "/api/rig/calibrate/upload",
        "pair_id": "rcal_r1_01",
    ]) == nil, "rig_calibration missing run_id rejected")

    let state = RigCalibrationRunState.parse([
        "active": false,
        "phase": "done",
        "status": "completed",
        "pct": 100,
        "completed_shots": 12,
        "total_shots": 12,
        "rig_calibration": [
            "reprojection_rms_mm": 0.14,
            "pose_count": 12,
            "status": "green",
            "marker_polarity": "inverted",
            "mat_layout": "xl_450_platter",
            "solved_intrinsics": ["focal_35mm_equiv": 13.7],
        ],
    ])
    check(!state.active && state.phase == "done" && state.rmsMm == 0.14, "RigCalibrationRunState parses completion")
    check(state.markerPolarity == "inverted" && state.focal35mmEquiv == 13.7, "RigCalibrationRunState parses solved optics & polarity")

    // Default 3-ring / 18-shot XL fallback on empty dict
    let emptyState = RigCalibrationRunState.parse([:])
    check(emptyState.ringCount == 3 && emptyState.totalShots == 18, "RigCalibrationRunState defaults to 3 rings / 18 shots")
    check(emptyState.rmsMm == nil && emptyState.turntableSlipWarning == nil, "RigCalibrationRunState empty optional fields are nil")

    // Full c384481 payload with kinematic metrics, sag, arm_scale_note, turntable_slip_warning, and bool/NaN guards
    let fullState = RigCalibrationRunState.parse([
        "active": false,
        "phase": "done",
        "status": "completed",
        "pct": 100,
        "completed_shots": 18,
        "total_shots": 18,
        "rig_calibration": [
            "kinematic_surface_rms_mm": 1.089,
            "reprojection_rms_mm": 2.312,
            "rms_mm": 2.312,
            "kinematic_reproj_rms_4k_px": 7.08,
            "rotation_rms_deg": 0.30,
            "pose_count": 18,
            "status": "fail",
            "marker_polarity": "inverted",
            "mat_layout": "xl_450_platter",
            "elevation_arm": [
                "angle_scale": 1.0171,
                "sag_cos_deg": -5.33,
            ],
            "arm_scale_note": "Compensated +1.7% elevation arm travel scaling.",
            "turntable_slip_warning": "Detected 1 turntable step slip > 1.5°.",
            "solved_intrinsics": ["focal_35mm_equiv": 25.12],
        ],
    ])
    check(fullState.rmsMm != nil && approx(fullState.rmsMm!, 1.089), "kinematic_surface_rms_mm takes precedence over rms_mm")
    check(fullState.camCenterRmsMm != nil && approx(fullState.camCenterRmsMm!, 2.312), "camCenterRmsMm parses rms_mm")
    check(fullState.kinematicReprojRms4kPx != nil && approx(fullState.kinematicReprojRms4kPx!, 7.08), "kinematic_reproj_rms_4k_px parses")
    check(fullState.rotationRmsDeg != nil && approx(fullState.rotationRmsDeg!, 0.30), "rotation_rms_deg parses")
    check(fullState.armAngleScale != nil && approx(fullState.armAngleScale!, 1.0171), "elevation_arm.angle_scale parses")
    check(fullState.armSagCosDeg != nil && approx(fullState.armSagCosDeg!, -5.33), "elevation_arm.sag_cos_deg parses")
    check(fullState.armScaleNote == "Compensated +1.7% elevation arm travel scaling.", "arm_scale_note parses")
    check(fullState.turntableSlipWarning == "Detected 1 turntable step slip > 1.5°.", "turntable_slip_warning parses")
    check(fullState.calStatus == "fail", "fail calStatus preserved")

    let badNumerics = RigCalibrationRunState.parse([
        "rig_calibration": [
            "kinematic_surface_rms_mm": true,
            "kinematic_reproj_rms_4k_px": Double.nan,
            "rotation_rms_deg": Double.infinity,
            "rms_mm": false,
            "arm_scale_note": "   ",
            "turntable_slip_warning": "",
        ],
    ])
    check(badNumerics.rmsMm == nil && badNumerics.kinematicReprojRms4kPx == nil && badNumerics.rotationRmsDeg == nil && badNumerics.camCenterRmsMm == nil,
          "bool and non-finite kinematic numerics rejected")
    check(badNumerics.armScaleNote == nil && badNumerics.turntableSlipWarning == nil,
          "blank/whitespace note and warning normalized to nil")

    // Orientation-aware platter focus ROI mapping (1920x1080)
    let r0 = CalibrationFocusROI.sensorRect(width: 1920, height: 1080, rotationDegrees: 0)
    check(r0.minX == 115 && r0.maxX == 1804 && r0.minY == 216 && r0.maxY == 1015, "focus ROI 0 deg maps visual platter rect")

    let r90 = CalibrationFocusROI.sensorRect(width: 1920, height: 1080, rotationDegrees: 90)
    check(r90.minX == 384 && r90.maxX == 1804 && r90.minY == 64 && r90.maxY == 1015, "focus ROI 90 deg skips sensor-left room wall")

    let r180 = CalibrationFocusROI.sensorRect(width: 1920, height: 1080, rotationDegrees: 180)
    check(r180.minX == 115 && r180.maxX == 1804 && r180.minY == 64 && r180.maxY == 864, "focus ROI 180 deg skips sensor-bottom room wall")

    let r270 = CalibrationFocusROI.sensorRect(width: 1920, height: 1080, rotationDegrees: 270)
    check(r270.minX == 115 && r270.maxX == 1536 && r270.minY == 64 && r270.maxY == 1015, "focus ROI 270 deg skips sensor-right room wall")

    check(CalibrationFocusROI.sensorRect(width: 1920, height: 1080, rotationDegrees: -90) == r270, "focus ROI normalizes -90 deg to 270 deg")
    check(CalibrationFocusROI.sensorRect(width: 1920, height: 1080, rotationDegrees: 450) == r90, "focus ROI normalizes 450 deg to 90 deg")

    let tiny = CalibrationFocusROI.sensorRect(width: 8, height: 8, rotationDegrees: 90)
    check(tiny == CalibrationFocusROI.PixelRect(minX: 0, maxX: 6, minY: 0, maxY: 6), "focus ROI tiny buffer falls back safely")

    // RemoteFocusCommand parsing (auto, platter, point, manual, and strict rejections)
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": "auto"]) == .auto, "set_focus auto parses")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": "PLATTER"]) == .platter, "set_focus platter parses case-insensitively")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": 0.58]) == .locked(0.58), "set_focus numeric parses")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": 0]) == .locked(0.0), "set_focus 0 parses")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": 1.0]) == .locked(1.0), "set_focus 1.0 parses")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": "point", "x": 0.4, "y": 0.7]) == .point(x: 0.4, y: 0.7), "set_focus point parses")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": "point", "x": 0.4]) == nil, "set_focus point rejects missing y")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": "point", "x": true, "y": 0.5]) == nil, "set_focus point rejects bool")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": "point", "x": -0.01, "y": 0.5]) == nil, "set_focus point rejects negative x")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": "point", "x": 0.5, "y": 1.01]) == nil, "set_focus point rejects y > 1")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": "point", "x": Double.nan, "y": 0.5]) == nil, "set_focus point rejects NaN")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": true]) == nil, "set_focus rejects bool")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": -0.1]) == nil, "set_focus rejects negative numeric")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": 1.2]) == nil, "set_focus rejects > 1 numeric")
    check(RemoteFocusCommand.parse(wsPayload: ["focus_position": "manual"]) == nil, "set_focus rejects invalid string")

    // Platter-weighted focus ROI (excludes top 22% background wall + outer 10% side clutter)
    let p0 = CalibrationFocusROI.platterSensorRect(width: 1000, height: 1000, rotationDegrees: 0)
    check(p0.minX == 100 && p0.maxX == 900 && p0.minY == 220 && p0.maxY == 940, "platter ROI 0 deg")
    let p90 = CalibrationFocusROI.platterSensorRect(width: 1000, height: 1000, rotationDegrees: 90)
    check(p90.minX == 220 && p90.maxX == 940 && p90.minY == 100 && p90.maxY == 900, "platter ROI 90 deg")
    let p180 = CalibrationFocusROI.platterSensorRect(width: 1000, height: 1000, rotationDegrees: 180)
    check(p180.minX == 100 && p180.maxX == 900 && p180.minY == 60 && p180.maxY == 780, "platter ROI 180 deg")
    let p270 = CalibrationFocusROI.platterSensorRect(width: 1000, height: 1000, rotationDegrees: 270)
    check(p270.minX == 60 && p270.maxX == 780 && p270.minY == 100 && p270.maxY == 900, "platter ROI 270 deg")

    // Visual point -> sensor point rotation mapping
    let pt0 = CalibrationFocusROI.visualPointToSensorPoint(x: 0.25, y: 0.80, rotationDegrees: 0)!
    check(approx(pt0.sx, 0.25) && approx(pt0.sy, 0.80), "point map 0 deg")
    let pt90 = CalibrationFocusROI.visualPointToSensorPoint(x: 0.25, y: 0.80, rotationDegrees: 90)!
    check(approx(pt90.sx, 0.80) && approx(pt90.sy, 0.75), "point map 90 deg")
    let pt180 = CalibrationFocusROI.visualPointToSensorPoint(x: 0.25, y: 0.80, rotationDegrees: 180)!
    check(approx(pt180.sx, 0.75) && approx(pt180.sy, 0.20), "point map 180 deg")
    let pt270 = CalibrationFocusROI.visualPointToSensorPoint(x: 0.25, y: 0.80, rotationDegrees: 270)!
    check(approx(pt270.sx, 0.20) && approx(pt270.sy, 0.25), "point map 270 deg")
    check(CalibrationFocusROI.visualPointToSensorPoint(x: -0.1, y: 0.5, rotationDegrees: 0) == nil, "point map rejects out-of-range")
    check(CalibrationFocusROI.visualPointToSensorPoint(x: Double.infinity, y: 0.5, rotationDegrees: 0) == nil, "point map rejects infinity")

    // Near-range sweep plan strictly excludes distant background >= 0.85 on wide lens
    let widePlan = CalibrationFocusROI.sweepPlan(isUltraWide: false, isTelephoto: false)
    check(widePlan.maxPos <= 0.80 && widePlan.coarse.allSatisfy { $0 <= 0.80 && $0 >= 0.28 }, "wide sweep plan excludes distant background")
    let uwPlan = CalibrationFocusROI.sweepPlan(isUltraWide: true, isTelephoto: false)
    check(uwPlan.maxPos == 0.90 && uwPlan.minPos == 0.52, "ultrawide sweep plan bounds")
    let telePlan = CalibrationFocusROI.sweepPlan(isUltraWide: false, isTelephoto: true)
    check(telePlan.maxPos == 0.80 && telePlan.minPos == 0.24, "telephoto sweep plan bounds")

    // Battery telemetry formatter
    check(BatteryTelemetryFormatter.normalizedPercent(level: -1.0) == nil, "battery -1.0 unknown returns nil")
    check(BatteryTelemetryFormatter.normalizedPercent(level: 0.0) == 0, "battery 0.0 returns 0")
    check(BatteryTelemetryFormatter.normalizedPercent(level: 0.504) == 50, "battery 0.504 rounds to 50")
    check(BatteryTelemetryFormatter.normalizedPercent(level: 1.0) == 100, "battery 1.0 returns 100")
    check(BatteryTelemetryFormatter.normalizedPercent(level: 1.2) == nil, "battery >1.0 returns nil")
    check(BatteryTelemetryFormatter.normalizedPercent(level: Float.nan) == nil, "battery NaN returns nil")
    check(BatteryTelemetryFormatter.normalizedPercent(level: Float.infinity) == nil, "battery Inf returns nil")
    check(BatteryTelemetryFormatter.wireState(rawState: "Charging") == "charging", "battery charging normalized")
    check(BatteryTelemetryFormatter.wireState(rawState: " full ") == "full", "battery full normalized")
    check(BatteryTelemetryFormatter.wireState(rawState: "unplugged") == "unplugged", "battery unplugged normalized")
    check(BatteryTelemetryFormatter.wireState(rawState: "unknown") == nil, "battery unknown returns nil")
}

print("All continuous sweep & calibration checks passed")
