// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Parsed `imu_stream_control` WebSocket command sent by OrbitScan Studio.
struct ImuStreamCommand: Equatable {
    static let minRateHz = 20
    static let maxRateHz = 100
    static let defaultRateHz = 100
    static let maxRunIdLength = 64

    let enabled: Bool
    let rateHz: Int
    let runId: String

    static func parse(wsPayload: [String: Any]) -> ImuStreamCommand? {
        guard let enabled = wsPayload["enabled"] as? Bool else {
            return nil
        }

        var rateHz = defaultRateHz
        if let rawRate = wsPayload["rate_hz"] {
            if let intRate = rawRate as? Int {
                rateHz = max(minRateHz, min(maxRateHz, intRate))
            } else if !(rawRate is Bool), let num = rawRate as? NSNumber {
                let d = num.doubleValue
                if d.isFinite {
                    let clamped = max(Double(minRateHz), min(Double(maxRateHz), d.rounded()))
                    rateHz = Int(clamped)
                }
            }
        }

        let rawRunId = (wsPayload["run_id"] as? String) ?? ""
        let trimmed = rawRunId.trimmingCharacters(in: .whitespacesAndNewlines)
        let runId = String(trimmed.prefix(maxRunIdLength))

        return ImuStreamCommand(enabled: enabled, rateHz: rateHz, runId: runId)
    }
}

/// Single IMU sample converted to Studio's wire units (`deg/s`, `m/s^2`, epoch `ms`).
struct ImuSample: Equatable {
    static let radToDeg = 180.0 / Double.pi
    static let standardGravityMps2 = 9.80665
    static let maxGyroDegS = 2000.0
    static let maxAccelMps2 = 100.0

    let tMs: Double
    let gx: Double
    let gy: Double
    let gz: Double
    let ax: Double
    let ay: Double
    let az: Double

    static func fromCoreMotion(
        timestampMs: Double,
        rotXRadS: Double,
        rotYRadS: Double,
        rotZRadS: Double,
        accXG: Double,
        accYG: Double,
        accZG: Double
    ) -> ImuSample? {
        guard timestampMs.isFinite,
              rotXRadS.isFinite, rotYRadS.isFinite, rotZRadS.isFinite,
              accXG.isFinite, accYG.isFinite, accZG.isFinite else {
            return nil
        }

        let tMs = round2(timestampMs)
        let gx = round4(clamp(rotXRadS * radToDeg, limit: maxGyroDegS))
        let gy = round4(clamp(rotYRadS * radToDeg, limit: maxGyroDegS))
        let gz = round4(clamp(rotZRadS * radToDeg, limit: maxGyroDegS))
        let ax = round4(clamp(accXG * standardGravityMps2, limit: maxAccelMps2))
        let ay = round4(clamp(accYG * standardGravityMps2, limit: maxAccelMps2))
        let az = round4(clamp(accZG * standardGravityMps2, limit: maxAccelMps2))

        return ImuSample(tMs: tMs, gx: gx, gy: gy, gz: gz, ax: ax, ay: ay, az: az)
    }

    func asWireDict() -> [String: Any] {
        [
            "t_ms": tMs,
            "gx": gx,
            "gy": gy,
            "gz": gz,
            "ax": ax,
            "ay": ay,
            "az": az,
        ]
    }

    private static func clamp(_ value: Double, limit: Double) -> Double {
        max(-limit, min(limit, value))
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    private static func round4(_ value: Double) -> Double {
        (value * 10_000.0).rounded() / 10_000.0
    }
}

/// Maps monotonic CoreMotion hardware timestamps (`dm.timestamp`, seconds since boot)
/// to smooth server-aligned Unix epoch milliseconds while re-anchoring on jumps or drift.
struct ImuTimestampMapper {
    static let maxDriftMs = 250.0

    private var epochBaseMs: Double?
    private var lastHwSeconds: Double?

    mutating func reset() {
        epochBaseMs = nil
        lastHwSeconds = nil
    }

    mutating func map(hardwareSeconds: Double, serverNowMs: Double) -> Double {
        guard hardwareSeconds.isFinite, hardwareSeconds > 0 else {
            return serverNowMs
        }
        let hwMs = hardwareSeconds * 1000.0
        let needsReanchor: Bool
        if let base = epochBaseMs, let prev = lastHwSeconds {
            needsReanchor = hardwareSeconds < prev || abs((base + hwMs) - serverNowMs) > Self.maxDriftMs
        } else {
            needsReanchor = true
        }
        if needsReanchor {
            epochBaseMs = serverNowMs - hwMs
        }
        lastHwSeconds = hardwareSeconds
        return (epochBaseMs ?? (serverNowMs - hwMs)) + hwMs
    }
}

/// Thread-safe bounded FIFO batch buffer for `imu_batch` WebSocket frames.
final class ImuBatchBuffer {
    static let defaultMaxBuffered = 240
    static let defaultMaxBatchSize = 60
    static let wireSource = "native_ios"
    static let watchdogTimeoutSeconds: TimeInterval = 60.0

    private let lock = NSLock()
    private var samples: [ImuSample] = []
    private let maxBuffered: Int
    private let maxBatchSize: Int

    init(
        maxBuffered: Int = defaultMaxBuffered,
        maxBatchSize: Int = defaultMaxBatchSize
    ) {
        self.maxBuffered = max(1, maxBuffered)
        self.maxBatchSize = max(1, maxBatchSize)
    }

    func append(_ sample: ImuSample) {
        lock.lock()
        samples.append(sample)
        if samples.count > maxBuffered {
            samples.removeFirst(samples.count - maxBuffered)
        }
        lock.unlock()
    }

    func drainBatch() -> [ImuSample] {
        lock.lock()
        defer { lock.unlock() }
        guard !samples.isEmpty else { return [] }
        let take = min(maxBatchSize, samples.count)
        let batch = Array(samples.prefix(take))
        samples.removeFirst(take)
        return batch
    }

    func clear() {
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples.count
    }

    static func makeBatchPayload(runId: String, samples: [ImuSample]) -> [String: Any] {
        [
            "type": "imu_batch",
            "source": wireSource,
            "run_id": String(runId.prefix(ImuStreamCommand.maxRunIdLength)),
            "samples": samples.map { $0.asWireDict() },
        ]
    }
}
