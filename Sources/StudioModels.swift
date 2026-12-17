// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Reads Studio's replies without ever failing on a missing, null or unexpected value.
struct JSON {
    let raw: Any?

    init(_ raw: Any?) { self.raw = raw is NSNull ? nil : raw }
    init(data: Data) { self.init(try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) }

    subscript(key: String) -> JSON { JSON((raw as? [String: Any])?[key]) }
    var exists: Bool { raw != nil }
    var array: [JSON] { (raw as? [Any])?.map(JSON.init) ?? [] }
    var double: Double? { (raw as? NSNumber)?.doubleValue }
    var int: Int? { (raw as? NSNumber)?.intValue }
    var bool: Bool { (raw as? NSNumber)?.boolValue ?? false }
    /// Nil for an empty text, so callers can use `??`.
    var string: String? {
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

/// Size of a part in millimetres.
struct PartSize: Equatable {
    let x, y, z: Double

    init?(_ json: JSON) {
        guard let x = json["x"].double, let y = json["y"].double, let z = json["z"].double else { return nil }
        (self.x, self.y, self.z) = (x, y, z)
    }

    var text: String { [x, y, z].map { String(format: "%.1f", $0) }.joined(separator: " × ") + " mm" }
}

/// One row of the project list.
struct ProjectSummary: Identifiable, Equatable {
    let id: String
    let name: String
    let photoCount: Int
    let hasModel: Bool
    let hasCAD: Bool
    let hasRealSize: Bool
    let thumbnailPath: String?
    let activity: String?
    let createdAt: Date?

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        name = json["name"].string ?? "Untitled project"
        photoCount = json["frame_count"].int ?? 0
        hasModel = json["has_model"].bool
        hasCAD = json["best_stl_filename"].string == "rebuilt_cad_mm.stl"
        hasRealSize = json["calibrated"].bool
        thumbnailPath = json["thumbnail_url"].string
        activity = json["activity"].string
        createdAt = json["created_at"].string.flatMap(StudioDate.parse)
    }

    var statusText: String {
        switch activity {
        case "building": return "Building the 3D model…"
        case "cad": return "Rebuilding as CAD…"
        case "scanning": return "Scanning…"
        default: break
        }
        if hasCAD { return "CAD model ready" }
        if hasModel { return hasRealSize ? "3D model ready" : "3D model needs its real size" }
        return photoCount == 0 ? "No photos yet" : "\(photoCount) photo\(photoCount == 1 ? "" : "s")"
    }
}

enum StudioDate {
    /// Studio writes local times without a time zone.
    static func parse(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.date(from: String(text.prefix(19)))
    }
}

/// A photo Studio has checked.
struct StudioPhoto: Identifiable, Equatable {
    let id: String
    let thumbnailPath: String?
    let imagePath: String?
    let isRejected: Bool
    let markerCount: Int
    let warnings: [String]

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        thumbnailPath = json["thumb_url"].string
        imagePath = json["image_url"].string
        let analysis = json["analysis"]
        isRejected = analysis["verdict"].string == "reject"
        markerCount = analysis["pose"]["detected_markers"].int ?? 0
        warnings = analysis["warnings"].array.compactMap(\.string)
    }
}

/// The job that turns photos into a 3D model.
struct BuildJob: Equatable {
    enum Status: Equatable { case idle, running, completed, failed, cancelled }

    let status: Status
    let stage: String?
    let progress: Double
    let secondsLeft: Double?
    let secondsSoFar: Double?
    let error: String?
    let hint: String?

    init(_ json: JSON) {
        switch json["status"].string {
        case "running": status = .running
        case "completed": status = .completed
        case "failed", "error": status = .failed
        case "cancelled": status = .cancelled
        default: status = .idle
        }
        stage = json["stage"].string
        progress = min(1, max(0, json["progress"].double ?? 0))
        secondsLeft = json["eta_seconds"].double
        secondsSoFar = json["elapsed_s"].double
        error = json["error"].string
        hint = json["recovery_hint"].string
    }

    var stageText: String {
        switch stage {
        case "staging": return "Preparing the photos"
        case "photogrammetry", "colmap": return "Working out the shape"
        case "metrology": return "Measuring and cleaning the model"
        default: return "Working"
        }
    }

    var timeText: String? {
        if let left = secondsLeft, left > 0 { return "About \(Self.duration(left)) left" }
        return secondsSoFar.map { "\(Self.duration($0)) so far" }
    }

    static func duration(_ seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded())
        return total < 60 ? "\(total) s" : "\(total / 60) min \(total % 60) s"
    }
}

/// The measured 3D model of a scan.
struct ScanModel: Equatable {
    let size: PartSize?
    let hasRealSize: Bool
    /// The measurement the user entered to give the model its size.
    let enteredSize: Double?
    let isWatertight: Bool
    let triangles: Int?
    let warning: String?
    let fits: Bool?
    let fitText: String?

    init?(_ json: JSON) {
        guard json["dimensions_mm"].exists else { return nil }
        size = PartSize(json["dimensions_mm"])
        // An imported mesh already has its own size. Studio treats it the same way before printing.
        hasRealSize = json["calibrated"].bool || json["calibration_method"].string == "imported_mesh_native_units"
        enteredSize = json["known_dimension_calibration"]["known_dimension_mm"].double
        isWatertight = json["is_watertight"].bool
        triangles = json["triangle_count"].int
        warning = json["calibration_warning"].string
        let fit = json["printer_fit"]
        fits = fit.exists ? fit["fits"].bool : nil
        fitText = fit["recommendation"].string
    }
}

/// A model file that can be looked at and shared.
struct ModelFile: Identifiable, Equatable {
    enum Kind: String { case scan, stitched, cleaned, cad }

    let kind: Kind
    let path: String
    var id: String { kind.rawValue }

    var title: String {
        switch kind {
        case .scan: return "Scan"
        case .stitched: return "Both sides"
        case .cleaned: return "Cleaned"
        case .cad: return "CAD"
        }
    }
}

/// Everything the app shows about the open project.
struct ProjectDetail: Equatable {
    let id: String
    let name: String
    let matPreset: String
    let photos: [StudioPhoto]
    let build: BuildJob
    let model: ScanModel?
    /// Coverage per camera height, 0 to 100. Studio can only measure it with the calibration mat.
    let coverage: (low: Double, middle: Double, high: Double)
    let files: [ModelFile]
    /// The file Studio would print: an accepted CAD model if there is one, otherwise the scan.
    let bestFile: ModelFile?
    let bestSize: PartSize?
    /// The CAD rebuild that fits the scan as it is now. Resizing or building again makes an earlier one useless.
    let acceptedCadJobId: String?
    /// Its editable file. It stays when a later attempt fails.
    let stepPath: String?
    /// Changes whenever a model file may have changed, so a stale one is never shown or shared.
    let modelVersion: String

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        name = json["name"].string ?? "Untitled project"
        matPreset = json["mat_preset"].string ?? "standard"
        photos = json["frames"].array.compactMap(StudioPhoto.init)
        build = BuildJob(json["reconstruction"])
        model = ScanModel(json["metrology"])
        let cover = json["coverage"]
        coverage = (
            cover["coverage_pct_low_el"].double ?? 0,
            cover["coverage_pct_mid_el"].double ?? 0,
            cover["coverage_pct_high_el"].double ?? 0
        )

        let base = "/api/sessions/\(id)/artifacts/"
        var files: [ModelFile] = []
        if model != nil { files.append(ModelFile(kind: .scan, path: base + "calibrated_part_mm.stl")) }
        if json["dual_pass_stitch"].exists { files.append(ModelFile(kind: .stitched, path: base + "stitched_full_360_mm.stl")) }
        if json["cad_cleanup"].exists { files.append(ModelFile(kind: .cleaned, path: base + "print_ready_cad_mm.stl")) }
        if json["cad_rebuild"]["promoted"].bool { files.append(ModelFile(kind: .cad, path: base + "rebuilt_cad_mm.stl")) }

        let handoff = json["pipeline_handoff"]
        if let path = handoff["best_stl"]["url"].string {
            let kind: ModelFile.Kind
            switch handoff["best_stl"]["source"].string {
            case "cad_rebuild": kind = .cad
            case "cad_cleanup": kind = .cleaned
            case "dual_pass_stitch": kind = .stitched
            default: kind = .scan
            }
            let best = ModelFile(kind: kind, path: path)
            if !files.contains(where: { $0.kind == kind }) { files.append(best) }
            bestFile = best
        } else {
            bestFile = nil
        }
        self.files = files
        bestSize = PartSize(handoff["dimensions_mm"]) ?? model?.size
        let rebuild = json["cad_rebuild"]
        acceptedCadJobId = rebuild["promoted"].bool ? rebuild["job_id"].string : nil
        // A list of names, or names with paths when an outside agent made it.
        let copied = rebuild["promoted_files"]
        let hasStep = copied["rebuilt_cad_mm.step"].exists || copied.array.contains { $0.string == "rebuilt_cad_mm.step" }
        stepPath = rebuild["promoted"].bool && hasStep ? base + "rebuilt_cad_mm.step" : nil

        let parts = ["metrology", "cad_cleanup", "dual_pass_stitch", "cad_rebuild"].map { key -> String in
            guard let raw = json[key].raw as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: raw, options: .sortedKeys) else { return "-" }
            return Self.stableHash(data)
        }
        modelVersion = ([id, handoff["best_stl"]["size_bytes"].int.map(String.init) ?? "-"] + parts).joined(separator: "|")
    }

    static func == (a: ProjectDetail, b: ProjectDetail) -> Bool {
        a.id == b.id && a.name == b.name && a.photos == b.photos && a.build == b.build && a.model == b.model
            && a.coverage == b.coverage && a.files == b.files && a.bestFile == b.bestFile
            && a.acceptedCadJobId == b.acceptedCadJobId && a.stepPath == b.stepPath && a.modelVersion == b.modelVersion && a.matPreset == b.matPreset
    }

    private static func stableHash(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return String(hash, radix: 36)
    }

    // MARK: Photos

    /// Studio needs this many photos that are not blurry.
    static let fewestPhotos = 6
    static let goodPhotoCount = 24

    var usablePhotos: Int { photos.filter { !$0.isRejected }.count }
    /// Same rule as Studio: the mat counts once three photos show at least two of its markers.
    var usesMat: Bool { photos.filter { $0.markerCount >= 2 }.count >= 3 }
    var canBuild: Bool { usablePhotos >= Self.fewestPhotos && build.status != .running }

    /// What to photograph next, in a few words.
    var photoAdvice: String {
        if usablePhotos == 0 { return "Walk around the part and take a photo every few steps." }
        if usablePhotos < Self.fewestPhotos {
            return "\(Self.fewestPhotos - usablePhotos) more needed. Keep going around the part."
        }
        if usesMat {
            if coverage.low < 70 { return "Go all the way around, holding the phone low." }
            if coverage.middle < 70 { return "Go around again, holding the phone higher." }
            if coverage.high < 40 { return "Take a few photos looking down at the part." }
            return "Every side is covered. You can build the model."
        }
        if usablePhotos < Self.goodPhotoCount {
            return "You can build now. \(Self.goodPhotoCount - usablePhotos) more from low, middle and high give a better model."
        }
        return "That is enough for a good model. You can build it."
    }
}

/// What the user should do next in the open project.
enum NextStep: Equatable {
    case takePhotos, build, waitForBuild, setSize, useModel

    static func of(_ project: ProjectDetail) -> NextStep {
        if project.build.status == .running { return .waitForBuild }
        if let model = project.model { return model.hasRealSize ? .useModel : .setSize }
        return project.usablePhotos >= ProjectDetail.goodPhotoCount ? .build : .takePhotos
    }
}

/// Which AI and CAD app Studio is set up to use.
struct CadSetup: Equatable {
    let providerName: String
    let model: String
    let cadName: String
    /// True when the AI runs on the Studio computer, so nothing about the scan leaves it.
    let isLocal: Bool
    /// What has to be done in Studio on the Mac first. Nil when it can start.
    let problem: String?
    /// The job is only prepared, for an AI agent the user starts on the Mac.
    let waitsForAgent: Bool

    init(_ json: JSON) {
        let config = json["config"]
        let providerId = config["ai_provider"].string ?? ""
        let provider = json["providers"].array.first { $0["id"].string == providerId } ?? JSON(nil)
        let cadId = config["cad_adapter"].string ?? ""
        let cad = json["cad_adapters"].array.first { $0["id"].string == cadId } ?? JSON(nil)
        providerName = provider["name"].string ?? providerId
        model = config["model"].string ?? ""
        cadName = cad["name"].string ?? cadId

        let host = config["base_url"].string.flatMap { URLComponents(string: $0)?.host }
        isLocal = ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host ?? "")
        waitsForAgent = providerId == "external_agent"

        if !json["configured"].bool {
            problem = "Choose an AI and a CAD app in Studio on your Mac first, under Connections."
        } else if waitsForAgent {
            // The agent runs the CAD app itself, so Studio needs no permission or key for that.
            problem = nil
        } else if provider["requires_api_key"].bool && !config["api_key_configured"].bool {
            problem = "\(providerName) needs its API key. Add it in Studio on your Mac, under Connections."
        } else if provider["kind"].string == "harness" && !json["code_exec_enabled"].bool {
            problem = "Studio is not allowed to start \(providerName) yet. Allow it once in Studio on your Mac."
        } else if cad["requires_code_exec_opt_in"].bool && !json["code_exec_enabled"].bool {
            problem = "Studio is not allowed to run \(cadName) yet. Allow it once in Studio on your Mac."
        } else if cad.exists && !cad["available"].bool {
            problem = "\(cadName) was not found on your Mac."
        } else {
            problem = nil
        }
    }
}

/// One attempt at rebuilding the scan as an editable CAD model.
struct CadJob: Identifiable, Equatable {
    enum Status: Equatable {
        case running, waitingForReply, waitingForAgent, completed, failed, cancelled, interrupted
        case other(String)
    }

    let id: String
    let scanId: String
    let status: Status
    let stage: String?
    let progress: Double
    let seconds: Double?
    let activity: String?
    let log: [String]
    let question: String?
    let canReply: Bool
    let error: String?
    let grade: String?
    /// 95% of the surface is at most this far from the scan.
    let distanceMm: Double?
    let size: PartSize?
    let accepted: Bool
    let revision: Int
    let files: [(name: String, path: String)]

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        scanId = json["scan_id"].string ?? ""
        let state = json["status"].string ?? "unknown"
        switch state {
        case "running", "queued": status = .running
        case "waiting_input": status = .waitingForReply
        case "handoff_ready": status = .waitingForAgent
        case "completed": status = .completed
        case "failed", "error": status = .failed
        case "cancelled": status = .cancelled
        case "interrupted": status = .interrupted
        default: status = .other(state)
        }
        stage = json["stage"].string
        progress = min(1, max(0, json["progress"].double ?? 0))
        seconds = json["elapsed_seconds"].double
        activity = json["latest_activity"].string
        log = json["log"].array.compactMap(\.string)
        question = json["pending_question"].string
        canReply = json["thread_id"].exists
        error = json["error"].string
        grade = json["deviation"]["grade"].string
        distanceMm = json["deviation"]["p95_mm"].double
        size = PartSize(json["printability"]["extents_mm"])
        accepted = json["promoted"].bool
        revision = json["revision_count"].int ?? 0
        files = json["artifacts"].array.compactMap { item in
            guard let name = item["name"].string, let path = item["url"].string else { return nil }
            return (name, path)
        }
    }

    static func == (a: CadJob, b: CadJob) -> Bool {
        a.id == b.id && a.status == b.status && a.stage == b.stage && a.progress == b.progress && a.seconds == b.seconds
            && a.activity == b.activity && a.log == b.log && a.question == b.question && a.accepted == b.accepted
            && a.revision == b.revision && a.files.map(\.path) == b.files.map(\.path)
    }

    /// Studio is still working on it, so the app keeps asking for news.
    var isActive: Bool { status == .running || status == .waitingForReply }

    var title: String {
        switch status {
        case .running: return "Rebuilding as CAD"
        case .waitingForReply: return "The AI has a question"
        case .waitingForAgent: return "Waiting for an AI agent on your Mac"
        case .completed: return "CAD model ready"
        case .failed: return files.contains { $0.name == "rebuilt_cad_mm.stl" } ? "Not close enough to the scan" : "The rebuild failed"
        case .cancelled: return "Cancelled"
        case .interrupted: return "Interrupted: Studio was restarted"
        case .other(let state): return state.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    var stageText: String {
        switch stage {
        case "queued", "analyzing_mesh": return "Measuring the scan"
        case "generating_cad": return "The AI is writing the CAD model"
        case "executing_cad": return "Building the CAD model"
        case "deviation_audit": return "Comparing it with the scan"
        case "independent_review": return "Checking the result"
        default: return activity ?? "Working"
        }
    }

    /// Accepted, and made from the scan as it is now.
    func isUsable(in project: ProjectDetail?) -> Bool { accepted && project?.acceptedCadJobId == id }

    /// Why it stopped, without Studio's internal check names.
    var problemText: String? {
        guard status != .completed, let error else { return nil }
        guard error.contains("failed QA") else { return error }
        return "Studio compares every CAD model with the scan. This one is too different to use. Describe what is wrong below, or start again."
    }

    func file(_ name: String) -> String? { files.first { $0.name == name }?.path }
    /// The picture that compares the CAD model with the scan.
    var picturePath: String? { file("cad_vs_scan_views.png") ?? file("rebuilt_cad_mm_views.png") }
}

struct Printer: Identifiable, Equatable {
    let id: String
    let name: String

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        name = json["name"].string ?? id
    }
}

enum UserNumber {
    /// Reads a size the user typed, with a decimal point or comma.
    static func millimetres(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(cleaned), value.isFinite, value > 0, value <= 10_000 else { return nil }
        return value
    }
}
