// SPDX-License-Identifier: MPL-2.0
import Foundation
import simd

/// Reads Studio's replies without ever failing on a missing, null or unexpected value.
struct JSON {
    let raw: Any?

    init(_ raw: Any?) { self.raw = raw is NSNull ? nil : raw }
    init(data: Data) { self.init(try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) }

    subscript(key: String) -> JSON { JSON((raw as? [String: Any])?[key]) }
    var exists: Bool { raw != nil }
    var array: [JSON] { (raw as? [Any])?.map(JSON.init) ?? [] }
    var double: Double? { (raw as? NSNumber)?.doubleValue }
    /// Finite numeric value, refusing JSON booleans (`true`/`false`) that bridge to `NSNumber`.
    var finiteNumber: Double? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let value = num.doubleValue
        return value.isFinite ? value : nil
    }
    /// Finite integer value, refusing JSON booleans (`true`/`false`) that bridge to `NSNumber`.
    var finiteInt: Int? {
        guard let value = finiteNumber else { return nil }
        return Int(value.rounded(.towardZero))
    }
    /// Strict JSON boolean (`true`/`false`), returning `nil` for numbers or strings.
    var strictBool: Bool? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
        return num.boolValue
    }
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
    /// Named as Studio names them when it is asked for one version.
    enum Kind: String {
        case scan, stitched, cleaned, edited, cad

        /// What Studio calls the step a file came from.
        init?(source: String?) {
            switch source {
            case "metrology": self = .scan
            case "dual_pass_stitch": self = .stitched
            case "cad_cleanup": self = .cleaned
            case "mesh_edit": self = .edited
            case "cad_rebuild": self = .cad
            default: return nil
            }
        }
    }

    let kind: Kind
    let path: String
    var id: String { kind.rawValue }

    var title: String {
        switch kind {
        case .scan: return "Scan"
        case .stitched: return "Both sides"
        case .cleaned: return "Cleaned"
        case .edited: return "Edited"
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
    /// Latest CAD STL path for 3D preview (promoted or unpromoted draft). Does not affect `files` or `bestFile`.
    let cadPreviewPath: String?
    let cadPreviewJobId: String?
    let cadPreviewRevision: Int
    /// Rigid CAD-to-Scan transform reported on `cad_rebuild.deviation`, if present and valid.
    let cadToScanTransform: AlignmentMatrix?
    /// Its editable file. It stays when a later attempt fails.
    let stepPath: String?
    /// Changes whenever a model file may have changed, so a stale one is never shown or shared.
    let modelVersion: String
    /// Structured CAD context remembered by Studio from the last rebuild of this project, if any.
    let lastCadContext: CadContext?
    /// Live turntable auto-scan state for this project, if one is active or recently finished.
    let autoScan: AutoScanState?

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
            let kind = ModelFile.Kind(source: handoff["best_stl"]["source"].string) ?? .scan
            let best = ModelFile(kind: kind, path: path)
            if !files.contains(where: { $0.kind == kind }) { files.append(best) }
            bestFile = best
        } else {
            bestFile = nil
        }
        self.files = files
        bestSize = PartSize(handoff["dimensions_mm"]) ?? model?.size
        let rebuild = json["cad_rebuild"]
        let isPromotedRebuild = rebuild["promoted"].bool
        acceptedCadJobId = isPromotedRebuild ? rebuild["job_id"].string : nil
        if isPromotedRebuild {
            cadPreviewPath = base + "rebuilt_cad_mm.stl"
        } else if let rawUrl = rebuild["stl_url"].string, rawUrl.hasPrefix("/api/") {
            cadPreviewPath = rawUrl
        } else {
            cadPreviewPath = nil
        }
        cadPreviewJobId = rebuild["job_id"].string
        cadPreviewRevision = rebuild["revision_count"].int ?? 0
        cadToScanTransform = AlignmentMatrix(rebuild["deviation"]["cad_to_scan_transform"])
        // A list of names, or names with paths when an outside agent made it.
        let copied = rebuild["promoted_files"]
        let hasStep = copied["rebuilt_cad_mm.step"].exists || copied.array.contains { $0.string == "rebuilt_cad_mm.step" }
        stepPath = isPromotedRebuild && hasStep ? base + "rebuilt_cad_mm.step" : nil

        let parts = ["metrology", "cad_cleanup", "dual_pass_stitch", "cad_rebuild"].map { key -> String in
            guard let raw = json[key].raw as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: raw, options: .sortedKeys) else { return "-" }
            return Self.stableHash(data)
        }
        modelVersion = ([id, handoff["best_stl"]["size_bytes"].int.map(String.init) ?? "-"] + parts).joined(separator: "|")
        lastCadContext = CadContext(json["last_cad_context"])
        autoScan = AutoScanState(json["auto_scan"])
    }

    static func == (a: ProjectDetail, b: ProjectDetail) -> Bool {
        a.id == b.id && a.name == b.name && a.photos == b.photos && a.build == b.build && a.model == b.model
            && a.coverage == b.coverage && a.files == b.files && a.bestFile == b.bestFile
            && a.acceptedCadJobId == b.acceptedCadJobId && a.cadPreviewPath == b.cadPreviewPath
            && a.cadPreviewJobId == b.cadPreviewJobId && a.cadPreviewRevision == b.cadPreviewRevision
            && a.cadToScanTransform == b.cadToScanTransform && a.stepPath == b.stepPath
            && a.modelVersion == b.modelVersion && a.matPreset == b.matPreset && a.lastCadContext == b.lastCadContext
            && a.autoScan == b.autoScan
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

/// The AIs and CAD apps Studio can use, and which ones it is set to.
struct CadSetup: Equatable {
    struct Provider: Identifiable, Equatable {
        let id: String
        let name: String
        let kind: String
        let needsKey: Bool
        let defaultModel: String
        let models: [String]
        let address: String
        /// False only when Studio looked for it and it is not there.
        let isInstalled: Bool
        /// Empty when Studio does not say.
        let cadApps: [String]
    }

    struct CadApp: Identifiable, Equatable {
        let id: String
        let name: String
        let isAvailable: Bool
        let runsPrograms: Bool
    }

    /// What the user picked on this phone. Empty parts follow Studio. A model and a CAD app only count for their AI.
    struct Choice: Equatable {
        var provider = ""
        var model = ""
        var cadApp = ""
    }

    let providers: [Provider]
    let cadApps: [CadApp]
    /// Nil until somebody has set Studio up.
    let saved: Choice?
    /// Studio keeps one key, for the AI it is set to.
    let hasKey: Bool
    private let savedAddress: String
    private let mayRunPrograms: Bool
    private let fallbackCadApp: String
    /// Models found on the Mac, for AIs that run there.
    private let localModels: [String: [String]]
    private let stopped: Set<String>

    /// `local` is Studio's list of models on the Mac. It takes a moment, so it may come later.
    init(_ json: JSON, local: JSON = JSON(nil)) {
        providers = json["providers"].array.compactMap { item -> Provider? in
            guard let id = item["id"].string else { return nil }
            let kind = item["kind"].string ?? ""
            return Provider(
                id: id, name: item["name"].string ?? id, kind: kind,
                needsKey: item["requires_api_key"].bool,
                defaultModel: item["default_model"].string ?? "",
                models: item["models"].array.compactMap(\.string),
                address: item["default_base_url"].string ?? "",
                isInstalled: kind != "harness" || !item["detected"].exists || item["detected"].bool,
                cadApps: item["compatible_adapters"].array.compactMap(\.string)
            )
        }
        cadApps = json["cad_adapters"].array.compactMap { item -> CadApp? in
            guard let id = item["id"].string else { return nil }
            return CadApp(
                id: id, name: item["name"].string ?? id,
                isAvailable: item["available"].bool, runsPrograms: item["requires_code_exec_opt_in"].bool
            )
        }
        let config = json["config"]
        fallbackCadApp = config["cad_adapter"].string ?? ""
        saved = json["configured"].bool
            ? Choice(provider: config["ai_provider"].string ?? "", model: config["model"].string ?? "", cadApp: fallbackCadApp)
            : nil
        hasKey = config["api_key_configured"].bool
        savedAddress = config["base_url"].string ?? ""
        mayRunPrograms = json["code_exec_enabled"].bool

        var found: [String: [String]] = [:]
        var stopped: Set<String> = []
        for id in ["ollama", "lmstudio", "opencode"] where local[id].exists {
            found[id] = local[id]["models"].array.compactMap(\.string)
            if local[id]["online"].exists && !local[id]["online"].bool { stopped.insert(id) }
        }
        localModels = found
        self.stopped = stopped
    }

    /// Models to choose from. Those found on the Mac are the only ones that can run there.
    func models(of provider: Provider) -> [String] {
        let found = localModels[provider.id] ?? []
        var list = found.isEmpty ? provider.models : found
        if let saved, saved.provider == provider.id, !saved.model.isEmpty, !list.contains(saved.model) {
            list.insert(saved.model, at: 0)
        }
        return list
    }

    /// CAD apps this AI can work with that are on the Mac.
    func cadApps(for provider: Provider) -> [CadApp] {
        cadApps.filter { $0.isAvailable && (provider.cadApps.isEmpty || provider.cadApps.contains($0.id)) }
    }

    /// What a rebuild would use with this choice.
    func plan(_ choice: Choice = Choice()) -> CadPlan {
        let wanted = providers.first { $0.id == choice.provider } ?? providers.first { $0.id == saved?.provider }
        guard let provider = wanted else {
            return CadPlan(
                provider: nil, model: "", cadApp: nil, isLocal: false, waitsForAgent: false, needsKey: false,
                problem: "Choose the AI that should rebuild the scan."
            )
        }
        let isSaved = provider.id == saved?.provider
        let savedModel = isSaved ? saved?.model ?? "" : ""
        let models = models(of: provider)
        let isChosen = provider.id == choice.provider
        var model = isChosen ? choice.model : ""
        if model.isEmpty { model = savedModel }
        if model.isEmpty { model = models.contains(provider.defaultModel) ? provider.defaultModel : models.first ?? provider.defaultModel }

        let usable = cadApps(for: provider)
        let cadApp = usable.first { isChosen && $0.id == choice.cadApp }
            ?? cadApps.first { $0.id == fallbackCadApp && (provider.cadApps.isEmpty || provider.cadApps.contains($0.id)) }
            ?? usable.first
        let address = isSaved && !savedAddress.isEmpty ? savedAddress : provider.address
        let host = URLComponents(string: address)?.host ?? ""
        let waitsForAgent = provider.id == "external_agent"
        let needsKey = provider.needsKey && !(isSaved && hasKey)
        return CadPlan(
            provider: provider, model: model, cadApp: cadApp,
            isLocal: ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
            waitsForAgent: waitsForAgent, needsKey: needsKey,
            // An agent runs the CAD app itself, so Studio needs no permission for that.
            problem: waitsForAgent ? nil : problem(provider, cadApp, needsKey: needsKey)
        )
    }

    private func problem(_ provider: Provider, _ cadApp: CadApp?, needsKey: Bool) -> String? {
        if needsKey { return "\(provider.name) needs its API key." }
        if !provider.isInstalled { return "\(provider.name) was not found on your Mac." }
        if stopped.contains(provider.id) { return "\(provider.name) is not running on your Mac." }
        if provider.kind == "harness" && !mayRunPrograms {
            return "Studio is not allowed to start \(provider.name) yet. Allow it once in Studio on your Mac."
        }
        guard let cadApp else { return "No CAD app on your Mac works with \(provider.name)." }
        if !cadApp.isAvailable { return "\(cadApp.name) was not found on your Mac." }
        if cadApp.runsPrograms && !mayRunPrograms {
            return "Studio is not allowed to run \(cadApp.name) yet. Allow it once in Studio on your Mac."
        }
        return nil
    }
}

/// The AI and CAD app for one rebuild.
struct CadPlan: Equatable {
    let provider: CadSetup.Provider?
    let model: String
    let cadApp: CadSetup.CadApp?
    /// True when the AI runs on the Studio computer, so nothing about the scan leaves it.
    let isLocal: Bool
    /// The job is only prepared, for an AI agent the user starts on the Mac.
    let waitsForAgent: Bool
    let needsKey: Bool
    /// What has to be done first. Nil when it can start.
    let problem: String?
}

/// Optional structured hints sent with a CAD rebuild so the AI keeps critical features and tolerances.
struct CadContext: Equatable {
    static let maxMeasurements = 12
    static let maxFeatureLength = 80
    static let maxPartFunctionLength = 400
    static let minMeasurementMm = 0.1
    static let maxMeasurementMm = 5000.0

    enum RebuildGoal: String, CaseIterable, Identifiable, Equatable {
        case exactReplica = "exact_replica"
        case functionalReplacement = "functional_replacement"
        case fitDummy = "fit_dummy"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .exactReplica: return "Exact Replica"
            case .functionalReplacement: return "Functional"
            case .fitDummy: return "Fit Dummy"
            }
        }

        var hint: String {
            switch self {
            case .exactReplica: return "Matches the scan’s shape and fine surface details closely."
            case .functionalReplacement: return "Prioritizes mounting features, tolerances, and clean printable geometry."
            case .fitDummy: return "Fast outer envelope and clearance check without small cosmetic details."
            }
        }
    }

    enum FeatureFlag: String, CaseIterable, Identifiable, Equatable, Hashable {
        case keepVentsLouvers = "keep_vents_louvers"
        case keepButtonsRecesses = "keep_buttons_recesses"
        case ignoreMovableClipsHooks = "ignore_movable_clips_hooks"
        case ignoreLogosText = "ignore_logos_text"
        case flatBaseForPrinting = "flat_base_for_printing"
        case symmetricLR = "symmetric_lr"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .keepVentsLouvers: return "Keep vents / louvers"
            case .keepButtonsRecesses: return "Keep buttons / recesses"
            case .ignoreMovableClipsHooks: return "Ignore movable clips / hooks"
            case .ignoreLogosText: return "Ignore logos / text"
            case .flatBaseForPrinting: return "Flat base for printing"
            case .symmetricLR: return "Symmetric L ↔ R"
            }
        }
    }

    struct CriticalMeasurement: Equatable {
        let feature: String
        let mm: Double

        init(feature: String, mm: Double) {
            self.feature = CadContext.normalizedFeature(feature)
            self.mm = mm
        }
    }

    /// Editable form row for one caliper measurement. Blank rows are dropped; half-filled rows block submit.
    struct MeasurementDraft: Identifiable, Equatable {
        let id: UUID
        var feature: String
        var mmText: String

        init(id: UUID = UUID(), feature: String = "", mmText: String = "") {
            self.id = id
            self.feature = feature
            self.mmText = mmText
        }

        var trimmedFeature: String { feature.trimmingCharacters(in: .whitespacesAndNewlines) }
        var trimmedMm: String { mmText.trimmingCharacters(in: .whitespacesAndNewlines) }
        var isBlank: Bool { trimmedFeature.isEmpty && trimmedMm.isEmpty }
        var parsedMm: Double? { CadContext.parseMeasurementMm(mmText) }

        var validationError: String? {
            guard !isBlank else { return nil }
            if trimmedFeature.isEmpty { return "Enter what this measurement is for." }
            if trimmedMm.isEmpty { return "Enter a size in mm (0.1–5000)." }
            guard parsedMm != nil else { return "Enter a size between 0.1 and 5000 mm." }
            return nil
        }

        var resolved: CriticalMeasurement? {
            let clamped = CadContext.normalizedFeature(trimmedFeature)
            guard !isBlank, !clamped.isEmpty, let mm = parsedMm else { return nil }
            return CriticalMeasurement(feature: clamped, mm: mm)
        }
    }

    var rebuildGoal: RebuildGoal
    var featureFlags: Set<FeatureFlag>
    var criticalMeasurements: [CriticalMeasurement]
    var partFunction: String

    init(
        rebuildGoal: RebuildGoal = .exactReplica,
        featureFlags: Set<FeatureFlag> = [],
        criticalMeasurements: [CriticalMeasurement] = [],
        partFunction: String = ""
    ) {
        self.rebuildGoal = rebuildGoal
        self.featureFlags = featureFlags
        self.criticalMeasurements = Array(criticalMeasurements.prefix(Self.maxMeasurements))
        self.partFunction = Self.normalizedPartFunction(partFunction)
    }

    init?(_ json: JSON) {
        guard json.raw is [String: Any] else { return nil }
        rebuildGoal = json["rebuild_goal"].string.flatMap(RebuildGoal.init(rawValue:)) ?? .exactReplica
        featureFlags = Set(json["feature_flags"].array.compactMap { $0.string.flatMap(FeatureFlag.init(rawValue:)) })
        criticalMeasurements = Array(json["critical_measurements"].array.compactMap { item -> CriticalMeasurement? in
            guard let rawFeature = item["feature"].string,
                  let mm = item["mm"].finiteNumber,
                  (Self.minMeasurementMm...Self.maxMeasurementMm).contains(mm) else { return nil }
            let feature = Self.normalizedFeature(rawFeature)
            guard !feature.isEmpty else { return nil }
            return CriticalMeasurement(feature: feature, mm: mm)
        }.prefix(Self.maxMeasurements))
        partFunction = Self.normalizedPartFunction(json["part_function"].string ?? "")
    }

    static func normalizedFeature(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxFeatureLength else { return trimmed }
        return String(trimmed.prefix(maxFeatureLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedPartFunction(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxPartFunctionLength else { return trimmed }
        return String(trimmed.prefix(maxPartFunctionLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseMeasurementMm(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard !cleaned.isEmpty,
              let value = Double(cleaned),
              value.isFinite,
              (minMeasurementMm...maxMeasurementMm).contains(value) else { return nil }
        return value
    }

    static func formatMeasurementMm(_ value: Double) -> String {
        if value.rounded() == value { return String(format: "%.0f", value) }
        var text = String(format: "%.2f", value)
        while text.contains(".") && (text.hasSuffix("0") || text.hasSuffix(".")) { text.removeLast() }
        return text
    }

    var trimmedPartFunction: String { Self.normalizedPartFunction(partFunction) }

    /// Completely default/empty: omit `cad_context` from the API payload so legacy Studio stays compatible.
    var isDefault: Bool {
        rebuildGoal == .exactReplica && featureFlags.isEmpty && criticalMeasurements.isEmpty && trimmedPartFunction.isEmpty
    }

    var drawerSummary: String {
        var parts: [String] = []
        if !featureFlags.isEmpty {
            parts.append("\(featureFlags.count) \(featureFlags.count == 1 ? "flag" : "flags")")
        }
        if !criticalMeasurements.isEmpty {
            parts.append("\(criticalMeasurements.count) \(criticalMeasurements.count == 1 ? "dim" : "dims")")
        }
        if !trimmedPartFunction.isEmpty {
            parts.append("1 note")
        }
        return parts.isEmpty ? "Optional" : parts.joined(separator: " · ")
    }

    /// JSON dictionary for `POST /api/cad-agent/run`, or `nil` when completely default/empty.
    func requestPayload() -> [String: Any]? {
        guard !isDefault else { return nil }
        let orderedFlags = FeatureFlag.allCases.filter { featureFlags.contains($0) }.map(\.rawValue)
        let measurements: [[String: Any]] = Array(criticalMeasurements.prefix(Self.maxMeasurements)).compactMap { item in
            let name = Self.normalizedFeature(item.feature)
            guard !name.isEmpty,
                  item.mm.isFinite,
                  (Self.minMeasurementMm...Self.maxMeasurementMm).contains(item.mm) else { return nil }
            return ["feature": name, "mm": item.mm]
        }
        return [
            "rebuild_goal": rebuildGoal.rawValue,
            "feature_flags": orderedFlags,
            "critical_measurements": measurements,
            "part_function": trimmedPartFunction,
        ]
    }
}

/// The six orthogonal sides reported by a CAD-vs-scan accuracy audit, in fixed display order.
enum CadFace: String, CaseIterable, Identifiable, Equatable, Hashable {
    case top, bottom, front, back, left, right

    var id: String { rawValue }

    var title: String {
        switch self {
        case .top: return "Top"
        case .bottom: return "Bottom"
        case .front: return "Front"
        case .back: return "Back"
        case .left: return "Left"
        case .right: return "Right"
        }
    }
}

/// Visual tolerance bucket for one face in the post-job accuracy strip.
enum CadFaceStatus: Equatable {
    case good     // <= 0.50 mm
    case warn     // <= 1.50 mm
    case miss     // > 1.50 mm
    case missing  // nil

    static let goodThresholdMm = 0.50
    static let warnThresholdMm = 1.50

    static func of(_ mm: Double?) -> CadFaceStatus {
        guard let mm, mm.isFinite else { return .missing }
        if mm <= goodThresholdMm { return .good }
        if mm <= warnThresholdMm { return .warn }
        return .miss
    }
}

/// Validated proper rigid 4×4 transform (row-major `[R | t; 0 | 1]`) mapping CAD coordinates into Scan coordinates.
struct AlignmentMatrix: Equatable, Hashable {
    let r0: SIMD4<Float>
    let r1: SIMD4<Float>
    let r2: SIMD4<Float>
    let r3: SIMD4<Float>

    init(r0: SIMD4<Float>, r1: SIMD4<Float>, r2: SIMD4<Float>, r3: SIMD4<Float> = SIMD4(0, 0, 0, 1)) {
        self.r0 = r0
        self.r1 = r1
        self.r2 = r2
        self.r3 = r3
    }

    init?(_ json: JSON) {
        let rows = json.array
        guard rows.count == 4 else { return nil }
        var m: [[Double]] = []
        m.reserveCapacity(4)
        for row in rows {
            let cols = row.array
            guard cols.count == 4 else { return nil }
            var vals: [Double] = []
            vals.reserveCapacity(4)
            for cell in cols {
                guard let v = cell.finiteNumber else { return nil }
                vals.append(v)
            }
            m.append(vals)
        }
        guard abs(m[3][0]) <= 1e-3, abs(m[3][1]) <= 1e-3, abs(m[3][2]) <= 1e-3, abs(m[3][3] - 1.0) <= 1e-3 else {
            return nil
        }
        for i in 0..<3 {
            for j in 0..<3 {
                let dot = m[0][i] * m[0][j] + m[1][i] * m[1][j] + m[2][i] * m[2][j]
                let expected = i == j ? 1.0 : 0.0
                if abs(dot - expected) >= 1e-2 { return nil }
            }
        }
        let det =
            m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1])
            - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
            + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
        guard abs(det - 1.0) < 1e-2 else { return nil }

        let row4 = { (r: [Double]) in SIMD4<Float>(Float(r[0]), Float(r[1]), Float(r[2]), Float(r[3])) }
        self.init(r0: row4(m[0]), r1: row4(m[1]), r2: row4(m[2]), r3: SIMD4(0, 0, 0, 1))
    }

    /// Column-major matrix for SceneKit/simd so `simd * SIMD4(p, 1)` computes `R * p + t`.
    var simd: simd_float4x4 {
        simd_float4x4(columns: (
            SIMD4(r0.x, r1.x, r2.x, r3.x),
            SIMD4(r0.y, r1.y, r2.y, r3.y),
            SIMD4(r0.z, r1.z, r2.z, r3.z),
            SIMD4(r0.w, r1.w, r2.w, r3.w)
        ))
    }

    var inverse: AlignmentMatrix {
        let rt0 = SIMD3(r0.x, r1.x, r2.x)
        let rt1 = SIMD3(r0.y, r1.y, r2.y)
        let rt2 = SIMD3(r0.z, r1.z, r2.z)
        let t = SIMD3(r0.w, r1.w, r2.w)
        return AlignmentMatrix(
            r0: SIMD4(rt0.x, rt0.y, rt0.z, -simd_dot(rt0, t)),
            r1: SIMD4(rt1.x, rt1.y, rt1.z, -simd_dot(rt1, t)),
            r2: SIMD4(rt2.x, rt2.y, rt2.z, -simd_dot(rt2, t))
        )
    }

    func apply(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let out = simd * SIMD4(p.x, p.y, p.z, 1)
        return SIMD3(out.x, out.y, out.z)
    }
}

/// One model selectable inside the mobile 3D viewer, including promoted or draft CAD builds.
struct ViewerModel: Identifiable, Equatable, Hashable {
    enum Role: String, Equatable, Hashable {
        case scan, stitched, cleaned, edited, cad, cadDraft

        init(_ kind: ModelFile.Kind) {
            switch kind {
            case .scan: self = .scan
            case .stitched: self = .stitched
            case .cleaned: self = .cleaned
            case .edited: self = .edited
            case .cad: self = .cad
            }
        }
    }

    let role: Role
    let title: String
    let path: String
    let versionTag: String
    let toScanTransform: AlignmentMatrix?

    var id: String { role.rawValue }
    var isCad: Bool { role == .cad || role == .cadDraft }

    static func list(project: ProjectDetail?, cadJob: CadJob?) -> [ViewerModel] {
        var items: [ViewerModel] = (project?.files ?? []).map { file in
            let role = Role(file.kind)
            let tf: AlignmentMatrix?
            if file.kind == .cad {
                tf = (cadJob?.id == project?.acceptedCadJobId ? cadJob?.cadToScanTransform : nil)
                    ?? project?.cadToScanTransform
            } else {
                tf = nil
            }
            return ViewerModel(
                role: role,
                title: file.title,
                path: file.path,
                versionTag: project?.modelVersion ?? "",
                toScanTransform: tf
            )
        }

        let hasPromotedCad = items.contains { $0.role == .cad }
        if let cadJob,
           cadJob.scanId == project?.id,
           !cadJob.isActive,
           cadJob.status != .waitingForAgent,
           !cadJob.isUsable(in: project),
           let stlPath = cadJob.cadStlPath {
            items.append(ViewerModel(
                role: .cadDraft,
                title: hasPromotedCad ? "Draft" : "CAD",
                path: stlPath,
                versionTag: cadJob.modelCacheTag,
                toScanTransform: cadJob.cadToScanTransform
            ))
        } else if !items.contains(where: \.isCad),
                  let project,
                  let previewPath = project.cadPreviewPath {
            let tag = "\(project.cadPreviewJobId ?? "")#\(project.cadPreviewRevision)#\(project.modelVersion)"
            items.append(ViewerModel(
                role: .cadDraft,
                title: "CAD",
                path: previewPath,
                versionTag: tag,
                toScanTransform: project.cadToScanTransform
            ))
        }
        return items
    }

    static func initialSelection(in items: [ViewerModel], preferred: Role?, project: ProjectDetail?) -> ViewerModel? {
        if let preferred {
            if let exact = items.first(where: { $0.role == preferred }) { return exact }
            if preferred == .cad, let draft = items.first(where: { $0.role == .cadDraft }) { return draft }
            if preferred == .cadDraft, let promoted = items.first(where: { $0.role == .cad }) { return promoted }
        }
        if let bestKind = project?.bestFile?.kind {
            let bestRole = Role(bestKind)
            if let best = items.first(where: { $0.role == bestRole }) { return best }
        }
        return items.first
    }
}

/// One attempt at rebuilding the scan as an editable CAD model.
struct CadJob: Identifiable, Equatable {
    enum Status: Equatable {
        case running, paused, waitingForReply, waitingForAgent, completed, failed, cancelled, interrupted
        case other(String)
    }

    struct UsageLimit: Equatable {
        let provider: String?
        let model: String?
        let message: String?
        let resetHint: String?
        let retryAfterSeconds: Double?

        init?(_ json: JSON) {
            guard json.raw is [String: Any] else { return nil }
            provider = json["provider"].string
            model = json["model"].string
            message = json["message"].string
            resetHint = json["reset_hint"].string
            retryAfterSeconds = json["retry_after_seconds"].finiteNumber
        }
    }

    let id: String
    let scanId: String
    let status: Status
    let stage: String?
    let pauseReason: String?
    let canResume: Bool
    let usageLimit: UsageLimit?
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
    /// Rigid CAD-to-Scan alignment transform reported by Studio's deviation check, when available.
    let cadToScanTransform: AlignmentMatrix?
    /// Per-face deviation in mm (`top`, `bottom`, `front`, `back`, `left`, `right`). Empty when absent or all nil.
    let perFaceMm: [CadFace: Double]
    let size: PartSize?
    let accepted: Bool
    let revision: Int
    private let rebuiltStlUrl: String?
    let files: [(name: String, path: String)]

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        scanId = json["scan_id"].string ?? ""
        let state = json["status"].string ?? "unknown"
        switch state {
        case "running", "queued": status = .running
        case "paused": status = .paused
        case "waiting_input": status = .waitingForReply
        case "handoff_ready": status = .waitingForAgent
        case "completed": status = .completed
        case "failed", "error": status = .failed
        case "cancelled": status = .cancelled
        case "interrupted": status = .interrupted
        default: status = .other(state)
        }
        stage = json["stage"].string
        pauseReason = json["pause_reason"].string
        canResume = json["can_resume"].bool
        usageLimit = UsageLimit(json["usage_limit"])
        progress = min(1, max(0, json["progress"].double ?? 0))
        seconds = json["elapsed_seconds"].double
        activity = json["latest_activity"].string
        log = json["log"].array.compactMap(\.string)
        question = json["pending_question"].string
        canReply = json["thread_id"].exists
        error = json["error"].string
        grade = json["deviation"]["grade"].string
        distanceMm = json["deviation"]["p95_mm"].finiteNumber
        cadToScanTransform = AlignmentMatrix(json["deviation"]["cad_to_scan_transform"])
        let rawFaces = json["deviation"]["per_face_mm"]
        var decodedFaces: [CadFace: Double] = [:]
        if rawFaces.raw is [String: Any] {
            for face in CadFace.allCases {
                if let value = rawFaces[face.rawValue].finiteNumber, value >= 0 {
                    decodedFaces[face] = value
                }
            }
        }
        perFaceMm = decodedFaces
        size = PartSize(json["printability"]["extents_mm"])
        accepted = json["promoted"].bool
        revision = json["revision_count"].int ?? 0
        rebuiltStlUrl = json["rebuilt_stl_url"].string
        files = json["artifacts"].array.compactMap { item in
            guard let name = item["name"].string, let path = item["url"].string else { return nil }
            return (name, path)
        }
    }

    static func == (a: CadJob, b: CadJob) -> Bool {
        a.id == b.id && a.status == b.status && a.stage == b.stage && a.pauseReason == b.pauseReason
            && a.canResume == b.canResume && a.usageLimit == b.usageLimit && a.progress == b.progress
            && a.seconds == b.seconds && a.activity == b.activity && a.log == b.log && a.question == b.question
            && a.accepted == b.accepted && a.revision == b.revision && a.grade == b.grade
            && a.distanceMm == b.distanceMm && a.cadToScanTransform == b.cadToScanTransform
            && a.rebuiltStlUrl == b.rebuiltStlUrl && a.perFaceMm == b.perFaceMm
            && a.files.map(\.path) == b.files.map(\.path)
    }

    /// Studio is still working on it, so the app keeps asking for news.
    var isActive: Bool { status == .running || status == .waitingForReply }

    /// True when Studio paused the CAD rebuild because the AI provider hit a usage or rate limit.
    var isUsageLimitPaused: Bool {
        status == .paused && (pauseReason == "usage_limit" || stage == "usage_limit" || usageLimit != nil)
    }

    var title: String {
        switch status {
        case .running: return "Rebuilding as CAD"
        case .paused: return isUsageLimitPaused ? "Paused — usage limit reached" : "Paused"
        case .waitingForReply: return "The AI has a question"
        case .waitingForAgent: return "Waiting for an AI agent on your Mac"
        case .completed: return "CAD model ready"
        case .failed: return files.contains { $0.name == "rebuilt_cad_mm.stl" } ? "Not close enough to the scan" : "The rebuild failed"
        case .cancelled: return "Cancelled"
        case .interrupted: return "Interrupted: Studio was restarted"
        case .other(let state): return state.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// Calm plain-English explanation when paused due to an AI usage/rate limit.
    var usageLimitSummary: String? {
        guard isUsageLimitPaused else { return nil }
        let modelParts = [usageLimit?.provider, usageLimit?.model]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let subject = modelParts.isEmpty ? "The selected AI model" : modelParts.joined(separator: " · ")
        var text = "\(subject) reached its usage limit. Your progress is saved — open OrbitScan Studio on your Mac to switch models and resume right where it left off."
        if let hint = usageLimit?.resetHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty {
            text += " (\(hint))"
        }
        return text
    }

    var stageText: String {
        switch stage {
        case "queued", "analyzing_mesh": return "Measuring the scan"
        case "generating_cad": return "The AI is writing the CAD model"
        case "executing_cad": return "Building the CAD model"
        case "deviation_audit": return "Comparing it with the scan"
        case "independent_review": return "Checking the result"
        case "usage_limit": return "Paused — progress saved"
        default: return activity ?? "Working"
        }
    }

    /// Accepted, and made from the scan as it is now.
    func isUsable(in project: ProjectDetail?) -> Bool { accepted && project?.acceptedCadJobId == id }

    /// Why it stopped, without Studio's internal check names.
    var problemText: String? {
        guard status != .completed, !isUsageLimitPaused, let error else { return nil }
        guard error.contains("failed QA") else { return error }
        return "Studio compares every CAD model with the scan. This one is too different to use. Describe what is wrong below, or start again."
    }

    func file(_ name: String) -> String? { files.first { $0.name == name }?.path }
    var cadStlPath: String? {
        file("rebuilt_cad_mm.stl") ?? rebuiltStlUrl ?? files.first { $0.name.lowercased().hasSuffix(".stl") }?.path
    }
    var cadStepPath: String? { file("rebuilt_cad_mm.step") ?? file("rebuilt_cad_mm.stp") }
    var modelCacheTag: String { "\(id)#\(revision)#\(files.count)" }
    func canViewIn3D(in project: ProjectDetail?) -> Bool {
        isUsable(in: project) || (!isActive && status != .waitingForAgent && cadStlPath != nil)
    }
    /// The picture that compares the CAD model with the scan.
    var picturePath: String? { file("cad_vs_scan_views.png") ?? file("rebuilt_cad_mm_views.png") }

    /// Every artifact attached to this job as a previewable item (safe display names, preserving server order).
    var previewableFiles: [PreviewableFile] {
        var seen: Set<String> = []
        return files.compactMap { item in
            guard seen.insert(item.path).inserted else { return nil }
            return PreviewableFile(name: item.name, path: item.path)
        }
    }

    /// Faces exceeding 0.50 mm, ordered worst-first (tie-breaking by fixed face order).
    var missedFaces: [(face: CadFace, mm: Double)] {
        let order = Dictionary(uniqueKeysWithValues: CadFace.allCases.enumerated().map { ($1, $0) })
        return perFaceMm
            .filter { $0.value > CadFaceStatus.goodThresholdMm }
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return (order[lhs.key] ?? 0) < (order[rhs.key] ?? 0)
            }
            .map { (face: $0.key, mm: $0.value) }
    }

    /// True when any face exceeds 0.50 mm or Studio graded the rebuild WARN or FAIL.
    var hasAccuracyIssues: Bool {
        if !missedFaces.isEmpty { return true }
        let normalized = grade?.uppercased()
        return normalized == "WARN" || normalized == "FAIL"
    }

    /// Pre-filled prompt hint listing worst-first missed faces, or a general accuracy hint on WARN/FAIL.
    var missedFaceHintText: String? {
        guard hasAccuracyIssues else { return nil }
        let missed = missedFaces
        if !missed.isEmpty {
            let summary = missed.map { "\($0.face.title) (\(String(format: "%.2f", $0.mm)) mm)" }.joined(separator: ", ")
            return "Focus on improving these sides that differed most from the scan: \(summary)."
        }
        if let distanceMm {
            return "Tighten overall fit to the scan (currently up to \(String(format: "%.2f", distanceMm)) mm off)."
        }
        return "Tighten overall fit and fine detail accuracy against the scan."
    }
}

/// Any artifact or render that can be inspected in-app before choosing to download or share it.
struct PreviewableFile: Identifiable, Equatable, Hashable {
    enum Kind: String, Equatable, Hashable {
        case image, text, mesh, pdf, other
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic"]
    static let textExtensions: Set<String> = [
        "md", "txt", "log", "json", "py", "scad", "sc", "step", "stp",
        "csv", "yaml", "yml", "xml", "html", "htm", "svg", "toml",
    ]

    let name: String
    let path: String
    var id: String { "\(path)#\(name)" }

    init(name: String, path: String) {
        self.name = Self.safeName(name)
        self.path = path
    }

    var extensionLower: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dot = trimmed.lastIndex(of: "."), dot < trimmed.index(before: trimmed.endIndex) else { return "" }
        return String(trimmed[trimmed.index(after: dot)...]).lowercased()
    }

    var kind: Kind { Self.inferKind(name: name) }
    var isPreviewable: Bool { kind != .other }

    var inlinePath: String { Self.inlinePreviewPath(for: path) }

    var badgeLabel: String {
        let ext = extensionLower
        return ext.isEmpty ? "FILE" : ext.uppercased()
    }

    var icon: String {
        switch kind {
        case .image: return "photo"
        case .text: return "doc.text"
        case .mesh: return "cube.transparent"
        case .pdf: return "doc.richtext"
        case .other: return "doc"
        }
    }

    static func inferKind(name: String) -> Kind {
        let base = safeName(name)
        guard let dot = base.lastIndex(of: "."), dot < base.index(before: base.endIndex) else { return .other }
        let ext = String(base[base.index(after: dot)...]).lowercased()
        if imageExtensions.contains(ext) { return .image }
        if textExtensions.contains(ext) { return .text }
        if ext == "stl" { return .mesh }
        if ext == "pdf" { return .pdf }
        return .other
    }

    static func inlinePreviewPath(for rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/api/") else { return "" }
        let parts = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let baseAndQuery = String(parts[0])
        let fragment = parts.count > 1 ? "#" + String(parts[1]) : ""
        if let qIndex = baseAndQuery.firstIndex(of: "?") {
            let query = baseAndQuery[baseAndQuery.index(after: qIndex)...]
            let params = query.split(separator: "&")
            if params.contains(where: { $0 == "inline=1" || $0 == "inline=true" }) {
                return trimmed
            }
            let sep = query.isEmpty ? "" : "&"
            return baseAndQuery + sep + "inline=1" + fragment
        }
        return baseAndQuery + "?inline=1" + fragment
    }

    static func safeName(_ raw: String) -> String {
        let leaf = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let trimmed = leaf.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return "File" }
        return trimmed.hasPrefix(".") ? String(trimmed.drop(while: { $0 == "." })).nonEmptyOr("File") : trimmed
    }
}

private extension String {
    func nonEmptyOr(_ fallback: String) -> String { isEmpty ? fallback : self }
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

/// Live state of a turntable auto-scan (automated multi-ring or Auto Turntable · Manual Arm).
struct AutoScanState: Equatable {
    enum Status: Equatable {
        case running
        case waitingForArm
        case completed
        case stopped
        case failed
        case stopFailed
        case other(String)

        init(raw: String) {
            switch raw {
            case "running": self = .running
            case "waiting_for_arm": self = .waitingForArm
            case "completed": self = .completed
            case "stopped": self = .stopped
            case "failed": self = .failed
            case "stop_failed": self = .stopFailed
            default: self = .other(raw)
            }
        }

        /// True while the camera should open and stay awake (actively spinning or paused for arm adjustment).
        var keepsCameraAwake: Bool {
            self == .running || self == .waitingForArm
        }
    }

    let status: Status
    let manualArm: Bool
    let autoReconstruct: Bool
    /// 1-based ring number for display.
    let ringIndex: Int
    /// Nil for open-ended manual-arm scans.
    let totalRings: Int?
    let ringCompletedShots: Int
    let shotsPerRing: Int
    let capturedPhotos: Int
    let nextSuggestedDeg: Double?
    let message: String?

    init?(_ json: JSON) {
        guard json.raw is [String: Any], let rawStatus = json["status"].string else { return nil }
        status = Status(raw: rawStatus)
        manualArm = json["manual_arm"].strictBool ?? false
        autoReconstruct = json["auto_reconstruct"].strictBool ?? false
        let rawRing = json["ring_index"].finiteInt ?? 1
        ringIndex = max(1, rawRing)
        if let total = json["total_rings"].finiteInt, total > 0 {
            totalRings = total
        } else {
            totalRings = nil
        }
        let shots = max(0, json["shots_per_ring"].finiteInt ?? 0)
        shotsPerRing = shots
        if let ringShots = json["ring_completed_shots"].finiteInt {
            ringCompletedShots = max(0, ringShots)
        } else if let totalCompleted = json["completed_shots"].finiteInt {
            let offset = shots > 0 ? max(0, (ringIndex - 1) * shots) : 0
            ringCompletedShots = max(0, totalCompleted - offset)
        } else {
            ringCompletedShots = 0
        }
        capturedPhotos = max(0, json["captured_photos"].finiteInt ?? 0)
        if let deg = json["next_suggested_deg"].finiteNumber, deg >= 0, deg <= 180 {
            nextSuggestedDeg = deg
        } else {
            nextSuggestedDeg = nil
        }
        message = json["message"].string
    }

    var isActive: Bool { status.keepsCameraAwake }

    var canBuildOnFinish: Bool {
        autoReconstruct && capturedPhotos >= ProjectDetail.fewestPhotos
    }

    var finishButtonTitle: String {
        canBuildOnFinish ? "Finish & Build" : "Finish Scan"
    }

    var armMoveGuidance: String {
        if let deg = nextSuggestedDeg {
            return "Move to ~\(Int(deg.rounded()))°, check framing, then start."
        }
        switch ringIndex {
        case 1: return "Move to ~40°, check framing, then start."
        case 2: return "Move to ~58°, check framing, then start."
        default: return "Adjust arm angle if needed, check framing, or finish."
        }
    }

    func runningSummary(includeTotal: Bool = true) -> String {
        let base = shotsPerRing > 0
            ? "Ring \(ringIndex) · \(ringCompletedShots)/\(shotsPerRing)"
            : "Ring \(ringIndex)"
        if includeTotal && ringIndex > 1 && capturedPhotos > 0 {
            return "\(base) · \(capturedPhotos) total"
        }
        return base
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

/// Plain-English guidance for Studio CAD capability refusals (e.g. default-OFF paired-device `allow_cad_exec`).
enum CadErrorGuidance {
    static let cadExecDisabledTitle = "CAD runs are turned off for this iPhone"
    static let cadExecDisabledMessage =
        "Open Studio on your Mac → Paired Devices → enable \"Allow CAD runs\" for this iPhone. Capturing photos, building scans, and viewing or stopping jobs continue to work."

    static func isCadExecutionDisabled(status: Int, detail: String?) -> Bool {
        guard status == 403 else { return false }
        let lower = (detail ?? "").lowercased()
        if lower.isEmpty { return true }
        return lower.contains("cad")
            || lower.contains("paired device")
            || lower.contains("allow_cad_exec")
            || lower.contains("off by default")
    }

    static func friendlyMessage(status: Int, detail: String?) -> String? {
        isCadExecutionDisabled(status: status, detail: detail) ? cadExecDisabledMessage : nil
    }
}
