// SPDX-License-Identifier: MPL-2.0
// Runs IMU streaming command parsing, unit conversion, timestamp mapping, and batch buffer checks on macOS:
//   swiftc Sources/ImuStreamSupport.swift Tests/ImuStreamCheck/main.swift -o /tmp/imu-stream-check && /tmp/imu-stream-check
import Foundation

func check(_ condition: Bool, _ name: String) {
    print(condition ? "PASS  \(name)" : "FAIL  \(name)")
    if !condition { exit(1) }
}

func approx(_ a: Double, _ b: Double, eps: Double = 1e-4) -> Bool {
    abs(a - b) <= eps
}

// 1. ImuStreamCommand.parse
do {
    let validEnable = ImuStreamCommand.parse(wsPayload: [
        "type": "imu_stream_control",
        "enabled": true,
        "rate_hz": 100,
        "run_id": "  rvib_12345678  ",
    ])
    check(validEnable == ImuStreamCommand(enabled: true, rateHz: 100, runId: "rvib_12345678"), "valid enable command parses and trims run_id")

    let validDisable = ImuStreamCommand.parse(wsPayload: ["enabled": false])
    check(validDisable == ImuStreamCommand(enabled: false, rateHz: 100, runId: ""), "disable command uses default rate and empty run_id")

    let clampedLow = ImuStreamCommand.parse(wsPayload: ["enabled": true, "rate_hz": 5])
    check(clampedLow?.rateHz == 20, "rate_hz below 20 clamps to 20")

    let clampedHigh = ImuStreamCommand.parse(wsPayload: ["enabled": true, "rate_hz": 500])
    check(clampedHigh?.rateHz == 100, "rate_hz above 100 clamps to 100")

    let floatRate = ImuStreamCommand.parse(wsPayload: ["enabled": true, "rate_hz": NSNumber(value: 74.6)])
    check(floatRate?.rateHz == 75, "numeric NSNumber rate_hz rounds cleanly")

    let boolRate = ImuStreamCommand.parse(wsPayload: ["enabled": true, "rate_hz": true])
    check(boolRate?.rateHz == 100, "Bool rate_hz ignored in favor of default 100")

    let nanRate = ImuStreamCommand.parse(wsPayload: ["enabled": true, "rate_hz": Double.nan])
    check(nanRate?.rateHz == 100, "NaN rate_hz ignored in favor of default 100")

    let longRunId = String(repeating: "a", count: 80)
    let truncCmd = ImuStreamCommand.parse(wsPayload: ["enabled": true, "run_id": longRunId])
    check(truncCmd?.runId.count == 64, "run_id truncates to 64 characters")

    check(ImuStreamCommand.parse(wsPayload: ["rate_hz": 100]) == nil, "missing enabled rejected")
    check(ImuStreamCommand.parse(wsPayload: ["enabled": "true"]) == nil, "non-Bool enabled rejected")
}

// 2. ImuSample.fromCoreMotion (unit conversion, clamping, non-finite rejection, wire dict)
do {
    let s = ImuSample.fromCoreMotion(
        timestampMs: 1_700_000_000_123.456,
        rotXRadS: Double.pi,
        rotYRadS: -Double.pi / 2.0,
        rotZRadS: 0.0,
        accXG: 1.0,
        accYG: -0.5,
        accZG: 0.0
    )
    check(s != nil, "valid CoreMotion sample converts")
    if let s {
        check(approx(s.tMs, 1_700_000_000_123.46, eps: 1e-3), "t_ms rounds to 2 decimals")
        check(approx(s.gx, 180.0), "rotX pi rad/s converts to 180 deg/s")
        check(approx(s.gy, -90.0), "rotY -pi/2 rad/s converts to -90 deg/s")
        check(approx(s.gz, 0.0), "rotZ 0 rad/s converts to 0 deg/s")
        check(approx(s.ax, 9.8067), "accX 1 g converts to 9.8067 m/s^2")
        check(approx(s.ay, -4.9033), "accY -0.5 g converts to -4.9033 m/s^2")
        check(approx(s.az, 0.0), "accZ 0 g converts to 0 m/s^2")

        let dict = s.asWireDict()
        check(Set(dict.keys) == Set(["t_ms", "gx", "gy", "gz", "ax", "ay", "az"]), "wire dict has exact 7 keys")
    }

    let clamped = ImuSample.fromCoreMotion(
        timestampMs: 100.0,
        rotXRadS: 100.0,
        rotYRadS: -100.0,
        rotZRadS: 0.0,
        accXG: 50.0,
        accYG: -50.0,
        accZG: 0.0
    )
    check(clamped != nil && clamped!.gx == 2000.0 && clamped!.gy == -2000.0, "gyro clamps to +/-2000 deg/s")
    check(clamped != nil && clamped!.ax == 100.0 && clamped!.ay == -100.0, "accel clamps to +/-100 m/s^2")

    check(ImuSample.fromCoreMotion(timestampMs: Double.nan, rotXRadS: 0, rotYRadS: 0, rotZRadS: 0, accXG: 0, accYG: 0, accZG: 0) == nil, "NaN timestamp rejected")
    check(ImuSample.fromCoreMotion(timestampMs: 10, rotXRadS: Double.infinity, rotYRadS: 0, rotZRadS: 0, accXG: 0, accYG: 0, accZG: 0) == nil, "Inf gyro rejected")
    check(ImuSample.fromCoreMotion(timestampMs: 10, rotXRadS: 0, rotYRadS: 0, rotZRadS: 0, accXG: 0, accYG: -Double.infinity, accZG: 0) == nil, "Inf accel rejected")
}

// 3. ImuTimestampMapper
do {
    var mapper = ImuTimestampMapper()
    let baseServer = 1_700_000_000_000.0
    let t0 = mapper.map(hardwareSeconds: 100.00, serverNowMs: baseServer)
    let t1 = mapper.map(hardwareSeconds: 100.01, serverNowMs: baseServer + 14.0)
    let t2 = mapper.map(hardwareSeconds: 100.02, serverNowMs: baseServer + 19.0)
    check(approx(t0, baseServer), "initial timestamp anchors to serverNowMs")
    check(approx(t1 - t0, 10.0), "10 ms hardware step stays exact despite delivery jitter")
    check(approx(t2 - t1, 10.0), "consecutive hardware steps stay smooth")

    // Large clock shift (> 250 ms) triggers re-anchor
    let shifted = mapper.map(hardwareSeconds: 100.03, serverNowMs: baseServer + 500.0)
    check(approx(shifted, baseServer + 500.0), "clock shift > 250 ms re-anchors")

    // Backwards hardware timestamp triggers re-anchor
    let rewound = mapper.map(hardwareSeconds: 50.0, serverNowMs: baseServer + 520.0)
    check(approx(rewound, baseServer + 520.0), "backwards hardware timestamp re-anchors")

    // Invalid hardware timestamps fall back cleanly
    check(approx(mapper.map(hardwareSeconds: 0.0, serverNowMs: baseServer + 600.0), baseServer + 600.0), "zero hardware timestamp falls back to serverNowMs")
    check(approx(mapper.map(hardwareSeconds: Double.nan, serverNowMs: baseServer + 700.0), baseServer + 700.0), "NaN hardware timestamp falls back to serverNowMs")
}

// 4. ImuBatchBuffer FIFO drop-oldest, drainBatch cap, and wire payload schema
do {
    let buffer = ImuBatchBuffer(maxBuffered: 5, maxBatchSize: 3)
    for i in 0..<8 {
        buffer.append(ImuSample(tMs: Double(i), gx: 0, gy: 0, gz: 0, ax: 0, ay: 0, az: 0))
    }
    check(buffer.count == 5, "buffer enforces maxBuffered cap")

    let first = buffer.drainBatch()
    check(first.map(\.tMs) == [3.0, 4.0, 5.0], "FIFO drop-oldest keeps newest 5 and drains oldest 3")
    check(buffer.count == 2, "2 samples remain after first drain")

    let second = buffer.drainBatch()
    check(second.map(\.tMs) == [6.0, 7.0], "second drain returns remaining samples")
    check(buffer.drainBatch().isEmpty, "empty buffer drains empty array")

    let payload = ImuBatchBuffer.makeBatchPayload(runId: String(repeating: "r", count: 70), samples: second)
    check(payload["type"] as? String == "imu_batch", "payload type is imu_batch")
    check(payload["source"] as? String == "native_ios", "payload source is native_ios")
    check((payload["run_id"] as? String)?.count == 64, "payload run_id truncated to 64 chars")
    check((payload["samples"] as? [[String: Any]])?.count == 2, "payload contains serialized sample dicts")
    check(JSONSerialization.isValidJSONObject(payload), "payload is valid JSON object")

    buffer.append(ImuSample(tMs: 99.0, gx: 1, gy: 2, gz: 3, ax: 4, ay: 5, az: 6))
    buffer.clear()
    check(buffer.count == 0, "clear empties buffer")
}

print("All ImuStreamCheck assertions passed.")
