// SPDX-License-Identifier: MPL-2.0
import Foundation

/// The value of one setting of an extension.
enum FieldValue: Equatable {
    case text(String)
    case number(Double)
    case flag(Bool)

    init?(_ json: JSON) {
        if let text = json.raw as? String {
            self = .text(text)
        } else if let number = json.raw as? NSNumber {
            let isFlag = CFGetTypeID(number) == CFBooleanGetTypeID()
            self = isFlag ? .flag(number.boolValue) : .number(number.doubleValue)
        } else {
            return nil
        }
    }

    var raw: Any {
        switch self {
        case .text(let text): return text
        case .number(let number): return number
        case .flag(let flag): return flag
        }
    }

    var text: String {
        switch self {
        case .text(let text): return text
        case .number(let number): return number == number.rounded() && abs(number) < 1e9 ? String(Int(number)) : String(number)
        case .flag(let flag): return flag ? "Yes" : "No"
        }
    }

    /// A number as people type it, with a point or a comma.
    static func typedNumber(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let number = Double(cleaned), number.isFinite else { return nil }
        return number
    }
}

/// A setting an extension asks for.
struct ExtensionField: Identifiable, Equatable {
    enum Kind: Equatable { case text, longText, number, toggle, choice([Choice]) }

    struct Choice: Equatable, Hashable {
        let value: String
        let title: String
    }

    let name: String
    let label: String
    let kind: Kind
    let standard: FieldValue?
    let placeholder: String
    var id: String { name }

    init?(_ json: JSON) {
        guard let name = json["name"].string else { return nil }
        self.name = name
        label = json["label"].string ?? name
        standard = FieldValue(json["default"])
        placeholder = json["placeholder"].string ?? ""
        switch json["type"].string {
        case "select":
            kind = .choice(json["options"].array.compactMap { option -> Choice? in
                if let value = FieldValue(option["value"]) {
                    return Choice(value: value.text, title: option["label"].string ?? value.text)
                }
                return FieldValue(option).map { Choice(value: $0.text, title: $0.text) }
            })
        case "textarea": kind = .longText
        case "number": kind = .number
        case "checkbox": kind = .toggle
        default: kind = .text
        }
    }
}

/// A program on the Mac that Studio can hand a finished model to.
struct StudioExtension: Identifiable, Equatable {
    let id: String
    let name: String
    let summary: String
    let isRunning: Bool
    let fields: [ExtensionField]

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        name = json["name"].string ?? id
        summary = json["description"].string ?? ""
        isRunning = json["connected"].bool
        fields = json["fields"].array.compactMap(ExtensionField.init)
    }
}

/// Extensions that run one after another. Each can use what the one before it made.
struct Pipeline: Identifiable, Equatable {
    struct Step: Identifiable, Equatable {
        let id: String
        let extensionId: String
        let label: String?
        let usesModel: Bool
        let settings: [String: FieldValue]
        /// Filled in by the step before. Anything typed there would be replaced.
        let filledIn: Set<String>

        func title(_ extensions: [StudioExtension]) -> String {
            label ?? extensions.first { $0.id == extensionId }?.name ?? extensionId
        }

        func value(of field: ExtensionField) -> FieldValue? { settings[field.name] ?? field.standard }
    }

    /// Nil for a ready-made pipeline that is not in Studio yet.
    let savedId: String?
    let name: String
    let summary: String
    let steps: [Step]
    /// When Studio starts it by itself, in a few words.
    let automatic: String?

    var id: String { savedId ?? Self.readyMadeId(name) }
    static func readyMadeId(_ name: String) -> String { "ready-made:" + name }

    init?(_ json: JSON) {
        guard let name = json["name"].string else { return nil }
        savedId = json["id"].string
        self.name = name
        summary = json["description"].string ?? ""
        switch json["trigger"]["type"].string {
        case "on_scan_complete": automatic = "Also starts when a 3D model is built"
        case "on_cad_complete": automatic = "Also starts when a CAD rebuild is done"
        default: automatic = nil
        }
        var steps: [Step] = []
        for (index, step) in json["steps"].array.enumerated() {
            guard let extensionId = step["extension_id"].string else { return nil }
            let settings = (step["fields"].raw as? [String: Any]) ?? [:]
            let mappings = step["input_mappings"].array.filter { $0["mode"].string != "artifact" }
            steps.append(Step(
                id: step["step_id"].string ?? "step_\(index + 1)",
                extensionId: extensionId,
                label: step["label"].string,
                usesModel: step["include_session_stl"].bool,
                settings: settings.compactMapValues { FieldValue(JSON($0)) },
                filledIn: Set(mappings.compactMap { $0["target_field"].string })
            ))
        }
        guard !steps.isEmpty else { return nil }
        self.steps = steps
    }

    /// Why it cannot run on this project now. Nil when it can.
    func blocker(project: ProjectDetail?, extensions: [StudioExtension]) -> String? {
        guard let project else { return "Open a project first." }
        for step in steps {
            guard let found = extensions.first(where: { $0.id == step.extensionId }) else {
                return "Add the extension \"\(step.title(extensions))\" in Studio on your Mac first."
            }
            if !found.isRunning { return "Start \"\(found.name)\" on your Mac first." }
        }
        if project.build.status == .running { return "Wait until the 3D model is built." }
        if steps.contains(where: \.usesModel) {
            guard let model = project.model else { return "Build the 3D model first." }
            if !model.hasRealSize { return "Set the real size of the model first." }
        }
        return nil
    }

    /// Settings changed for one run, by step and name. Numbers stay as typed until the run starts.
    typealias Changes = [String: [String: FieldValue]]

    /// The first setting that should be a number and is not.
    func wrongNumber(in changes: Changes, extensions: [StudioExtension]) -> String? {
        for step in steps {
            let fields = extensions.first { $0.id == step.extensionId }?.fields ?? []
            for field in fields where field.kind == .number {
                if case .text(let typed)? = changes[step.id]?[field.name], FieldValue.typedNumber(typed) == nil {
                    return field.label
                }
            }
        }
        return nil
    }

    /// What to send to Studio for these changes.
    func fieldsByStep(_ changes: Changes, extensions: [StudioExtension]) -> [String: [String: Any]] {
        var result: [String: [String: Any]] = [:]
        for step in steps {
            guard let changed = changes[step.id], !changed.isEmpty else { continue }
            let fields = extensions.first { $0.id == step.extensionId }?.fields ?? []
            let numbers = Set(fields.filter { $0.kind == .number }.map(\.name))
            var sent: [String: Any] = [:]
            for (name, value) in changed {
                if numbers.contains(name), case .text(let typed) = value {
                    sent[name] = FieldValue.typedNumber(typed)
                } else {
                    sent[name] = value.raw
                }
            }
            result[step.id] = sent
        }
        return result
    }
}

/// One run of a pipeline on a project.
struct PipelineRun: Identifiable, Equatable {
    enum Status: Equatable { case running, needsAnswer, completed, failed, interrupted }

    struct File: Identifiable, Equatable {
        let path: String
        let name: String
        var id: String { path }
    }

    struct Step: Identifiable, Equatable {
        enum Status: Equatable { case waiting, running, needsAnswer, completed, failed, skipped }

        let id: Int
        let extensionId: String
        let label: String?
        let status: Status
        let message: String?
        let question: String
        /// Made by this step. Files it was only handed by the step before are left out.
        let files: [File]

        init(_ json: JSON, index: Int) {
            id = index
            extensionId = json["extension_id"].string ?? ""
            // Studio repeats the id when the step has no name of its own.
            let label = json["label"].string
            self.label = label == extensionId ? nil : label
            switch json["status"].string {
            case "running": status = .running
            case "waiting_input": status = .needsAnswer
            case "completed": status = .completed
            case "failed": status = .failed
            case "skipped": status = .skipped
            default: status = .waiting
            }
            let message = json["message"].string
            if status == .skipped, message?.contains("ended with status") == true {
                self.message = "Not run, because the step before it did not finish."
            } else {
                self.message = message
            }
            let asked = json["open_questions"].array.compactMap(\.string)
            let found = (json["failures"].array + json["warnings"].array).compactMap(\.string)
            let question = asked.isEmpty ? found : asked
            self.question = question.isEmpty ? (message ?? "This step needs your decision.") : question.joined(separator: "\n")

            let handed = Set(json["inputs_sent"]["artifacts_in_names"].array.compactMap(\.string))
            files = json["artifacts"].array.compactMap { artifact -> File? in
                guard let path = artifact["proxy_url"].string, let name = artifact["name"].string,
                      !handed.contains(name) else { return nil }
                return File(path: path, name: PipelineRun.safeName(name))
            }
        }

        func title(_ extensions: [StudioExtension]) -> String {
            label ?? extensions.first { $0.id == extensionId }?.name ?? extensionId
        }
    }

    let id: String
    let projectId: String?
    let name: String
    private(set) var status: Status
    let createdAt: Date?
    /// As Studio wrote it. Changes with every step.
    let updated: String
    let steps: [Step]
    let pausedStep: Int?

    var isActive: Bool { status == .running }
    var question: Step? { status == .needsAnswer ? steps.first { $0.id == pausedStep } : nil }

    /// A step may take five minutes. A run that says nothing for longer was cut off by Studio closing.
    static let longestSilence: TimeInterval = 10 * 60
    /// The Mac's clock may be in another time zone, so its times only tell after a day.
    private static let longestAge: TimeInterval = 26 * 60 * 60

    /// For a run this phone has watched without any news for `longestSilence`.
    var cutOff: PipelineRun {
        var run = self
        if run.status == .running { run.status = .interrupted }
        return run
    }

    init?(_ json: JSON, now: Date = Date()) {
        guard let id = json["run_id"].string else { return nil }
        self.id = id
        projectId = json["session_id"].string
        name = json["pipeline_name"].string ?? "Pipeline"
        createdAt = json["created_at"].string.flatMap(StudioDate.parse)
        updated = json["updated_at"].string ?? ""
        steps = json["step_results"].array.enumerated().map { Step($0.element, index: $0.offset) }
        pausedStep = json["paused_step_index"].int
        switch json["status"].string {
        case "running", "queued":
            let silence = StudioDate.parse(updated).map { now.timeIntervalSince($0) } ?? 0
            status = silence > Self.longestAge ? .interrupted : .running
        case "waiting_input": status = .needsAnswer
        case "completed": status = .completed
        default: status = .failed
        }
    }

    var title: String {
        switch status {
        case .running:
            let step = min(steps.count, (steps.firstIndex { $0.status == .running } ?? 0) + 1)
            return steps.count > 1 ? "Running step \(step) of \(steps.count)" : "Running"
        case .needsAnswer: return "Needs your decision"
        case .completed: return "Done"
        case .failed: return "Did not finish"
        case .interrupted: return "Studio closed during this run"
        }
    }

    /// Names come from extensions. Never let one point outside the folder it is saved in.
    static func safeName(_ name: String) -> String {
        let last = name.split(whereSeparator: { $0 == "/" || $0 == "\\" || $0 == ":" }).last.map(String.init) ?? ""
        let kept = last.filter { !$0.isNewline && $0 != "\0" }.drop { $0 == "." }
        return kept.isEmpty ? "File" : String(kept.suffix(120))
    }
}

/// The pipelines Studio offers as templates in its own window, with the same names and settings.
enum ReadyMadePipelines {
    /// Only those whose extensions are installed, and that are not in Studio already.
    static func offered(saved: [Pipeline], extensions: [StudioExtension]) -> [Pipeline] {
        let known = Set(extensions.map(\.id))
        let names = Set(saved.map(\.name))
        return all.filter { pipeline in
            !names.contains(pipeline.name) && pipeline.steps.allSatisfy { known.contains($0.extensionId) }
        }
    }

    /// What to send to Studio to save one.
    static func body(named name: String) -> [String: Any]? {
        JSON(data: Data(source.utf8)).array.first { $0["name"].string == name }?.raw as? [String: Any]
    }

    static let all: [Pipeline] = JSON(data: Data(source.utf8)).array.compactMap(Pipeline.init)

    private static let source = """
    [
      {
        "name": "DFM Audit → Cost Quote → Bambu Slicer",
        "description": "Inspect printability, calculate unit cost & margin, then stage in Bambu Studio / Slicer",
        "trigger": {"type": "manual"},
        "steps": [
          {"step_id": "step_1", "extension_id": "dfm-inspector", "trigger_on": "pipeline_start",
           "include_session_stl": true, "forward_upstream_artifacts": false, "promote_upstream_mesh": false,
           "fields": {"process": "FDM 3D Printing", "overhang_limit_deg": 50, "min_wall_mm": 0.8, "require_signoff_on_warn": false}},
          {"step_id": "step_2", "extension_id": "cost-estimator", "trigger_on": "prev_artifact_ready", "include_session_stl": false,
           "fields": {"process": "FDM 3D Printing", "material": "PETG", "batch_qty": 10, "target_margin_pct": 60},
           "input_mappings": [{"source": "prev.outputs.summary_text", "target_field": "notes", "mode": "field"}]},
          {"step_id": "step_3", "extension_id": "bambu-studio", "trigger_on": "prev_artifact_ready", "include_session_stl": false,
           "fields": {"slicer": "auto", "action": "open_in_slicer", "material": "PETG"},
           "input_mappings": [{"source": "prev.outputs.quote_summary", "target_field": "notes", "mode": "field"}]}
        ]
      },
      {
        "name": "DFM Audit → Batch Nesting (.3mf) → Bambu Slicer",
        "description": "Verify DFM, nest a multi-copy production .3mf plate & Job Traveler, then open the full nested plate in Slicer",
        "trigger": {"type": "manual"},
        "steps": [
          {"step_id": "step_1", "extension_id": "dfm-inspector", "trigger_on": "pipeline_start",
           "include_session_stl": true, "forward_upstream_artifacts": false, "promote_upstream_mesh": false,
           "fields": {"process": "FDM 3D Printing", "overhang_limit_deg": 50, "min_wall_mm": 0.8, "require_signoff_on_warn": false}},
          {"step_id": "step_2", "extension_id": "production-batch", "trigger_on": "prev_artifact_ready", "include_session_stl": false,
           "fields": {"batch_qty": 12, "part_spacing_mm": 6, "bed_margin_mm": 8, "qc_tolerance_mm": 0.2, "lot_prefix": "LOT"},
           "input_mappings": [{"source": "prev.outputs.summary_text", "target_field": "notes", "mode": "field"}]},
          {"step_id": "step_3", "extension_id": "bambu-studio", "trigger_on": "prev_artifact_ready", "include_session_stl": false,
           "fields": {"slicer": "auto", "action": "open_in_slicer", "material": "PETG"},
           "input_mappings": [{"source": "prev.outputs.batch_summary", "target_field": "notes", "mode": "field"}]}
        ]
      },
      {
        "name": "CNC DFM → Stock & 2D DXF Prep → CNC Cost Quote",
        "description": "Audit 3-axis CNC undercuts, generate billet stock + 2D DXF/SVG blueprint, and calculate CNC machining quote",
        "trigger": {"type": "manual"},
        "steps": [
          {"step_id": "step_1", "extension_id": "dfm-inspector", "trigger_on": "pipeline_start",
           "include_session_stl": true, "forward_upstream_artifacts": false, "promote_upstream_mesh": false,
           "fields": {"process": "3-Axis CNC Milling", "overhang_limit_deg": 45, "min_wall_mm": 1.0, "require_signoff_on_warn": false}},
          {"step_id": "step_2", "extension_id": "cnc-cam-prep", "trigger_on": "prev_artifact_ready", "include_session_stl": false,
           "fields": {"stock_material": "6061-T6 Aluminum", "xy_allowance_mm": 3, "z_facing_mm": 1.5, "slice_height_pct": 50},
           "input_mappings": [{"source": "prev.outputs.summary_text", "target_field": "notes", "mode": "field"}]},
          {"step_id": "step_3", "extension_id": "cost-estimator", "trigger_on": "prev_artifact_ready", "include_session_stl": false,
           "fields": {"process": "3-Axis CNC Milling", "material": "6061-T6 Aluminum (CNC)", "batch_qty": 10, "machine_rate_usd_hr": 75, "target_margin_pct": 55},
           "input_mappings": [{"source": "prev.outputs.cam_summary", "target_field": "notes", "mode": "field"}]}
        ]
      }
    ]
    """
}
