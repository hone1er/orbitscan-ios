// SPDX-License-Identifier: MPL-2.0
import Foundation

/// The files one photo has delivered so far. ProRAW delivers a RAW and a processed image separately.
struct CaptureParts {
    var processedImage: Data?
    var rawImage: Data?
    var depthBin: Data?
    var depthMeta: String?
    /// Contract C calibrated camera metadata populated from AVCapturePhoto / AVDepthData.
    var calibrationIntrinsics: [[Double]]?
    var calibrationRefDims: [Double]?
    var captureTimestampMs: Int64?
    var actualExposureSeconds: Double?
    var actualISO: Float?

    var hasImage: Bool { processedImage != nil || rawImage != nil }
}

/// Keeps overlapping photos apart: which are in flight, what each has delivered, and its shot name.
///
/// The shutter is busy only while the sensor exposes one photo, or when `maxInFlight` photos are still
/// being saved. Safe to call from any queue; callbacks never run while the lock is held.
/// `Snapshot` is whatever the caller wants to remember from the moment of the press.
final class CapturePipeline<Snapshot> {
    struct Finished {
        let shotId: String
        let snapshot: Snapshot
        let parts: CaptureParts
        /// Why there is no photo, or nil when the camera reported no problem.
        let problem: String?
    }

    enum Refusal: Error {
        case exposing, full, bracketRunning

        var message: String {
            switch self {
            case .exposing: return "Still taking the last photo…"
            case .full: return "Still saving the last photos…"
            case .bracketRunning: return "Still taking the focus stack…"
            }
        }
    }

    private struct Capture {
        let shotId: String
        /// Set when the name came from this pipeline's own counter.
        let number: Int?
        /// Order of acceptance. Later photos wait behind earlier ones in the camera.
        let order: Int
        let snapshot: Snapshot
        var onExposed: (() -> Void)?
        let completion: (Finished) -> Void
        var parts = CaptureParts()
        var deadline: DispatchTime
    }

    let maxInFlight: Int
    /// Runs after `inFlightCount` or `isShutterBusy` may have changed, on any queue. Set before the first photo.
    var onChange: () -> Void = {}
    private let exposureTimeout: TimeInterval
    private let captureTimeout: TimeInterval
    private let timers = DispatchQueue(label: "org.orbitscan.ios.capture-pipeline.timers", qos: .userInitiated)

    private let lock = NSLock()
    // Everything below is used only while holding `lock`.
    private var inFlightCaptures: [Int64: Capture] = [:]
    private var activeExposurePhotoID: Int64?
    private var acceptedCount = 0
    private var lastShotNumber = 0
    private var unusedNumbers: Set<Int> = []
    private var bracketReserved = false
    private var bracketReady: (() -> Void)?

    init(maxInFlight: Int = 4, exposureTimeout: TimeInterval = 1.2, captureTimeout: TimeInterval = 15) {
        self.maxInFlight = maxInFlight
        self.exposureTimeout = exposureTimeout
        self.captureTimeout = captureTimeout
    }

    var inFlightCount: Int { lock.withLock { inFlightCaptures.count } }

    var isShutterBusy: Bool {
        lock.withLock { activeExposurePhotoID != nil || inFlightCaptures.count >= maxInFlight }
    }

    // MARK: - One photo

    /// Take a place for a photo. Call right before asking the camera for it.
    /// Pass `shotId` when Studio already named the shot; otherwise the next number is used, and only if accepted.
    /// `completion` runs exactly once for an accepted photo, and never for a refused one.
    func accept(
        photoID: Int64,
        shotId: String? = nil,
        inBracket: Bool = false,
        snapshot: Snapshot,
        onExposed: (() -> Void)? = nil,
        completion: @escaping (Finished) -> Void
    ) -> Result<String, Refusal> {
        let result: Result<String, Refusal> = lock.withLock {
            guard inBracket == bracketReserved else { return .failure(.bracketRunning) }
            guard activeExposurePhotoID == nil else { return .failure(.exposing) }
            guard inFlightCaptures.count < maxInFlight else { return .failure(.full) }

            let number = shotId == nil ? nextShotNumber() : nil
            let name = shotId ?? String(format: "shot_%03d", number ?? 0)
            acceptedCount += 1
            inFlightCaptures[photoID] = Capture(
                shotId: name,
                number: number,
                order: acceptedCount,
                snapshot: snapshot,
                onExposed: onExposed,
                completion: completion,
                deadline: .now() + captureTimeout
            )
            activeExposurePhotoID = photoID
            return .success(name)
        }
        guard case .success = result else { return result }

        // iOS can skip the "photo taken" callback after an interruption: never leave the shutter locked.
        timers.asyncAfter(deadline: .now() + exposureTimeout) { [weak self] in
            self?.releaseExposure(photoID: photoID)
        }
        timers.asyncAfter(deadline: .now() + captureTimeout) { [weak self] in
            self?.checkDeadline(photoID: photoID)
        }
        onChange()
        return result
    }

    /// The sensor is done with this photo, so the next one can be taken while this one is saved.
    func markExposureComplete(photoID: Int64) {
        let exposedCallback: (() -> Void)? = lock.withLock {
            guard var capture = inFlightCaptures[photoID] else { return nil }
            let cb = capture.onExposed
            capture.onExposed = nil
            inFlightCaptures[photoID] = capture
            return cb
        }
        noteAnswer(photoID: photoID)
        releaseExposure(photoID: photoID)
        exposedCallback?()
    }

    /// The camera answered about this photo, so give it, and the photos waiting behind it, the full time again.
    func noteAnswer(photoID: Int64) {
        lock.withLock {
            guard let order = inFlightCaptures[photoID]?.order else { return }
            extendDeadlines(from: order)
        }
    }

    /// What was remembered at the press, or nil when the photo already finished or timed out.
    func snapshot(photoID: Int64) -> Snapshot? {
        lock.withLock { inFlightCaptures[photoID]?.snapshot }
    }

    /// Add a delivered file. Ignored when the photo already finished or timed out.
    func update(photoID: Int64, _ change: (inout CaptureParts) -> Void) {
        lock.withLock {
            guard var parts = inFlightCaptures[photoID]?.parts else { return }
            change(&parts)
            inFlightCaptures[photoID]?.parts = parts
        }
    }

    /// The camera is done with this photo. Ignored when it already finished or timed out.
    func finish(photoID: Int64, problem: String? = nil) {
        guard let capture = lock.withLock({ remove(photoID, failed: problem != nil) }) else { return }
        deliver(capture, problem: problem)
    }

    // MARK: - Focus bracket

    /// Keep the camera for a focus bracket. `whenIdle` runs once every earlier photo is saved.
    /// Returns false when another bracket has it. Until `endBracket()`, only `inBracket` photos are accepted.
    func reserveForBracket(whenIdle: @escaping () -> Void) -> Bool {
        let idle: Bool? = lock.withLock {
            guard !bracketReserved else { return nil }
            bracketReserved = true
            if inFlightCaptures.isEmpty { return true }
            bracketReady = whenIdle
            return false
        }
        if idle == true { whenIdle() }
        return idle != nil
    }

    func endBracket() {
        lock.withLock {
            bracketReserved = false
            bracketReady = nil
        }
    }

    // MARK: - Private

    private func releaseExposure(photoID: Int64) {
        let released = lock.withLock {
            guard activeExposurePhotoID == photoID else { return false }
            activeExposurePhotoID = nil
            return true
        }
        if released { onChange() }
    }

    private func checkDeadline(photoID: Int64) {
        var retryAt: DispatchTime?
        let expired: Capture? = lock.withLock {
            guard let deadline = inFlightCaptures[photoID]?.deadline else { return nil }
            guard deadline <= .now() else {
                retryAt = deadline
                return nil
            }
            return remove(photoID, failed: true)
        }
        if let expired {
            deliver(expired, problem: "The camera did not answer. Try again.")
        } else if let retryAt {
            timers.asyncAfter(deadline: retryAt) { [weak self] in self?.checkDeadline(photoID: photoID) }
        }
    }

    private func deliver(_ capture: Capture, problem: String?) {
        onChange()
        capture.completion(Finished(
            shotId: capture.shotId, snapshot: capture.snapshot, parts: capture.parts, problem: problem
        ))
        let ready: (() -> Void)? = lock.withLock {
            guard inFlightCaptures.isEmpty else { return nil }
            defer { bracketReady = nil }
            return bracketReady
        }
        ready?()
    }

    // The functions below are called only while holding `lock`.

    private func nextShotNumber() -> Int {
        lastShotNumber += 1
        return lastShotNumber
    }

    private func remove(_ photoID: Int64, failed: Bool) -> Capture? {
        guard let capture = inFlightCaptures.removeValue(forKey: photoID) else { return nil }
        if activeExposurePhotoID == photoID { activeExposurePhotoID = nil }
        extendDeadlines(from: capture.order)
        if failed || !capture.parts.hasImage, let number = capture.number {
            // No photo has this number. Use it again, unless a later photo already has a higher one.
            unusedNumbers.insert(number)
            while unusedNumbers.remove(lastShotNumber) != nil { lastShotNumber -= 1 }
        }
        return capture
    }

    private func extendDeadlines(from order: Int) {
        let deadline = DispatchTime.now() + captureTimeout
        for (id, capture) in inFlightCaptures where capture.order >= order {
            inFlightCaptures[id]?.deadline = deadline
        }
    }
}
