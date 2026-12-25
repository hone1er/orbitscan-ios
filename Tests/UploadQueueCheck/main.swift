// SPDX-License-Identifier: MPL-2.0
// Runs the real UploadQueue on macOS against a fake Studio that drops, repeats, and refuses uploads:
//   swiftc Sources/UploadQueue.swift Tests/UploadQueueCheck/main.swift -o /tmp/upload-queue-check && /tmp/upload-queue-check
import Foundation

/// A fake Studio: decides each reply, and stores a resent capture only once like the real one.
final class FakeStudio: URLProtocol {
    enum Reply { case ok, offline, lostReply, status(Int) }
    static let lock = NSLock()
    nonisolated(unsafe) static var script: [Reply] = []
    nonisolated(unsafe) static var fallback: Reply = .ok
    nonisolated(unsafe) static var stored: [String: Int] = [:]
    nonisolated(unsafe) static var requests = 0
    nonisolated(unsafe) static var paths: [String] = []
    nonisolated(unsafe) static var responseDelaySec: TimeInterval = 0
    nonisolated(unsafe) static var activeRequests = 0
    nonisolated(unsafe) static var peakConcurrentRequests = 0

    static func reset(script: [Reply] = [], fallback: Reply = .ok, delay: TimeInterval = 0) {
        lock.lock(); defer { lock.unlock() }
        self.script = script
        self.fallback = fallback
        stored = [:]
        requests = 0
        paths = []
        responseDelaySec = delay
        activeRequests = 0
        peakConcurrentRequests = 0
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { body.append(buffer, count: n) }
            stream.close()
        }
        let text = String(decoding: body, as: UTF8.self)
        let uploadId = text.components(separatedBy: "name=\"upload_id\"\r\n\r\n").last?.prefix(36).description ?? "?"
        precondition(text.contains("PHOTO-BYTES"), "photo data missing from the upload")

        Self.lock.lock()
        Self.requests += 1
        Self.activeRequests += 1
        if Self.activeRequests > Self.peakConcurrentRequests {
            Self.peakConcurrentRequests = Self.activeRequests
        }
        let delay = Self.responseDelaySec
        Self.paths.append(request.url!.path)
        let reply = Self.script.isEmpty ? Self.fallback : Self.script.removeFirst()
        switch reply {
        case .ok, .lostReply: Self.stored[uploadId, default: 0] += 1
        default: break
        }
        Self.lock.unlock()

        let finishRequest = {
            Self.lock.lock()
            Self.activeRequests = max(0, Self.activeRequests - 1)
            Self.lock.unlock()
            switch reply {
            case .offline, .lostReply:
                self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            case .ok:
                self.respond(200, #"{"id":"f_1"}"#)
            case .status(let code):
                self.respond(code, #"{"detail":"refused"}"#)
            }
        }
        if delay > 0 {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: finishRequest)
        } else {
            finishRequest()
        }
    }

    private func respond(_ code: Int, _ json: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

func check(_ condition: Bool, _ name: String) {
    print(condition ? "PASS  \(name)" : "FAIL  \(name)")
    if !condition { exit(1) }
}

func wait(_ seconds: Double = 10, until condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    return condition()
}

let root = FileManager.default.temporaryDirectory.appendingPathComponent("upload-queue-check-\(UUID().uuidString)")
let config = URLSessionConfiguration.ephemeral
config.protocolClasses = [FakeStudio.self]
let session = URLSession(configuration: config)
nonisolated(unsafe) var online = true
nonisolated(unsafe) var connectedMac = "mac-a"

func makeQueue() -> UploadQueue {
    let queue = UploadQueue(directory: root, urlSession: session)
    queue.destination = { item in
        guard online else { return .hold("Not connected") }
        guard CaptureTarget.isSameStudio(itemKey: item.studioKey, itemHost: item.studioHost, key: connectedMac, host: "h") else {
            return .wrongStudio
        }
        return .send(URLRequest(url: URL(string: "https://studio.local/api/sessions/\(item.sessionId)/upload")!))
    }
    return queue
}

func add(_ queue: UploadQueue, _ count: Int) {
    var saved = 0
    for n in 0..<count {
        queue.add(
            kind: .photo, shotId: "shot_\(n)", target: CaptureTarget(sessionId: "scan_a", studioKey: "mac-a", studioHost: "h"),
            fields: ["pair_id": "shot_\(n)"],
            attachments: [UploadAttachment(field: "file", filename: "a.heic", mimeType: "image/heic", data: Data("PHOTO-BYTES".utf8))]
        ) { error in
            check(error == nil, "photo \(n) saved on the phone")
            saved += 1
        }
    }
    check(wait { saved == count }, "\(count) photo(s) saved before sending")
}

func filesOnDisk() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: root.path).count) ?? 0 }

// 1. Offline captures survive the app closing, then arrive exactly once
FakeStudio.reset()
online = false
var queue = makeQueue()
add(queue, 5)
check(FakeStudio.requests == 0 && filesOnDisk() == 5, "nothing is sent while offline")
queue = makeQueue()
check(queue.items.count == 5, "photos are still there after the app restarts")
check(queue.items.map(\.shotId) == (0..<5).map { "shot_\($0)" }, "photos stay in the order they were taken")
online = true
queue.resume()
check(wait { queue.items.isEmpty }, "all photos are sent once the connection returns")
check(FakeStudio.stored.count == 5 && filesOnDisk() == 0, "Studio has all 5 and the phone is clean")

// 2. Lost replies and dropped connections are retried with the same ID
FakeStudio.reset(script: [.offline, .lostReply, .status(503)])
add(queue, 2)
check(wait(20) { queue.items.isEmpty }, "dropped uploads are retried")
check(FakeStudio.stored.count == 2, "a resent photo keeps its ID (\(FakeStudio.requests) requests, 2 photos)")

// 3. A refused photo is kept, does not block others, and can be moved to another scan
FakeStudio.reset(script: [.status(404)])
add(queue, 1)
check(wait { queue.blockedItems.count == 1 }, "a photo for a deleted scan is kept, not lost")
add(queue, 1)
check(wait { queue.items.count == 1 }, "other photos keep sending")
queue = makeQueue()
check(queue.blockedItems.count == 1 && filesOnDisk() == 1, "the refused photo survives a restart")
let scanB = CaptureTarget(sessionId: "scan_b", studioKey: "mac-a", studioHost: "h")
queue.retry(ids: Set(queue.blockedItems.map(\.id)), target: scanB)
check(wait { queue.items.isEmpty }, "it can be sent to another scan")
check(FakeStudio.paths.last == "/api/sessions/scan_b/upload", "it went to the scan the user chose")

// Photos never go to a different Mac by themselves, even one that now has the same address
FakeStudio.reset()
connectedMac = "mac-b"
add(queue, 2)
check(wait { queue.wrongStudioIds.count == 2 }, "photos for another Mac are held")
check(!wait(1) { FakeStudio.requests > 0 }, "nothing was sent to the wrong Mac")
connectedMac = "mac-a"
queue.resume()
check(wait { queue.items.isEmpty && queue.wrongStudioIds.isEmpty }, "they send when the right Mac is back")
typealias T = CaptureTarget
check(!T.isSameStudio(itemKey: "a", itemHost: "h", key: "b", host: "h"), "same address, different Mac: refused")
check(T.isSameStudio(itemKey: "a", itemHost: "usb", key: "a", host: "wifi"), "same Mac, different address: accepted")
check(!T.isSameStudio(itemKey: "", itemHost: "h", key: "b", host: "other"), "unknown Mac, different address: refused")
check(!T.isSameStudio(itemKey: "", itemHost: "", key: "b", host: ""), "nothing known: refused")

// A rejected sign-in asks to sign in again, then stops with a clear reason
FakeStudio.reset(fallback: .status(401))
var signIns = 0
queue.onSignInNeeded = { signIns += 1; queue.resume() }
add(queue, 1)
check(wait(20) { queue.blockedItems.count == 1 }, "a refused sign-in is explained, not retried forever")
check(signIns == 2 && FakeStudio.requests == 3, "it tried to sign in again first")
FakeStudio.reset()
queue.retry(ids: Set(queue.blockedItems.map(\.id)))
check(wait { queue.items.isEmpty }, "it sends once the token is right")

// 4. A half-written capture from a crash is cleaned up
try FileManager.default.createDirectory(at: root.appendingPathComponent("partial-x"), withIntermediateDirectories: true)
queue = makeQueue()
check(queue.items.isEmpty && filesOnDisk() == 0, "half-written files are cleaned up")

// 5. Bounded queue caps (count & disk bytes), retrying count, and cancelPending cleanup
let boundedRoot = FileManager.default.temporaryDirectory.appendingPathComponent("orbitscan-bounded-\(UUID().uuidString)")
online = false
let bounded = UploadQueue(directory: boundedRoot, urlSession: session, maxQueuedCount: 3, maxDiskBytes: 25)
bounded.destination = { _ in .hold("Offline") }
for n in 0..<5 {
    var done = false
    bounded.add(
        kind: .photo,
        shotId: "cap_\(n)",
        target: CaptureTarget(sessionId: n < 4 ? "scan_cap" : "scan_other", studioKey: "mac-a", studioHost: "h"),
        fields: ["pair_id": "cap_\(n)"],
        attachments: [UploadAttachment(field: "file", filename: "a.heic", mimeType: "image/heic", data: Data(repeating: 0x41, count: 10))]
    ) { err in
        check(err == nil, "bounded capture \(n) saved")
        done = true
    }
    check(wait { done }, "bounded capture \(n) finished saving")
}
// 25-byte disk cap holds at most 2 items of 10 bytes each (FIFO eviction dropped oldest 3)
check(wait { bounded.items.count == 2 && bounded.droppedCount == 3 }, "byte cap evicts oldest FIFO and reports dropped count")
check(bounded.items.map(\.shotId) == ["cap_3", "cap_4"], "newest items survive FIFO eviction")
check(bounded.totalDiskBytes == 20, "totalDiskBytes tracks bounded queue footprint")
bounded.clearDroppedCount()
check(wait { bounded.droppedCount == 0 }, "clearDroppedCount resets notice")
bounded.cancelPending(forSession: "scan_cap")
check(wait { bounded.items.map(\.shotId) == ["cap_4"] }, "cancelPending cleans only the requested session")
bounded.cancelPending()
check(wait { bounded.items.isEmpty && bounded.totalDiskBytes == 0 }, "cancelPending() empties queue and disk")
try? FileManager.default.removeItem(at: boundedRoot)

// 6. Retrying count surfaces transient failure backoff and clears on delivery
let retryRoot = FileManager.default.temporaryDirectory.appendingPathComponent("orbitscan-retry-\(UUID().uuidString)")
FakeStudio.reset(fallback: .status(503))
online = true
let retryQueue = UploadQueue(directory: retryRoot, urlSession: session)
retryQueue.destination = { item in
    .send(URLRequest(url: URL(string: "https://studio.local/api/sessions/\(item.sessionId)/upload")!))
}
add(retryQueue, 1)
check(wait { retryQueue.retryingCount == 1 }, "transient server error surfaces retryingCount == 1")
FakeStudio.reset()
retryQueue.resume()
check(wait { retryQueue.items.isEmpty && retryQueue.retryingCount == 0 }, "retryingCount clears once uploaded")

// Cancelled/evicted in-flight upload completion never revives retryingCount or dead attempts
FakeStudio.reset(fallback: .status(503))
let evictInFlightRoot = FileManager.default.temporaryDirectory.appendingPathComponent("orbitscan-evict-inflight-\(UUID().uuidString)")
let cap1Queue = UploadQueue(directory: evictInFlightRoot, urlSession: session, maxQueuedCount: 1, maxDiskBytes: 1024 * 1024)
cap1Queue.destination = { item in
    .send(URLRequest(url: URL(string: "https://studio.local/api/sessions/\(item.sessionId)/upload")!))
}
var firstSaved = false
cap1Queue.add(
    kind: .photo, shotId: "older_inflight", target: CaptureTarget(sessionId: "scan_a", studioKey: "mac-a", studioHost: "h"),
    fields: ["pair_id": "older_inflight"],
    attachments: [UploadAttachment(field: "file", filename: "a.heic", mimeType: "image/heic", data: Data("PHOTO-BYTES".utf8))]
) { _ in firstSaved = true }
check(wait { firstSaved }, "older capture queued for in-flight eviction test")
var secondSaved = false
cap1Queue.add(
    kind: .photo, shotId: "newest_kept", target: CaptureTarget(sessionId: "scan_a", studioKey: "mac-a", studioHost: "h"),
    fields: ["pair_id": "newest_kept"],
    attachments: [UploadAttachment(field: "file", filename: "b.heic", mimeType: "image/heic", data: Data("PHOTO-BYTES".utf8))]
) { _ in secondSaved = true }
check(wait { secondSaved && cap1Queue.items.map(\.shotId) == ["newest_kept"] && cap1Queue.droppedCount == 1 },
      "older item always evicts before newly added item even when in-flight")
cap1Queue.cancelPending()
check(wait { cap1Queue.items.isEmpty && cap1Queue.retryingCount == 0 },
      "cancelled/evicted completions never re-insert dead attempts")
try? FileManager.default.removeItem(at: evictInFlightRoot)
try? FileManager.default.removeItem(at: retryRoot)

// 7. Bounded continuous-sweep upload concurrency (maxConcurrent = 6) & backpressure
let sweepConfig = URLSessionConfiguration.ephemeral
sweepConfig.protocolClasses = [FakeStudio.self]
sweepConfig.httpMaximumConnectionsPerHost = UploadQueue.sweepMaxConcurrent
let sweepSession = URLSession(configuration: sweepConfig)
let sweepRoot = FileManager.default.temporaryDirectory.appendingPathComponent("orbitscan-sweep-conc-\(UUID().uuidString)")
FakeStudio.reset(delay: 0.12)
online = true
let sweepQueue = UploadQueue(directory: sweepRoot, urlSession: sweepSession, maxQueuedCount: 16, maxDiskBytes: 1024 * 1024)
sweepQueue.destination = { item in
    .send(URLRequest(url: URL(string: "https://studio.local/api/sessions/\(item.sessionId)/upload")!))
}
check(sweepQueue.currentMaxConcurrent == UploadQueue.defaultMaxConcurrent, "default maxConcurrent is 2")
sweepQueue.setMaxConcurrent(99)
check(sweepQueue.currentMaxConcurrent == UploadQueue.sweepMaxConcurrent, "maxConcurrent clamps strictly to 6")
add(sweepQueue, 12)
check(wait(15) { sweepQueue.items.isEmpty }, "12 sweep frames uploaded cleanly at maxConcurrent=6")
check(FakeStudio.stored.count == 12, "all 12 sweep frames stored once")
check(FakeStudio.peakConcurrentRequests >= 4 && FakeStudio.peakConcurrentRequests <= UploadQueue.sweepMaxConcurrent,
      "bounded sweep concurrency stayed within 4..6 (peak=\(FakeStudio.peakConcurrentRequests))")
sweepQueue.setMaxConcurrent(UploadQueue.defaultMaxConcurrent)
check(sweepQueue.currentMaxConcurrent == UploadQueue.defaultMaxConcurrent, "maxConcurrent restores cleanly to 2")
check(sweepQueue.safePendingCount == 0, "safePendingCount reflects drained queue")
try? FileManager.default.removeItem(at: sweepRoot)

// 8. If the photo can't be saved, the caller is told
try FileManager.default.removeItem(at: root)
try Data().write(to: root)
var failure: Error?
queue.add(
    kind: .photo, shotId: "s", target: CaptureTarget(sessionId: "scan_a", studioKey: "", studioHost: ""), fields: [:],
    attachments: [UploadAttachment(field: "file", filename: "a", mimeType: "image/heic", data: Data("PHOTO-BYTES".utf8))]
) { failure = $0 }
check(wait { failure != nil }, "a failed save is reported, never silent")
try? FileManager.default.removeItem(at: root)
print("All upload queue checks passed")
