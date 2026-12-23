// SPDX-License-Identifier: MPL-2.0
import Combine
import Foundation
import ImageIO
import SwiftUI
import UIKit

/// What the app knows about the projects in Studio, and everything it can ask Studio to do with them.
@MainActor
final class StudioStore: ObservableObject {
    @Published private(set) var projects: [ProjectSummary] = []
    @Published private(set) var projectsLoaded = false
    /// The project that is open in Studio and here. There is always one at most.
    @Published private(set) var project: ProjectDetail?
    @Published private(set) var cadSetup: CadSetup?
    private var localModels = JSON(nil)
    @Published private(set) var cadJob: CadJob?
    @Published private(set) var printers: [Printer] = []
    @Published private(set) var printerId: String?
    /// Slicers installed on the computer Studio runs on.
    @Published private(set) var studioSlicers: [String] = []
    @Published private(set) var extensions: [StudioExtension] = []
    @Published private(set) var pipelines: [Pipeline] = []
    @Published private(set) var pipelinesLoaded = false
    @Published private var allRuns: [PipelineRun] = []
    /// When this phone first saw each running pipeline in the state it is in.
    private var lastNews: [String: (updated: String, at: Date)] = [:]
    /// What is being done right now, so its button can show it and cannot be pressed twice.
    @Published private(set) var busy: Set<Action> = []
    @Published var problem: String?
    /// Calm guidance shown in CadView when Studio blocks paired-phone CAD execution (`allow_cad_exec` off by default).
    @Published var cadCapabilityNotice: String?
    /// Blurry photos are worth knowing about while still standing at the part.
    @Published private(set) var lastPhotoNote: PhotoNote?
    /// Live turntable auto-scan state (active running or waiting for manual arm adjustment).
    @Published private(set) var autoScan: AutoScanState?

    enum Action: Hashable { case open, create, rename, delete, build, rescale, cleanup, cad, share, printer, deletePhoto, pipeline, cadKey, autoScan, stopAutoScan }

    struct PhotoNote: Equatable {
        let id: String
        let isRejected: Bool
        /// Studio's own words for what is wrong with it.
        var reason: String?
    }

    let sync: OrbitSyncManager
    private var watchers: Set<AnyCancellable> = []
    private var refreshWork: Task<Void, Never>?
    /// About two million triangles. Showing more could make iOS close the app.
    private static let largestModel = 100 * 1024 * 1024
    private let pictures = NSCache<NSString, UIImage>()

    init(sync: OrbitSyncManager) {
        self.sync = sync
        pictures.totalCostLimit = 150 * 1024 * 1024
        sync.studioEvents.sink { [weak self] event in self?.studioSaid(event.type, event.message) }.store(in: &watchers)
        // Joined Studio, or another project: whatever was loaded before may be out of date.
        sync.$isConnected.removeDuplicates().filter { $0 }
            .sink { [weak self] _ in Task { await self?.refreshAll() } }.store(in: &watchers)
        sync.$needsProject.removeDuplicates().filter { $0 }
            .sink { [weak self] _ in
                self?.project = nil
                self?.cadJob = nil
                self?.cadCapabilityNotice = nil
                self?.autoScan = nil
                Task { await self?.loadProjects() }
            }.store(in: &watchers)
        sync.$wantsConnection.removeDuplicates().filter { !$0 }
            .sink { [weak self] _ in
                self?.autoScan = nil
                self?.cadCapabilityNotice = nil
            }.store(in: &watchers)
        Task { [weak self] in await self?.keepAsking() }
    }

    /// The name of the last open project, for taking photos while Studio is away.
    static let lastNameKey = "orbitscan.lastProjectName"

    // MARK: - Keeping up to date

    func refreshAll() async {
        await loadProject()
        await loadProjects()
        await loadCad()
        await loadPrinters()
        await loadRuns()
    }

    private func studioSaid(_ type: String, _ message: JSON) {
        switch type {
        case "frame_added":
            if let photo = StudioPhoto(message["frame"]) {
                lastPhotoNote = PhotoNote(
                    id: photo.id,
                    isRejected: photo.isRejected,
                    reason: photo.warnings.first
                )
            }
            refreshSoon()
        case "autoscan_update":
            applyAutoScanUpdate(AutoScanState(message["auto_scan"]))
        case "reconstruction_update", "reconstruction_complete", "metrology_updated", "session_updated", "autopilot_dispatched":
            refreshSoon()
        case "pipelines_triggered":
            Task { await loadRuns() }
        default: break
        }
    }

    /// Photos can arrive several times a second. Load once things have settled for a moment.
    /// During an active turntable auto-scan, debounce to 2.0s so heavy session JSON reloads don't contend with 48MP uploads.
    private func refreshSoon() {
        guard refreshWork == nil else { return }
        let delay: Duration = (autoScan?.isActive == true) ? .seconds(2) : .milliseconds(500)
        refreshWork = Task { [weak self] in
            try? await Task.sleep(for: delay)
            self?.refreshWork = nil
            await self?.loadProject()
        }
    }

    /// Ask again often while something is running, in case a message was missed. Otherwise now and then:
    /// Studio sends nothing when a project is deleted on the Mac.
    private func keepAsking() async {
        var round = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3))
            round += 1
            guard sync.isConnected, UIApplication.shared.applicationState == .active else { continue }
            if project?.build.status == .running || round % 7 == 0 { await loadProject() }
            if let job = cadJob, job.isActive || (job.status == .waitingForAgent && round % 7 == 0) { await loadCadJob(job.id) }
            // Studio also starts pipelines by itself, and does not always say so.
            if round % 7 == 0 || runs.contains(where: \.isActive) { await loadRuns() }
        }
    }

    func loadProjects() async {
        guard let data = try? await sync.request("GET", "/api/sessions") else { return }
        projects = JSON(data: data).array.compactMap(ProjectSummary.init)
        projectsLoaded = true
    }

    func loadProject() async {
        let id = sync.sessionId
        guard let path = Self.path(id) else { return }
        let data: Data
        do {
            data = try await sync.request("GET", path)
        } catch OrbitSyncManager.StudioError.refused(404, _) {
            // Deleted on the Mac. Ask what is open now.
            if id == sync.sessionId { sync.rejoin() }
            return
        } catch {
            return
        }
        guard let loaded = ProjectDetail(JSON(data: data)), id == sync.sessionId else { return }
        let switchedProject = project?.id != loaded.id
        if switchedProject {
            cadJob = nil
            autoScan = loaded.autoScan?.isActive == true ? loaded.autoScan : nil
        } else {
            let nextAutoScan = loaded.autoScan?.isActive == true ? loaded.autoScan : nil
            if autoScan != nextAutoScan { autoScan = nextAutoScan }
        }
        let finishedBuild = !switchedProject && project?.build.status == .running && loaded.build.status != .running
        if project != loaded { project = loaded }
        UserDefaults.standard.set(loaded.name, forKey: Self.lastNameKey)
        if finishedBuild {
            UINotificationFeedbackGenerator().notificationOccurred(loaded.build.status == .completed ? .success : .error)
            await loadProjects()
        }
    }

    // MARK: - Projects

    func create(name: String, matPreset: String) async -> Bool {
        await run(.create) {
            let data = try await self.sync.request("POST", "/api/projects/new", body: ["name": name, "mat_preset": matPreset])
            try await self.join(JSON(data: data))
        }
    }

    func open(_ id: String) async -> Bool {
        if project?.id == id { return true }
        return await run(.open) {
            guard let path = Self.path(id, under: "projects") else { return }
            let data = try await self.sync.request("POST", path + "/open")
            try await self.join(JSON(data: data))
        }
    }

    /// Show the project right away, and move the photo connection to it.
    private func join(_ reply: JSON) async throws {
        guard let id = reply["id"].string else { return }
        sync.projectChangedHere(id, name: reply["name"].string)
        project = nil
        cadJob = nil
        autoScan = nil
        await loadProject()
        await loadProjects()
        await loadCad()
    }

    func rename(_ id: String, to name: String) async {
        await run(.rename) {
            guard let path = Self.path(id) else { return }
            _ = try await self.sync.request("POST", path + "/settings", body: ["name": name])
            await self.loadProjects()
            if self.project?.id == id { await self.loadProject() }
        }
    }

    func delete(_ id: String) async {
        await run(.delete) {
            guard let path = Self.path(id) else { return }
            _ = try await self.sync.request("DELETE", path, timeout: 60)
            self.projects.removeAll { $0.id == id }
            if self.project?.id == id || self.sync.sessionId == id {
                self.project = nil
                self.autoScan = nil
                self.sync.rejoin()
            }
        }
    }

    // MARK: - Photos

    func deletePhoto(_ photo: StudioPhoto) async {
        await run(.deletePhoto) {
            guard let path = self.openPath, let id = OrbitSyncManager.encodedSessionPathSegment(photo.id) else { return }
            _ = try await self.sync.request("DELETE", "\(path)/frames/\(id)")
            await self.loadProject()
        }
    }

    /// Small pictures are kept in memory. Studio never changes one under the same address, except drawings of models.
    func picture(_ path: String, version: String = "") async -> UIImage? {
        let key = "\(path)#\(version)" as NSString
        if let known = pictures.object(forKey: key) { return known }
        guard let data = try? await sync.request("GET", path, timeout: 60),
              let image = await Task.detached(operation: { Self.decode(data) }).value else { return nil }
        pictures.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height) * 4)
        return image
    }

    /// A 48 MP photo would take 190 MB on screen. This keeps enough to judge sharpness, and reads it only once.
    private nonisolated static func decode(_ data: Data) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 3200,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    // MARK: - 3D model

    enum Detail: String, CaseIterable, Identifiable {
        case preview, medium, full, raw
        var id: String { rawValue }

        var title: String {
            switch self {
            case .preview: return "Quick look"
            case .medium: return "Balanced"
            case .full: return "High detail"
            case .raw: return "Everything"
            }
        }

        var explanation: String {
            switch self {
            case .preview: return "Fastest. Good for checking that the photos work."
            case .medium: return "Faster than high detail, and easier on the Mac."
            case .full: return "Best for most parts."
            case .raw: return "Very large and slow. Needs a lot of memory on the Mac."
            }
        }
    }

    func build(_ detail: Detail) async {
        await run(.build) {
            guard let path = self.openPath else { return }
            _ = try await self.sync.request("POST", path + "/reconstruct", body: ["detail": detail.rawValue], timeout: 60)
            await self.loadProject()
        }
    }

    func cancelBuild() async {
        await run(.build) {
            guard let path = self.openPath else { return }
            _ = try await self.sync.request("POST", path + "/reconstruct/cancel")
            await self.loadProject()
        }
    }

    /// Make one known dimension exact. `measured` is the same distance measured on the model, if the user picked one.
    func setSize(known: Double, axis: String, measured: Double?) async -> Bool {
        await run(.rescale) {
            guard let path = self.openPath else { return }
            var body: [String: Any] = ["known_dimension_mm": known, "axis": axis]
            if let measured { body["measured_mm"] = measured }
            _ = try await self.sync.request("POST", path + "/rescale", body: body, timeout: 120)
            await self.loadProject()
            await self.loadProjects()
        }
    }

    func cleanUp() async {
        await run(.cleanup) {
            guard let path = self.openPath else { return }
            _ = try await self.sync.request("POST", path + "/cad-cleanup", timeout: 300)
            await self.loadProject()
        }
    }

    /// Remove the cleaned version. The scan it was made from stays.
    func revertCleanUp() async {
        await run(.cleanup) {
            guard let path = self.openPath else { return }
            _ = try await self.sync.request("DELETE", path + "/cad-cleanup", timeout: 60)
            await self.loadProject()
        }
    }

    // MARK: - CAD

    func loadCad() async {
        let id = sync.sessionId
        guard let scan = OrbitSyncManager.encodedSessionPathSegment(id),
              let data = try? await sync.request("GET", "/api/cad-agent/status?scan_id=\(scan)"), id == sync.sessionId else { return }
        let status = JSON(data: data)
        showCadSetup(status)
        let latest = status["recent_jobs"].array.compactMap(CadJob.init).first { $0.scanId == id }
        if cadJob != latest { cadJob = latest }
    }

    private func showCadSetup(_ status: JSON) {
        let setup = CadSetup(status, local: localModels)
        if cadSetup != setup { cadSetup = setup }
    }

    /// Which models are on the Mac. Studio has to ask each AI there, so only the CAD screen does this.
    func loadLocalModels() async {
        guard let data = try? await sync.request("GET", "/api/cad-agent/local-models") else { return }
        localModels = JSON(data: data)
        await loadCad()
    }

    /// Give Studio the key for an AI. Studio keeps one at a time, and is set to that AI from then on.
    func saveKey(_ key: String, for plan: CadPlan) async -> Bool {
        await run(.cadKey) {
            guard let provider = plan.provider else { return }
            var body: [String: Any] = ["ai_provider": provider.id, "model": plan.model, "api_key": key]
            if let cadApp = plan.cadApp { body["cad_adapter"] = cadApp.id }
            self.showCadSetup(JSON(data: try await self.sync.request("POST", "/api/cad-agent/config", body: body)))
        }
    }

    private func loadCadJob(_ id: String) async {
        guard let segment = OrbitSyncManager.encodedSessionPathSegment(id),
              let data = try? await sync.request("GET", "/api/cad-agent/jobs/\(segment)"),
              let job = CadJob(JSON(data: data)), job.scanId == sync.sessionId else { return }
        let finished = cadJob?.isActive == true && !job.isActive
        if cadJob != job { cadJob = job }
        if finished {
            UINotificationFeedbackGenerator().notificationOccurred(job.status == .completed ? .success : .warning)
            await loadProject()
            await loadProjects()
        }
    }

    /// Photos go along only when the user asked for it for this rebuild.
    func startCad(
        _ plan: CadPlan,
        material: String,
        notes: String,
        includeScanPhotos: Bool = false,
        scanPhotoCount: Int = 8,
        cadContext: CadContext? = nil,
        maxAttempts: Int? = nil
    ) async -> Bool {
        await run(.cad) {
            guard let project = self.project else { return }
            var body: [String: Any] = [
                "scan_id": project.id, "material": material, "part_name": project.name,
                "scale_confirmed": project.model?.hasRealSize ?? false,
                "include_scan_photos": includeScanPhotos,
            ]
            if includeScanPhotos { body["scan_photo_count"] = scanPhotoCount }
            if !notes.isEmpty { body["notes"] = notes }
            if let contextPayload = cadContext?.requestPayload() {
                body["cad_context"] = contextPayload
            }
            if let maxAttempts { body["max_attempts"] = maxAttempts }
            // For this rebuild only. Studio's own setup, and the key in it, stay as they are.
            if let provider = plan.provider {
                body["ai_provider"] = provider.id
                body["model"] = plan.model
            }
            if let cadApp = plan.cadApp { body["cad_adapter"] = cadApp.id }
            let data = try await self.sync.request("POST", "/api/cad-agent/run", body: body, timeout: 60)
            self.cadCapabilityNotice = nil
            self.cadJob = CadJob(JSON(data: data)["job"]) ?? self.cadJob
        }
    }

    func cancelCad() async { await cadRequest("cancel", body: nil) }
    func replyToCad(_ message: String) async -> Bool { await cadRequest("reply", body: ["message": message]) }

    func changeCad(
        _ text: String,
        cadContext: CadContext? = nil,
        includeScanPhotos: Bool = false,
        scanPhotoCount: Int = 8,
        maxAttempts: Int? = nil
    ) async -> Bool {
        var body: [String: Any] = [
            "instructions": text,
            "include_scan_photos": includeScanPhotos,
        ]
        if includeScanPhotos { body["scan_photo_count"] = scanPhotoCount }
        if let contextPayload = cadContext?.requestPayload() {
            body["cad_context"] = contextPayload
        }
        if let maxAttempts { body["max_attempts"] = maxAttempts }
        return await cadRequest("request-changes", body: body)
    }

    @discardableResult
    private func cadRequest(_ what: String, body: [String: Any]?) async -> Bool {
        await run(.cad) {
            guard let id = self.cadJob.flatMap({ OrbitSyncManager.encodedSessionPathSegment($0.id) }) else { return }
            let data = try await self.sync.request("POST", "/api/cad-agent/jobs/\(id)/\(what)", body: body, timeout: 60)
            if what != "cancel" { self.cadCapabilityNotice = nil }
            if let job = CadJob(JSON(data: data)["job"]) { self.cadJob = job }
        }
    }

    // MARK: - Pipelines

    /// Runs of the open project, newest first.
    var runs: [PipelineRun] { allRuns.filter { $0.projectId == project?.id } }

    func pipeline(_ id: String) -> Pipeline? {
        // A ready-made one gets an id of its own once Studio has saved it.
        pipelines.first { $0.id == id } ?? pipelines.first { Pipeline.readyMadeId($0.name) == id }
    }

    func loadPipelines() async {
        guard let reply = try? await sync.request("GET", "/api/extensions") else { return }
        let found = JSON(data: reply)["extensions"].array.compactMap(StudioExtension.init)
        if extensions != found { extensions = found }
        await loadRuns()
    }

    private func loadRuns() async {
        let id = sync.sessionId
        guard let segment = OrbitSyncManager.encodedSessionPathSegment(id),
              let data = try? await sync.request("GET", "/api/pipelines?session_id=\(segment)"), id == sync.sessionId else { return }
        let reply = JSON(data: data)
        let saved = reply["pipelines"].array.compactMap(Pipeline.init)
        let all = saved + ReadyMadePipelines.offered(saved: saved, extensions: extensions)
        if pipelines != all { pipelines = all }
        // Pipelines that need an extension can only be judged once those are known.
        pipelinesLoaded = true
        show(reply["runs"].array.compactMap { PipelineRun($0) })
    }

    func loadRun(_ id: String) async {
        guard let segment = OrbitSyncManager.encodedSessionPathSegment(id),
              let data = try? await sync.request("GET", "/api/pipelines/runs/\(segment)"),
              let run = PipelineRun(JSON(data: data)) else { return }
        show(allRuns.contains { $0.id == id } ? allRuns.map { $0.id == id ? run : $0 } : [run] + allRuns)
    }

    private func show(_ fresh: [PipelineRun]) {
        let now = Date()
        let runs = fresh.map { run -> PipelineRun in
            guard run.isActive, let news = lastNews[run.id], news.updated == run.updated else { return run }
            return now.timeIntervalSince(news.at) > PipelineRun.longestSilence ? run.cutOff : run
        }
        for run in fresh where lastNews[run.id]?.updated != run.updated { lastNews[run.id] = (run.updated, now) }
        guard runs != allRuns else { return }
        let wasActive = Set(allRuns.filter(\.isActive).map(\.id))
        let stopped = runs.first { wasActive.contains($0.id) && !$0.isActive }
        allRuns = runs
        if let stopped {
            UINotificationFeedbackGenerator().notificationOccurred(stopped.status == .completed ? .success : .warning)
        }
    }

    /// Start a pipeline on the open project. Returns the run to follow.
    func start(_ pipeline: Pipeline, changes: Pipeline.Changes) async -> String? {
        var started: String?
        await run(.pipeline) {
            guard let project = self.project else { return }
            var id = pipeline.savedId
            if id == nil, let body = ReadyMadePipelines.body(named: pipeline.name) {
                let saved = try await self.sync.request("POST", "/api/pipelines", body: body)
                id = JSON(data: saved)["pipeline"]["id"].string
            }
            guard let segment = id.flatMap(OrbitSyncManager.encodedSessionPathSegment) else { return }
            // Without `wait`, Studio would answer only when every step is done.
            let body: [String: Any] = [
                "session_id": project.id, "wait": false,
                "fields_by_step": pipeline.fieldsByStep(changes, extensions: self.extensions),
            ]
            let reply = try await self.sync.request("POST", "/api/pipelines/\(segment)/run", body: body, timeout: 60)
            guard let run = PipelineRun(JSON(data: reply)) else { return }
            self.show([run] + self.allRuns.filter { $0.id != run.id })
            started = run.id
        }
        await loadRuns()
        return started
    }

    enum Decision: String { case approve, reject }

    /// Answer a paused step, so the run goes on.
    func answer(_ run: PipelineRun, _ decision: Decision?, message: String) async -> Bool {
        let done = await self.run(.pipeline) {
            guard let segment = OrbitSyncManager.encodedSessionPathSegment(run.id) else { return }
            var body: [String: Any] = ["wait": false, "reply_message": message.isEmpty ? decision?.rawValue ?? "" : message]
            if let decision { body["decision"] = decision.rawValue }
            _ = try await self.sync.request("POST", "/api/pipelines/runs/\(segment)/resume", body: body, timeout: 60)
            // Studio answers before it goes on. Wait for that, or the same question would show again.
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(400))
                await self.loadRun(run.id)
                let current = self.allRuns.first { $0.id == run.id }
                if current?.status != .needsAnswer || current?.updated != run.updated { break }
            }
        }
        // Somebody may have answered on the Mac in the meantime.
        if !done { await loadRun(run.id) }
        return done
    }

    // MARK: - Printing and sharing

    func loadPrinters() async {
        if let data = try? await sync.request("GET", "/api/printers") {
            let reply = JSON(data: data)
            printers = reply["printers"].array.compactMap(Printer.init)
            printerId = reply["default_printer_id"].string
        }
        if let data = try? await sync.request("GET", "/api/printers/slicers") {
            studioSlicers = JSON(data: data)["slicers"].array.filter { $0["installed"].bool }.compactMap { $0["name"].string }
        }
    }

    func choosePrinter(_ id: String) async {
        await run(.printer) {
            _ = try await self.sync.request("POST", "/api/printers/default", body: ["printer_id": id])
            self.printerId = id
            await self.loadProject()
        }
    }

    /// Without a version, Studio opens the one it thinks is best.
    func openInSlicerOnMac(version: ModelFile.Kind? = nil) async -> Bool {
        await run(.share) {
            guard let path = self.openPath else { return }
            let reply = JSON(data: try await self.sync.request("POST", path + "/open-in-slicer", body: version.map { ["version": $0.rawValue] }, timeout: 60))
            guard reply["launched"].bool else {
                throw OrbitSyncManager.StudioError.refused(0, reply["message"].string ?? "The slicer did not open on your Mac.")
            }
            // An older Studio does not know about versions and opens the best one.
            if let version, let opened = ModelFile.Kind(source: reply["source"].string), opened != version {
                throw OrbitSyncManager.StudioError.refused(0, "Studio opened another version of this model in the slicer. Update Studio on your Mac to choose the version, or use Share for Printing.")
            }
        }
    }

    /// Fetch up to `maxBytes` of an artifact as safe plain text using `?inline=1` without keeping the file.
    func previewText(_ path: String, maxBytes: Int = 512 * 1024) async throws -> (text: String, truncated: Bool, totalBytes: Int) {
        let file = try await sync.download(PreviewableFile.inlinePreviewPath(for: path))
        defer { try? FileManager.default.removeItem(at: file) }
        let totalBytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let chunk = try handle.read(upToCount: maxBytes) ?? Data()
        let truncated = totalBytes > maxBytes
        let decoded = String(data: chunk, encoding: .utf8) ?? String(decoding: chunk, as: UTF8.self)
        return (decoded, truncated, max(totalBytes, chunk.count))
    }

    /// Download a file to a temporary preview URL without presenting the share sheet or locking `.share`.
    func downloadForPreview(_ path: String, name: String) async throws -> URL {
        let downloaded = try await sync.download(PreviewableFile.inlinePreviewPath(for: path))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(PreviewableFile.safeName(name))
        do {
            try FileManager.default.moveItem(at: downloaded, to: target)
        } catch {
            try? FileManager.default.removeItem(at: downloaded)
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return target
    }

    /// Download a file under a name that makes sense outside the app.
    func fileToShare(_ path: String, name: String) async -> URL? {
        var result: URL?
        await run(.share) {
            let downloaded = try await self.sync.download(path)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Share-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(name)
            try FileManager.default.moveItem(at: downloaded, to: target)
            result = target
        }
        return result
    }

    func mesh(_ path: String) async throws -> STLMesh {
        let file = try await sync.download(path)
        defer { try? FileManager.default.removeItem(at: file) }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= Self.largestModel else {
            throw OrbitSyncManager.StudioError.refused(0, "This model is too large to show on a phone. You can still share it, or build it again with less detail.")
        }
        return try await Task.detached(priority: .userInitiated) {
            try STLMesh(data: Data(contentsOf: file, options: .mappedIfSafe))
        }.value
    }

    // MARK: - Auto-Scan (Manual Arm & Turntable)

    private func applyAutoScanUpdate(_ state: AutoScanState?) {
        guard let state else {
            if autoScan != nil { autoScan = nil }
            return
        }
        if state.isActive {
            if autoScan != state { autoScan = state }
            return
        }
        if autoScan != nil { autoScan = nil }
        if state.status == .failed || state.status == .stopFailed {
            problem = state.message ?? "The turntable scan stopped with an error."
        }
        if state.status == .completed {
            refreshSoon()
        }
    }

    @discardableResult
    func nextAutoScanRing() async -> Bool {
        await run(.autoScan) {
            guard let path = self.activeSessionPath else {
                throw OrbitSyncManager.StudioError.refused(0, "No active project is open in Studio.")
            }
            let data = try await self.sync.request("POST", path + "/auto-scan/next-ring", timeout: 30)
            let reply = JSON(data: data)
            if let state = AutoScanState(reply["auto_scan"]) ?? AutoScanState(reply) {
                self.applyAutoScanUpdate(state)
            }
        }
    }

    @discardableResult
    func finishAutoScan(autoReconstruct: Bool? = nil) async -> Bool {
        await run(.autoScan) {
            guard let path = self.activeSessionPath else {
                throw OrbitSyncManager.StudioError.refused(0, "No active project is open in Studio.")
            }
            let body: [String: Any]? = autoReconstruct.map { ["auto_reconstruct": $0] }
            let data = try await self.sync.request("POST", path + "/auto-scan/finish", body: body, timeout: 30)
            let reply = JSON(data: data)
            if let state = AutoScanState(reply["auto_scan"]) ?? AutoScanState(reply) {
                self.applyAutoScanUpdate(state)
            } else {
                self.autoScan = nil
            }
            await self.loadProject()
        }
    }

    @discardableResult
    func stopAutoScan() async -> Bool {
        await run(.stopAutoScan) {
            guard let path = self.activeSessionPath else {
                throw OrbitSyncManager.StudioError.refused(0, "No active project is open in Studio.")
            }
            let data = try await self.sync.request("POST", path + "/auto-scan/stop", timeout: 30)
            let reply = JSON(data: data)
            if let state = AutoScanState(reply["auto_scan"]) ?? AutoScanState(reply) {
                self.applyAutoScanUpdate(state)
            } else {
                self.autoScan = nil
            }
        }
    }

    // MARK: - Helpers

    private var openPath: String? { project.flatMap { Self.path($0.id) } }
    private var activeSessionPath: String? { openPath ?? Self.path(sync.sessionId) }

    private static func path(_ id: String, under kind: String = "sessions") -> String? {
        OrbitSyncManager.encodedSessionPathSegment(id).map { "/api/\(kind)/\($0)" }
    }

    /// Run one thing at a time per kind, and say so when it fails. True when it worked.
    @discardableResult
    private func run(_ action: Action, _ work: @escaping () async throws -> Void) async -> Bool {
        guard !busy.contains(action) else { return false }
        busy.insert(action)
        defer { busy.remove(action) }
        do {
            try await work()
            return true
        } catch is CancellationError {
            return false
        } catch let OrbitSyncManager.StudioError.refused(status, detail)
            where action == .cad && CadErrorGuidance.isCadExecutionDisabled(status: status, detail: detail) {
            cadCapabilityNotice = CadErrorGuidance.cadExecDisabledMessage
            return false
        } catch {
            problem = error.localizedDescription
            return false
        }
    }
}
