// SPDX-License-Identifier: MPL-2.0
import Combine
import Foundation

/// One capture (a photo, or a focus stack) saved on this iPhone until Studio confirms it has it.
struct PendingUpload: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case photo
        case focusStack
    }

    struct File: Codable, Equatable {
        let field: String
        let filename: String
        let mimeType: String
        let storedName: String
    }

    /// Unique per capture. Studio uses it to store a resent photo only once.
    let id: String
    let kind: Kind
    let shotId: String
    var sessionId: String
    /// Identity of the Mac the photo was taken for, so it is never sent to a different Studio by mistake.
    var studioKey: String
    var studioHost: String
    let fields: [String: String]
    let files: [File]
    let createdAt: Date
    /// Stored payload footprint in bytes for bounded disk-cap enforcement. Optional for legacy manifests.
    var byteSize: Int64?
    /// Set when Studio refused the photo. It stays on the iPhone until the user decides what to do.
    var blockedReason: String?
}

/// The scan and Mac a capture belongs to, fixed at the moment the shutter is pressed.
struct CaptureTarget: Equatable {
    let sessionId: String
    /// Identity (public key) of that Mac, or empty if it is not known yet.
    let studioKey: String
    let studioHost: String

    /// True when a Studio with this identity and address is the Mac the capture was taken for.
    /// The key decides whenever both are known: another Mac can later be given the same address.
    static func isSameStudio(itemKey: String, itemHost: String, key: String, host: String) -> Bool {
        if !itemKey.isEmpty && !key.isEmpty { return itemKey == key }
        return !itemHost.isEmpty && itemHost == host
    }
}

/// A file to store with a new capture.
struct UploadAttachment {
    let field: String
    let filename: String
    let mimeType: String
    let data: Data
}

/// Saves captures to disk first, then sends them to Studio in order, retrying until each one is confirmed.
/// A capture's files are deleted only after Studio answers with the stored frame, or the user deletes them.
final class UploadQueue: ObservableObject {
    enum Destination {
        case send(URLRequest)
        /// Not possible right now (for example, not connected). The capture stays queued.
        case hold(String?)
        /// Studio is connected, but this capture was taken for another Mac. Only the user may redirect it.
        case wrongStudio
    }

    @Published private(set) var items: [PendingUpload] = []
    @Published private(set) var isSending = false
    @Published private(set) var holdReason: String?
    /// Captures taken for a different Mac than the connected one.
    @Published private(set) var wrongStudioIds: Set<String> = []
    /// Queued captures currently backing off / retrying after at least one transient failure.
    @Published private(set) var retryingCount = 0
    /// Oldest queued captures dropped to stay within the queue count or disk-byte cap.
    @Published private(set) var droppedCount = 0
    /// Total bytes stored across queued captures on disk.
    @Published private(set) var totalDiskBytes: Int64 = 0

    var waitingCount: Int { items.count }
    /// Thread-safe count of queued captures (safe to read from camera capture queues for backpressure).
    var safePendingCount: Int {
        countLock.lock()
        defer { countLock.unlock() }
        return _safePendingCount
    }
    var blockedItems: [PendingUpload] { items.filter { $0.blockedReason != nil } }

    /// Strict default queue caps so offline scanning can never exhaust device storage or RAM.
    static let defaultMaxQueuedCount = 120
    static let defaultMaxDiskBytes: Int64 = 512 * 1024 * 1024

    /// Builds the request (URL + auth) for a capture. Called on the queue's own thread.
    var destination: ((PendingUpload) -> Destination)?
    /// Called on the main thread when Studio says this iPhone is not signed in.
    var onSignInNeeded: (() -> Void)?
    /// Called on the main thread after Studio confirmed a capture.
    var onUploaded: ((PendingUpload) -> Void)?

    private struct Attempt {
        var failures = 0
        var serverErrors = 0
        var signInErrors = 0
        var notBefore = Date.distantPast
    }

    private static let manifestName = "upload.json"
    static let defaultMaxConcurrent = 2
    static let sweepMaxConcurrent = 6
    private static let maxServerErrors = 8
    private var maxConcurrentLimit = defaultMaxConcurrent
    private let countLock = NSLock()
    private var _safePendingCount = 0
    private static let maxSignInErrors = 3

    private let directory: URL
    private let urlSession: URLSession
    private let maxQueuedCount: Int
    private let maxDiskBytes: Int64
    private let work = DispatchQueue(label: "org.orbitscan.ios.uploads", qos: .userInitiated)

    // Everything below is used only on `work`.
    private var pending: [PendingUpload] = []
    private var attempts: [String: Attempt] = [:]
    private var inFlight: [String: URLSessionTask] = [:]
    private var restarting: Set<String> = []
    private var droppedTotal = 0
    private var wakeUp: DispatchWorkItem?

    init(
        directory: URL,
        urlSession: URLSession,
        maxQueuedCount: Int = UploadQueue.defaultMaxQueuedCount,
        maxDiskBytes: Int64 = UploadQueue.defaultMaxDiskBytes
    ) {
        self.directory = directory
        self.urlSession = urlSession
        self.maxQueuedCount = max(1, maxQueuedCount)
        self.maxDiskBytes = max(1, maxDiskBytes)
        work.sync {
            self.loadFromDisk()
            self.enforceBounds(preservingId: nil)
        }
        items = pending
        droppedCount = droppedTotal
        totalDiskBytes = pending.reduce(0) { $0 + ($1.byteSize ?? 0) }
    }

    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PendingUploads", isDirectory: true)
    }

    // MARK: - Public API

    /// Save a capture to disk, then send it. `completion` runs on the main thread; an error means it was NOT saved.
    func add(
        kind: PendingUpload.Kind,
        shotId: String,
        target: CaptureTarget,
        fields: [String: String],
        attachments: [UploadAttachment],
        completion: @escaping (Error?) -> Void
    ) {
        work.async {
            let files = attachments.enumerated().map { index, item in
                PendingUpload.File(
                    field: item.field,
                    filename: item.filename,
                    mimeType: item.mimeType,
                    storedName: "file_\(index)"
                )
            }
            let attachmentBytes = attachments.reduce(Int64(0)) { $0 + Int64($1.data.count) }
            let item = PendingUpload(
                id: UUID().uuidString.lowercased(),
                kind: kind,
                shotId: shotId,
                sessionId: target.sessionId,
                studioKey: target.studioKey,
                studioHost: target.studioHost,
                fields: fields,
                files: files,
                createdAt: Date(),
                byteSize: attachmentBytes,
                blockedReason: nil
            )
            do {
                try self.writeToDisk(item, attachments: attachments)
                self.pending.append(item)
                self.enforceBounds(preservingId: item.id)
                self.publish()
                self.sendNext()
                DispatchQueue.main.async { completion(nil) }
            } catch {
                DispatchQueue.main.async { completion(error) }
            }
        }
    }

    /// Try again now, ignoring any waiting time. Call when the connection comes back.
    /// `restart` also resends uploads that were running on a connection that has since dropped.
    func resume(restart: Bool = false) {
        work.async {
            for id in self.attempts.keys {
                self.attempts[id]?.notBefore = .distantPast
            }
            if restart {
                // Safe: Studio recognises the capture's ID if the first attempt did get through.
                for (id, task) in self.inFlight {
                    self.restarting.insert(id)
                    task.cancel()
                }
            }
            self.sendNext()
        }
    }

    /// Retry captures that cannot be sent as they are, optionally moving them to another scan.
    func retry(ids: Set<String>, target: CaptureTarget? = nil) {
        work.async {
            for index in self.pending.indices where ids.contains(self.pending[index].id) {
                var item = self.pending[index]
                item.blockedReason = nil
                if let target {
                    item.sessionId = target.sessionId
                    item.studioKey = target.studioKey
                    item.studioHost = target.studioHost
                }
                self.pending[index] = item
                self.attempts[item.id] = nil
                try? self.writeManifest(item)
            }
            self.publish()
            self.sendNext()
        }
    }

    /// Permanently delete a capture from this iPhone. Only ever called after the user confirms.
    func delete(ids: Set<String>) {
        work.async {
            for id in ids {
                self.inFlight[id]?.cancel()
                self.remove(id)
            }
            self.publish()
            self.sendNext()
        }
    }

    /// Cancel and clean up queued/in-flight captures (all, or only those belonging to `sessionId`).
    func cancelPending(forSession sessionId: String? = nil) {
        work.async {
            let matchingIds = self.pending
                .filter { sessionId == nil || $0.sessionId == sessionId }
                .map(\.id)
            for id in matchingIds {
                self.inFlight[id]?.cancel()
                self.remove(id)
            }
            self.publish()
            self.sendNext()
        }
    }

    /// Dismiss the dropped-items notice after the user has seen it.
    func clearDroppedCount() {
        work.async {
            self.droppedTotal = 0
            self.publish()
        }
    }

    /// Adjusts bounded concurrent uploads (clamped `1...sweepMaxConcurrent`), e.g. 6 during continuous sweep.
    func setMaxConcurrent(_ limit: Int) {
        let clamped = max(1, min(Self.sweepMaxConcurrent, limit))
        work.async {
            guard self.maxConcurrentLimit != clamped else { return }
            self.maxConcurrentLimit = clamped
            self.sendNext()
        }
    }

    /// Current effective concurrent upload ceiling.
    var currentMaxConcurrent: Int {
        work.sync { maxConcurrentLimit }
    }

    // MARK: - Sending (on `work`)

    private func sendNext() {
        wakeUp?.cancel()
        wakeUp = nil
        var hold: String?
        var wrongStudio: Set<String> = []
        var nextTry: Date?

        for item in pending {
            guard item.blockedReason == nil, inFlight[item.id] == nil else { continue }
            let next = destination?(item) ?? .hold(nil)
            if case .wrongStudio = next {
                wrongStudio.insert(item.id)
                continue
            }
            guard inFlight.count < maxConcurrentLimit else { continue }
            let notBefore = attempts[item.id]?.notBefore ?? .distantPast
            if notBefore > Date() {
                nextTry = min(nextTry ?? notBefore, notBefore)
                continue
            }
            switch next {
            case .wrongStudio:
                break
            case .hold(let reason):
                hold = hold ?? reason
            case .send(let request):
                start(item, request: request)
            }
        }

        if let nextTry {
            let wake = DispatchWorkItem { [weak self] in self?.sendNext() }
            wakeUp = wake
            work.asyncAfter(deadline: .now() + max(0.05, nextTry.timeIntervalSinceNow), execute: wake)
        }
        let sending = !inFlight.isEmpty
        DispatchQueue.main.async {
            if self.isSending != sending { self.isSending = sending }
            if self.holdReason != hold { self.holdReason = hold }
            if self.wrongStudioIds != wrongStudio { self.wrongStudioIds = wrongStudio }
        }
    }

    private func start(_ item: PendingUpload, request baseRequest: URLRequest) {
        let boundary = "OrbitScan-\(UUID().uuidString)"
        let bodyURL = FileManager.default.temporaryDirectory.appendingPathComponent("orbitscan-upload-body-\(UUID().uuidString)")
        do {
            try writeBody(for: item, boundary: boundary, to: bodyURL)
        } catch {
            try? FileManager.default.removeItem(at: bodyURL)
            failed(item, reason: "Could not read the saved photo", permanent: false, isServerError: false)
            return
        }

        var request = baseRequest
        request.httpMethod = "POST"
        request.timeoutInterval = max(30, urlSession.configuration.timeoutIntervalForRequest)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let task = urlSession.uploadTask(with: request, fromFile: bodyURL) { [weak self] data, response, error in
            try? FileManager.default.removeItem(at: bodyURL)
            guard let self else { return }
            self.work.async {
                self.inFlight[item.id] = nil
                self.finish(item, data: data, response: response as? HTTPURLResponse, error: error)
                self.sendNext()
            }
        }
        inFlight[item.id] = task
        task.resume()
    }

    private func finish(_ item: PendingUpload, data: Data?, response: HTTPURLResponse?, error: Error?) {
        let wasRestarted = restarting.remove(item.id) != nil
        guard pending.contains(where: { $0.id == item.id }) else {
            attempts[item.id] = nil
            return
        }
        if let error {
            // Cancelled on purpose after a reconnect: send again straight away.
            if wasRestarted, (error as? URLError)?.code == .cancelled { return }
            failed(item, reason: error.localizedDescription, permanent: false, isServerError: false)
            return
        }
        let status = response?.statusCode ?? 0
        let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        switch status {
        case 200 where json?["id"] is String:
            remove(item.id)
            publish()
            DispatchQueue.main.async { self.onUploaded?(item) }
        case 401, 403:
            // Sign in again first; if Studio still refuses, say so instead of retrying forever.
            attempts[item.id, default: Attempt()].signInErrors += 1
            let giveUp = attempts[item.id]?.signInErrors ?? 0 >= Self.maxSignInErrors
            failed(item, reason: "Studio refused the sign-in. Check the API token.", permanent: giveUp, isServerError: false)
            if !giveUp { DispatchQueue.main.async { self.onSignInNeeded?() } }
        case 404:
            failed(item, reason: "This scan no longer exists in Studio", permanent: true, isServerError: false)
        case 400, 413, 415, 422:
            let detail = json?["detail"] as? String
            failed(item, reason: detail ?? "Studio could not accept this photo (\(status))", permanent: true, isServerError: false)
        default:
            failed(item, reason: "Studio had a problem (\(status))", permanent: false, isServerError: status >= 500)
        }
    }

    private func failed(_ item: PendingUpload, reason: String, permanent: Bool, isServerError: Bool) {
        var attempt = attempts[item.id] ?? Attempt()
        attempt.failures += 1
        attempt.serverErrors += isServerError ? 1 : 0
        attempt.notBefore = Date().addingTimeInterval(min(15, pow(2, Double(attempt.failures - 1))))
        attempts[item.id] = attempt

        guard permanent || attempt.serverErrors >= Self.maxServerErrors,
              let index = pending.firstIndex(where: { $0.id == item.id }) else {
            publish()
            return
        }
        pending[index].blockedReason = reason
        try? writeManifest(pending[index])
        publish()
    }

    private func publish() {
        let snapshot = pending
        countLock.lock()
        _safePendingCount = snapshot.count
        countLock.unlock()
        let retrying = pending.reduce(0) { count, item in
            guard item.blockedReason == nil, (attempts[item.id]?.failures ?? 0) > 0 else { return count }
            return count + 1
        }
        let dropped = droppedTotal
        let bytes = pending.reduce(Int64(0)) { $0 + itemByteSize($1) }
        DispatchQueue.main.async {
            self.items = snapshot
            if self.retryingCount != retrying { self.retryingCount = retrying }
            if self.droppedCount != dropped { self.droppedCount = dropped }
            if self.totalDiskBytes != bytes { self.totalDiskBytes = bytes }
        }
    }

    /// Enforce strict count and byte bounds by evicting oldest queued items (FIFO) and counting every drop.
    private func enforceBounds(preservingId: String?) {
        var total = pending.reduce(Int64(0)) { $0 + itemByteSize($1) }
        while pending.count > maxQueuedCount || total > maxDiskBytes {
            // Prefer evicting the oldest non-in-flight capture, and always evict older items before the newly added item.
            let candidate =
                pending.first(where: { $0.id != preservingId && inFlight[$0.id] == nil })
                ?? pending.first(where: { $0.id != preservingId })
                ?? pending.first(where: { inFlight[$0.id] == nil })
                ?? pending.first
            guard let victim = candidate else { break }
            let victimBytes = itemByteSize(victim)
            inFlight[victim.id]?.cancel()
            remove(victim.id)
            droppedTotal += 1
            total = max(0, total - victimBytes)
            // If even a single preserved item exceeds maxDiskBytes, we already evicted everything else.
            if pending.count <= 1 && victim.id == preservingId { break }
        }
    }

    private func itemByteSize(_ item: PendingUpload) -> Int64 {
        if let stored = item.byteSize, stored >= 0 { return stored }
        let base = folder(item.id)
        var sum: Int64 = 0
        for file in item.files {
            let fileURL = base.appendingPathComponent(file.storedName)
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                sum += Int64(max(0, size))
            }
        }
        return sum
    }

    // MARK: - Disk (on `work`)

    private func folder(_ id: String) -> URL {
        directory.appendingPathComponent(id, isDirectory: true)
    }

    private func loadFromDisk() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var folderURL = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folderURL.setResourceValues(values)

        let decoder = JSONDecoder()
        let folders = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in folders {
            if url.lastPathComponent.hasPrefix("partial-") {
                // The app closed while this was being written, so the capture was never reported as saved.
                try? fm.removeItem(at: url)
            } else if let data = try? Data(contentsOf: url.appendingPathComponent(Self.manifestName)),
                      var item = try? decoder.decode(PendingUpload.self, from: data) {
                if item.byteSize == nil {
                    item.byteSize = itemByteSize(item)
                }
                pending.append(item)
            }
        }
        pending.sort { $0.createdAt < $1.createdAt }
        sweepStaleTemporaryBodies()
    }

    /// Clean up leftover multipart scratch files (`orbitscan-upload-body-*`) from an earlier crash or forced exit.
    private func sweepStaleTemporaryBodies() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        guard let entries = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for file in entries where file.lastPathComponent.hasPrefix("orbitscan-upload-body-") {
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                try? fm.removeItem(at: file)
            }
        }
    }

    private func writeToDisk(_ item: PendingUpload, attachments: [UploadAttachment]) throws {
        let fm = FileManager.default
        let partial = directory.appendingPathComponent("partial-\(item.id)", isDirectory: true)
        do {
            try fm.createDirectory(at: partial, withIntermediateDirectories: true)
            for (file, attachment) in zip(item.files, attachments) {
                try attachment.data.write(to: partial.appendingPathComponent(file.storedName))
            }
            try JSONEncoder().encode(item).write(to: partial.appendingPathComponent(Self.manifestName))
            // The rename makes the capture appear complete or not at all.
            try fm.moveItem(at: partial, to: folder(item.id))
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
    }

    private func writeManifest(_ item: PendingUpload) throws {
        let url = folder(item.id).appendingPathComponent(Self.manifestName)
        try JSONEncoder().encode(item).write(to: url, options: .atomic)
    }

    private func remove(_ id: String) {
        try? FileManager.default.removeItem(at: folder(id))
        pending.removeAll { $0.id == id }
        attempts[id] = nil
    }

    private func writeBody(for item: PendingUpload, boundary: String, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        func write(_ text: String) throws { try handle.write(contentsOf: Data(text.utf8)) }

        for (name, value) in item.fields.merging(["upload_id": item.id], uniquingKeysWith: { _, new in new }) {
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        for file in item.files {
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(file.field)\"; filename=\"\(file.filename)\"\r\n")
            try write("Content-Type: \(file.mimeType)\r\n\r\n")
            let stored = folder(item.id).appendingPathComponent(file.storedName)
            try handle.write(contentsOf: Data(contentsOf: stored, options: .mappedIfSafe))
            try write("\r\n")
        }
        try write("--\(boundary)--\r\n")
    }
}
