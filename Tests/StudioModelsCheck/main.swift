// SPDX-License-Identifier: MPL-2.0
// Checks how the app reads Studio's replies, decides the next step and reads 3D models.
// Run: swiftc Sources/StudioModels.swift Sources/STLMesh.swift Tests/StudioModelsCheck/main.swift -o /tmp/check && /tmp/check
import Foundation
import simd

var failures = 0
func check(_ condition: Bool, _ what: String) {
    print("\(condition ? "ok  " : "FAIL") \(what)")
    if !condition { failures += 1 }
}

func json(_ text: String) -> JSON { JSON(data: Data(text.utf8)) }

func project(
    sharp: Int = 0, blurry: Int = 0, markers: Int = 0, build: String = "idle", extra: String = ""
) -> ProjectDetail {
    let frames = (0..<(sharp + blurry)).map { index in
        """
        {"id":"f\(index)","thumb_url":"/api/t\(index)","analysis":{"verdict":"\(index < sharp ? "warn" : "reject")",\
        "pose":{"detected_markers":\(markers)},"warnings":[]}}
        """
    }.joined(separator: ",")
    return ProjectDetail(json("""
    {"id":"scan_1","name":"Part","frames":[\(frames)],"reconstruction":{"status":"\(build)"}\(extra.isEmpty ? "" : "," + extra)}
    """))!
}

// MARK: Missing and unexpected values
check(ProjectDetail(json("{}")) == nil, "a project without an id is refused")
check(ProjectSummary(json(#"{"id":"a","name":null,"frame_count":null}"#))?.name == "Untitled project", "null values get a fallback")
check(JSON(data: Data("not json".utf8)).array.isEmpty, "text that is not JSON reads as nothing")

// MARK: Photos and next step
check(NextStep.of(project()) == .takePhotos, "an empty project asks for photos")
check(!project(sharp: 5, blurry: 20).canBuild, "blurry photos do not count towards the six needed")
check(project(sharp: 6).canBuild, "six sharp photos are enough to build")
check(!project(sharp: 30, build: "running").canBuild, "no second build while one is running")
check(NextStep.of(project(sharp: 30)) == .build, "enough photos: build next")
check(NextStep.of(project(sharp: 30, build: "running")) == .waitForBuild, "a running build comes first")
check(!project(sharp: 3, markers: 1).usesMat && project(sharp: 3, markers: 2).usesMat, "the mat counts with two markers in three photos")

// MARK: Size
let dims = #""dimensions_mm":{"x":10,"y":20,"z":30.06}"#
let best = #""pipeline_handoff":{"best_stl":{"url":"/api/x.stl","source":"cad_cleanup"},"dimensions_mm":{"x":1,"y":2,"z":3}}"#
let unsized = project(sharp: 30, extra: #""metrology":{"calibrated":false,\#(dims)}"#)
check(NextStep.of(unsized) == .setSize, "a model without its real size asks for it")
let sized = project(sharp: 30, extra: #""metrology":{"calibrated":true,\#(dims)},"cad_cleanup":{"ok":true},\#(best)"#)
check(NextStep.of(sized) == .useModel, "a sized model is ready to use")
check(sized.model?.size?.text == "10.0 × 20.0 × 30.1 mm", "sizes are shown with one decimal")
check(sized.files.map(\.kind) == [.scan, .cleaned] && sized.bestFile?.kind == .cleaned, "cleaned model is listed and preferred")
let editedBest = #""pipeline_handoff":{"best_stl":{"url":"/api/edited.stl","source":"mesh_edit"}}"#
let edited = project(extra: #""metrology":{"calibrated":true,\#(dims)},"cad_cleanup":{"ok":true},\#(editedBest)"#)
check(edited.files.map(\.kind) == [.scan, .cleaned, .edited] && edited.bestFile == ModelFile(kind: .edited, path: "/api/edited.stl"),
      "an edited model is its own version, not the scan")
check(edited.files.first?.path.hasSuffix("calibrated_part_mm.stl") == true, "the original scan stays available next to it")
for kind in [ModelFile.Kind.scan, .stitched, .cleaned, .edited, .cad] {
    check(["scan", "stitched", "cleaned", "edited", "cad"].contains(kind.rawValue), "Studio knows the version \(kind.rawValue)")
}
check(ModelFile.Kind(source: "something_new") == nil, "an unknown source is not taken for a version")
let imported = project(extra: #""metrology":{"calibrated":false,"calibration_method":"imported_mesh_native_units",\#(dims)}"#)
check(imported.model?.hasRealSize == true, "an imported mesh already has its size")
check(unsized.modelVersion != sized.modelVersion, "a changed model gets another version")
check(sized.modelVersion == project(sharp: 31, extra: #""metrology":{"calibrated":true,\#(dims)},"cad_cleanup":{"ok":true},\#(best)"#).modelVersion,
      "new photos alone do not reload the model")

// MARK: CAD results
func job(_ status: String, _ extra: String = "") -> CadJob {
    CadJob(json(#"{"id":"cad_1","scan_id":"scan_1","status":"\#(status)"\#(extra.isEmpty ? "" : "," + extra)}"#))!
}
let cadFiles = #""promoted":true,"artifacts":[{"name":"rebuilt_cad_mm.step","url":"/api/a.step"},{"name":"rebuilt_cad_mm.stl","url":"/api/a.stl"}]"#
let accepted = project(extra: #""metrology":{"calibrated":true,\#(dims)},"cad_rebuild":{"promoted":true,"job_id":"cad_1"}"#)
check(job("completed", cadFiles).isUsable(in: accepted), "an accepted CAD model can be shared")
check(!job("completed", cadFiles).isUsable(in: sized), "after a resize the old CAD file is not offered")
check(!job("failed").isUsable(in: accepted), "a failed job is not offered")
func rebuilt(_ files: String) -> String? {
    project(extra: #""metrology":{"calibrated":true,\#(dims)},"cad_rebuild":{"promoted":true,"job_id":"cad_0","promoted_files":\#(files)}"#).stepPath
}
let step = "/api/sessions/scan_1/artifacts/rebuilt_cad_mm.step"
check(rebuilt(#"["rebuilt_cad_mm.step"]"#) == step, "the accepted STEP file is found")
check(rebuilt(#"{"rebuilt_cad_mm.step":"/x"}"#) == step, "also when an outside agent made it")
check(rebuilt("[]") == nil, "no STEP file, none offered")
for state in ["running", "queued", "waiting_input"] { check(job(state).isActive, "\(state) keeps being followed") }
for state in ["completed", "failed", "cancelled", "interrupted", "handoff_ready", "something_new"] {
    check(!job(state).isActive && !job(state).title.isEmpty, "\(state) ends the waiting and has a title")
}
check(job("failed", #""error":"CAD rebuild failed QA (Grade=FAIL)""#).problemText?.contains("Grade") == false, "check names are not shown to users")

// MARK: CAD context & per-face accuracy
let defaultCtx = CadContext()
check(defaultCtx.isDefault && defaultCtx.requestPayload() == nil, "default CAD context is omitted from the request payload")
check(defaultCtx.drawerSummary == "Optional", "empty CAD context drawer summary says Optional")

let customCtx = CadContext(
    rebuildGoal: .functionalReplacement,
    featureFlags: [.symmetricLR, .keepVentsLouvers],
    criticalMeasurements: [.init(feature: "M4 bore", mm: 4.2)],
    partFunction: "  Mounts to DIN rail  "
)
check(!customCtx.isDefault && customCtx.drawerSummary == "2 flags · 1 dim · 1 note", "active CAD context summarizes flags, dims, and note")
let flagsAndDimOnly = CadContext(
    featureFlags: [.keepVentsLouvers, .flatBaseForPrinting],
    criticalMeasurements: [.init(feature: "Wall thickness", mm: 2.5)]
)
check(flagsAndDimOnly.drawerSummary == "2 flags · 1 dim", "drawer summary matches compact flags + dim format")
if let payload = customCtx.requestPayload() {
    check(payload["rebuild_goal"] as? String == "functional_replacement", "rebuild_goal serializes canonical key")
    check((payload["feature_flags"] as? [String]) == ["keep_vents_louvers", "symmetric_lr"], "feature_flags serialize in canonical order")
    let dimsPayload = payload["critical_measurements"] as? [[String: Any]] ?? []
    check(dimsPayload.count == 1 && dimsPayload[0]["feature"] as? String == "M4 bore" && dimsPayload[0]["mm"] as? Double == 4.2,
          "critical_measurements serialize feature and mm")
    check(payload["part_function"] as? String == "Mounts to DIN rail", "part_function is trimmed")
} else {
    check(false, "non-default CAD context produces a payload")
}

let longFunction = String(repeating: "a", count: 450)
check(CadContext(partFunction: longFunction).partFunction.count == 400, "part_function is capped at 400 characters")

let blankRow = CadContext.MeasurementDraft(feature: "  ", mmText: "")
check(blankRow.isBlank && blankRow.validationError == nil && blankRow.resolved == nil, "blank caliper row is dropped without error")
let halfRowA = CadContext.MeasurementDraft(feature: "Hole", mmText: "")
let halfRowB = CadContext.MeasurementDraft(feature: "", mmText: "5.5")
check(halfRowA.validationError != nil && halfRowB.validationError != nil, "half-filled caliper rows fail validation")
check(CadContext.MeasurementDraft(feature: "Too small", mmText: "0.05").validationError != nil, "measurement below 0.1 mm is rejected")
check(CadContext.MeasurementDraft(feature: "Too big", mmText: "5000.1").validationError != nil, "measurement above 5000 mm is rejected")
let commaRow = CadContext.MeasurementDraft(feature: "Slot width", mmText: "12,5")
check(commaRow.validationError == nil && commaRow.resolved == .init(feature: "Slot width", mm: 12.5), "comma decimal caliper input is accepted")

let lastCtxJson = """
"last_cad_context":{
  "rebuild_goal":"fit_dummy",
  "feature_flags":["ignore_logos_text","unknown_future_flag","flat_base_for_printing"],
  "critical_measurements":[
    {"feature":"Outer width","mm":42.5},
    {"feature":"Bad bool","mm":true},
    {"feature":"Too small","mm":0.01},
    {"feature":"","mm":10}
  ],
  "part_function":"  Enclosure lid  "
}
"""
let withLastCtx = project(extra: lastCtxJson)
check(withLastCtx.lastCadContext?.rebuildGoal == .fitDummy, "session.last_cad_context decodes rebuild_goal")
check(withLastCtx.lastCadContext?.featureFlags == [.ignoreLogosText, .flatBaseForPrinting], "unknown feature flags are ignored safely")
check(withLastCtx.lastCadContext?.criticalMeasurements == [.init(feature: "Outer width", mm: 42.5)], "invalid measurements are filtered on decode")
check(withLastCtx.lastCadContext?.partFunction == "Enclosure lid", "last_cad_context trims part_function")
check(project().lastCadContext == nil, "project without last_cad_context decodes nil")
check(withLastCtx != project(), "ProjectDetail equality tracks lastCadContext")

check(CadFaceStatus.of(0.50) == .good && CadFaceStatus.of(0.51) == .warn, "0.50 mm is good, above 0.50 mm is warn")
check(CadFaceStatus.of(1.50) == .warn && CadFaceStatus.of(1.51) == .miss, "1.50 mm is warn, above 1.50 mm is miss")
check(CadFaceStatus.of(nil) == .missing, "nil face value is missing")

let jobNoFaces = job("completed", #""deviation":{"grade":"PASS","p95_mm":0.3}"#)
check(jobNoFaces.perFaceMm.isEmpty && !jobNoFaces.hasAccuracyIssues && jobNoFaces.missedFaceHintText == nil,
      "PASS job without per_face_mm has no accuracy strip or issues")

let jobAllNullFaces = job("completed", #""deviation":{"grade":"PASS","per_face_mm":{"top":null,"bottom":true}}"#)
check(jobAllNullFaces.perFaceMm.isEmpty, "all-null or boolean per_face_mm entries leave strip empty")

let jobMixedFaces = job("completed", #""deviation":{"grade":"WARN","p95_mm":1.8,"per_face_mm":{"top":0.42,"bottom":null,"front":1.50,"back":2.15,"left":0.85,"right":0.50}}"#)
check(jobMixedFaces.perFaceMm.count == 5 && jobMixedFaces.perFaceMm[.bottom] == nil, "per_face_mm decodes numeric faces and omits nil")
check(jobMixedFaces.missedFaces.map(\.face) == [.back, .front, .left], "missed faces are ordered worst-first above 0.50 mm")
check(jobMixedFaces.hasAccuracyIssues, "faces above 0.50 mm flag accuracy issues")
check(jobMixedFaces.missedFaceHintText?.contains("Back (2.15 mm), Front (1.50 mm), Left (0.85 mm)") == true,
      "missed-face hint lists worst-first missed faces")

let jobFailNoFaces = job("failed", #""deviation":{"grade":"FAIL","p95_mm":2.4}"#)
check(jobFailNoFaces.perFaceMm.isEmpty && jobFailNoFaces.hasAccuracyIssues && jobFailNoFaces.missedFaceHintText != nil,
      "FAIL job without per_face_mm still offers fallback missed-face hint")
check(jobMixedFaces != jobNoFaces, "CadJob equality tracks perFaceMm and grade")

// MARK: CAD setup
func setup(_ provider: String, kind: String = "cloud", key: Bool = true, exec: Bool = false, url: String = "", configured: Bool = true) -> CadPlan {
    CadSetup(json("""
    {"configured":\(configured),"code_exec_enabled":\(exec),
     "config":{"ai_provider":"\(provider)","model":"m","cad_adapter":"c","base_url":"\(url)","api_key_configured":\(key)},
     "providers":[{"id":"\(provider)","name":"AI","kind":"\(kind)","requires_api_key":\(kind == "cloud")}],
     "cad_adapters":[{"id":"c","name":"CAD","available":true,"requires_code_exec_opt_in":\(provider == "external_agent")}]}
    """)).plan()
}
check(setup("gemini").problem == nil && !setup("gemini").isLocal, "a cloud AI can start, and is named as one")
check(setup("gemini", key: false).problem != nil, "a missing key is explained")
check(setup("gemini", configured: false).problem != nil, "no setup is explained")
check(setup("claude", kind: "harness").problem != nil, "running programs needs consent on the Mac")
check(setup("claude", kind: "harness", exec: true).problem == nil, "with consent it can start")
check(setup("ollama", kind: "local", url: "http://127.0.0.1:11434").isLocal, "an AI on the Mac is local")
check(!setup("ollama", kind: "local", url: "http://127.0.0.1.example.com").isLocal, "a similar host name is not local")
check(setup("external_agent", kind: "agent").problem == nil, "hand-off needs no consent")

// MARK: Choosing the AI
let studioCad = """
{"configured":true,"code_exec_enabled":false,
 "config":{"ai_provider":"ollama","model":"qwen3.5:9b","cad_adapter":"fusion","base_url":"http://127.0.0.1:11434","api_key_configured":false},
 "providers":[
  {"id":"ollama","name":"Ollama","kind":"local","default_model":"big","models":["big"],"default_base_url":"http://127.0.0.1:11434","compatible_adapters":["openscad","solidcraft"]},
  {"id":"gemini","name":"Gemini","kind":"cloud","requires_api_key":true,"default_model":"g1","models":["g1","g2"],"default_base_url":"https://example.com","compatible_adapters":["openscad"]},
  {"id":"claude_code","name":"Claude Code","kind":"harness","default_model":"sonnet","models":["sonnet"],"detected":false},
  {"id":"external_agent","name":"Agent","kind":"external","default_model":"a","models":["a"],"detected":false}],
 "cad_adapters":[{"id":"fusion","name":"Fusion","available":true},{"id":"openscad","name":"OpenSCAD","available":true},
  {"id":"solidcraft","name":"SolidCraft","available":false}]}
"""
let cad = CadSetup(json(studioCad))
check(cad.plan().provider?.id == "ollama" && cad.plan().model == "qwen3.5:9b" && cad.plan().isLocal, "without a choice, Studio's own is used")
check(cad.plan().cadApp?.id == "openscad" && cad.plan().problem == nil, "a CAD app the AI cannot use is replaced by one it can")
let gemini = cad.plan(.init(provider: "gemini"))
check(gemini.needsKey && gemini.problem != nil && gemini.model == "g1" && !gemini.isLocal, "another cloud AI asks for its key")
check(cad.plan(.init(provider: "gemini", model: "g2")).model == "g2", "its model can be chosen")
check(cad.plan(.init(model: "x")).model == "qwen3.5:9b", "a model is never given to an AI it was not chosen for")
check(cad.plan(.init(provider: "gone", model: "x")).model == "qwen3.5:9b", "a choice that no longer exists is forgotten")
check(cad.plan(.init(provider: "claude_code")).problem?.contains("not found") == true, "a missing program is explained")
check(cad.plan(.init(provider: "external_agent")).problem == nil, "an agent can always be waited for")
let withKey = studioCad.replacingOccurrences(of: #""ai_provider":"ollama""#, with: #""ai_provider":"gemini""#)
    .replacingOccurrences(of: #""api_key_configured":false"#, with: #""api_key_configured":true"#)
check(CadSetup(json(withKey)).plan().problem == nil, "the saved key is used for the AI it belongs to")
let ollamaOn = CadSetup(json(studioCad), local: json(#"{"ollama":{"online":true,"models":["small"]}}"#))
check(ollamaOn.models(of: ollamaOn.providers[0]) == ["qwen3.5:9b", "small"], "only models on the Mac are offered, and the one in use")
let ollamaOff = CadSetup(json(studioCad), local: json(#"{"ollama":{"online":false,"models":[]}}"#))
check(ollamaOff.plan().problem?.contains("not running") == true, "a stopped AI is explained")

// MARK: Pipelines
let inspector = #"{"id":"dfm-inspector","name":"Inspector","connected":true,"fields":[{"name":"process","type":"select","options":["FDM",{"value":"cnc","label":"CNC"}],"default":"FDM"},{"name":"wall","label":"Wall","type":"number","default":0.8},{"name":"strict","type":"checkbox","default":false},{"name":"notes","type":"textarea"}]}"#
let quoteStep = #"{"id":"cost-estimator","name":"Quote","connected":false}"#
let bothOff: [StudioExtension] = [StudioExtension(json(inspector))!, StudioExtension(json(quoteStep))!]
let bothOn: [StudioExtension] = [bothOff[0], StudioExtension(json(quoteStep.replacingOccurrences(of: "false", with: "true")))!]
let choices: [ExtensionField.Choice] = [.init(value: "FDM", title: "FDM"), .init(value: "cnc", title: "CNC")]
let kinds: [ExtensionField.Kind] = [.choice(choices), .number, .toggle, .longText]
check(bothOff[0].fields.map(\.kind) == kinds, "settings of an extension are read")
check(bothOff[0].fields[2].standard == .flag(false) && bothOff[0].fields[1].standard == .number(0.8), "a switch is not mistaken for a number")

let pipeline = Pipeline(json("""
{"id":"p1","name":"Check and quote","trigger":{"type":"manual"},"steps":[
 {"step_id":"a","extension_id":"dfm-inspector","label":"","include_session_stl":true,"fields":{"wall":1.2}},
 {"step_id":"b","extension_id":"cost-estimator","include_session_stl":false,"input_mappings":[{"source":"prev.message","target_field":"notes","mode":"field"}]}]}
"""))!
check(pipeline.steps[0].title(bothOn) == "Inspector" && pipeline.steps[1].filledIn == ["notes"], "steps are named, and filled-in settings known")
check(pipeline.steps[0].value(of: bothOn[0].fields[1]) == .number(1.2), "the pipeline's own setting wins")
let scanSized = project(extra: #""metrology":{"calibrated":true,\#(dims)}"#)
let scanUnsized = project(extra: #""metrology":{"calibrated":false,\#(dims)}"#)
let scanBuilding = project(build: "running", extra: #""metrology":{"calibrated":true,\#(dims)}"#)
check(pipeline.blocker(project: scanSized, extensions: bothOn) == nil, "a finished model can run")
check(pipeline.blocker(project: scanUnsized, extensions: bothOn)?.contains("real size") == true, "a model without its real size cannot")
check(pipeline.blocker(project: project(), extensions: bothOn)?.contains("Build") == true, "nor a project without a model")
check(pipeline.blocker(project: scanBuilding, extensions: bothOn)?.contains("Wait") == true, "nor while a new one is built")
check(pipeline.blocker(project: scanSized, extensions: bothOff)?.contains("Quote") == true, "a stopped extension is named")
check(pipeline.blocker(project: scanSized, extensions: [])?.contains("Add") == true, "a missing one too")

let typed: Pipeline.Changes = ["a": ["wall": .text("1,5"), "strict": .flag(true)], "b": [:]]
check(pipeline.wrongNumber(in: typed, extensions: bothOn) == nil, "a comma is fine in a number")
check(pipeline.wrongNumber(in: ["a": ["wall": .text("thick")]], extensions: bothOn) == "Wall", "a word is not")
let sent = pipeline.fieldsByStep(typed, extensions: bothOn)
check(sent.count == 1 && sent["a"]?["wall"] as? Double == 1.5 && sent["a"]?["strict"] as? Bool == true, "only changes are sent, numbers as numbers")

check(ReadyMadePipelines.all.count == 3, "the ready-made pipelines are valid")
for ready in ReadyMadePipelines.all {
    check(ready.savedId == nil && ready.steps.count == 3 && ReadyMadePipelines.body(named: ready.name) != nil, "\(ready.name) can be saved")
}
check(ReadyMadePipelines.offered(saved: [], extensions: bothOn).isEmpty, "not offered without its extensions")
let installed = ["dfm-inspector", "cost-estimator", "bambu-studio"].compactMap { StudioExtension(json("{\"id\":\"\($0)\"}")) }
let offered = ReadyMadePipelines.offered(saved: [], extensions: installed)
check(offered.count == 1, "offered once its extensions are there")
check(ReadyMadePipelines.offered(saved: offered, extensions: installed).isEmpty, "not offered twice")

let runStart = StudioDate.parse("2026-12-17T10:00:00")!
func pipelineRun(_ status: String, _ rest: String = "", after seconds: TimeInterval = 5, steps: String = "") -> PipelineRun {
    PipelineRun(json("""
    {"run_id":"r","session_id":"s","pipeline_name":"P","status":"\(status)","updated_at":"2026-12-17T10:00:00","step_results":[\(steps)]\(rest)}
    """), now: runStart.addingTimeInterval(seconds))!
}
check(pipelineRun("running").isActive, "a run is followed")
check(pipelineRun("running", after: 12 * 3600).isActive, "a Mac in another time zone does not end it")
check(pipelineRun("running", after: 48 * 3600).status == .interrupted, "a run Studio forgot is not followed for ever")
check(pipelineRun("running").cutOff.status == .interrupted && pipelineRun("completed").cutOff.status == .completed, "only a running one is cut off")
check(pipelineRun("waiting_input", after: 3600).status == .needsAnswer, "a question can wait")
let files = #""inputs_sent":{"artifacts_in_names":["old.stl"]},"artifacts":[{"name":"old.stl","proxy_url":"/api/x/old.stl"},{"name":"../../new.txt","proxy_url":"/api/x/new.txt"},{"name":"nowhere"}]"#
let steps = #"{"extension_id":"dfm-inspector","label":"dfm-inspector","status":"waiting_input","message":"m","open_questions":["Thin wall. Go on?"],\#(files)},{"extension_id":"q","status":"skipped","message":"Skipped because previous step 'a' ended with status 'failed'"}"#
let paused = pipelineRun("waiting_input", #","paused_step_index":0"#, steps: steps)
check(paused.question?.question == "Thin wall. Go on?" && paused.question?.title(bothOn) == "Inspector", "the question is shown")
check(paused.steps[0].files == [.init(path: "/api/x/new.txt", name: "new.txt")], "only new files, with safe names")
check(paused.steps[1].message?.contains("'a'") == false, "ids are not shown to users")
for (name, safe) in [("..", "File"), ("", "File"), ("a/b\\c.txt", "c.txt"), (".hidden", "hidden")] {
    check(PipelineRun.safeName(name) == safe, "\"\(name)\" is saved as \(safe)")
}

// MARK: Typed sizes
check(UserNumber.millimetres("12.5") == 12.5 && UserNumber.millimetres(" 12,5 ") == 12.5, "point and comma both work")
for bad in ["", "0", "-3", "abc", "1.2.3", "nan", "inf", "99999"] { check(UserNumber.millimetres(bad) == nil, "\"\(bad)\" is refused") }

// MARK: 3D models
func binarySTL(_ corners: [Float], header: String = "") -> Data {
    var data = Data(header.utf8.prefix(80))
    data.append(Data(count: 80 - data.count))
    withUnsafeBytes(of: UInt32(corners.count / 9).littleEndian) { data.append(contentsOf: $0) }
    for start in stride(from: 0, to: corners.count, by: 9) {
        data.append(Data(count: 12))
        for value in corners[start..<start + 9] { withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
        data.append(Data(count: 2))
    }
    return data
}
let triangle: [Float] = [0, 0, 0, 10, 0, 0, 0, 20, 0]
let mesh = try STLMesh(data: binarySTL(triangle, header: "solid but binary"))
check(mesh.triangleCount == 1 && mesh.high.y == 20 && mesh.normals[0].z == 1, "binary models are read, even when they start with \"solid\"")
let text = "solid a\n facet normal 0 0 1\n  outer loop\n   vertex 0 0 0\n   vertex 1.5e1 0 0\n   vertex 0 2 0\n  endloop\n endfacet\nendsolid a\n"
check(try STLMesh(data: Data(text.utf8)).high.x == 15, "text models are read")
for (name, data) in [
    ("an empty file", Data()), ("an error page", Data("<html>no</html>".utf8)),
    ("half a download", binarySTL(triangle).dropLast(20)), ("broken numbers", binarySTL([.nan, 0, 0, 1, 0, 0, 0, 1, 0])),
] {
    check((try? STLMesh(data: Data(data))) == nil, "\(name) is refused")
}

// MARK: CAD draft viewing, alignment matrices, and feature clamping
let deg = -25.21 * Double.pi / 180.0
let cosA = cos(deg), sinA = sin(deg)
let validTfJSON = """
[
  [\(cosA), \(-sinA), 0, 3.25],
  [\(sinA), \(cosA), 0, -4.5],
  [0, 0, 1, 0.75],
  [0, 0, 0, 1]
]
"""
let mat = AlignmentMatrix(json(validTfJSON))
check(mat != nil, "valid rigid Z-yaw alignment matrix parses")
if let mat {
    let pt = SIMD3<Float>(10.0, -6.0, 12.0)
    let mapped = mat.apply(pt)
    let roundTrip = mat.inverse.apply(mapped)
    check(simd_distance(roundTrip, pt) < 1e-4, "alignment matrix inverse round-trips points")
}
for (label, badTf) in [
    ("reflection", "[[-1,0,0,0],[0,1,0,0],[0,0,1,0],[0,0,0,1]]"),
    ("scale", "[[2,0,0,0],[0,2,0,0],[0,0,2,0],[0,0,0,1]]"),
    ("bad bottom row", "[[1,0,0,0],[0,1,0,0],[0,0,1,0],[0,0,0,2]]"),
    ("boolean cell", "[[true,0,0,0],[0,1,0,0],[0,0,1,0],[0,0,0,1]]"),
    ("string cell", "[[\"1\",0,0,0],[0,1,0,0],[0,0,1,0],[0,0,0,1]]"),
    ("wrong shape", "[[1,0,0],[0,1,0],[0,0,1]]"),
] {
    check(AlignmentMatrix(json(badTf)) == nil, "alignment matrix rejects \(label)")
}

// CadJob draft STL/STEP paths, canViewIn3D, cache tag, transform, and finiteNumber on distanceMm
let draftJob = job(
    "failed",
    #""promoted":false,"revision_count":2,"rebuilt_stl_url":"/api/cad-agent/jobs/cad_1/artifacts/rebuilt_cad_mm.stl","deviation":{"grade":"FAIL","p95_mm":true,"cad_to_scan_transform":\#(validTfJSON)},"artifacts":[{"name":"rebuilt_cad_mm.stl","url":"/api/job.stl"},{"name":"rebuilt_cad_mm.step","url":"/api/job.step"}]"#
)
check(draftJob.cadStlPath == "/api/job.stl", "unpromoted CAD job exposes STL path")
check(draftJob.cadStepPath == "/api/job.step", "unpromoted CAD job exposes STEP path")
check(draftJob.canViewIn3D(in: sized), "unpromoted failed CAD job with STL can be viewed in 3D")
check(draftJob.distanceMm == nil, "distanceMm rejects JSON boolean true")
check(draftJob.cadToScanTransform != nil, "CAD job decodes valid cad_to_scan_transform")
check(draftJob.modelCacheTag == "cad_1#2#2", "CAD job cache tag tracks id, revision, and artifact count")
check(!job("running", #""artifacts":[{"name":"rebuilt_cad_mm.stl","url":"/api/job.stl"}]"#).canViewIn3D(in: sized), "running CAD job is not opened as completed 3D preview")
check(!job("failed").canViewIn3D(in: sized), "failed CAD job without STL cannot be viewed in 3D")

// ProjectDetail keeps files/bestFile untouched for unpromoted rebuilds while exposing cadPreviewPath + transform
let unpromotedProject = project(
    extra: #""metrology":{"calibrated":true,\#(dims)},"cad_rebuild":{"promoted":false,"job_id":"cad_1","revision_count":1,"stl_url":"/api/cad-agent/jobs/cad_1/artifacts/rebuilt_cad_mm.stl","deviation":{"cad_to_scan_transform":\#(validTfJSON)}},"pipeline_handoff":{"best_stl":{"url":"/api/sessions/scan_1/artifacts/calibrated_part_mm.stl","source":"metrology"}}"#
)
check(unpromotedProject.files.map(\.kind) == [.scan], "unpromoted cad_rebuild does not enter ProjectDetail.files")
check(unpromotedProject.bestFile?.kind == .scan, "unpromoted cad_rebuild does not replace ProjectDetail.bestFile")
check(unpromotedProject.cadPreviewPath == "/api/cad-agent/jobs/cad_1/artifacts/rebuilt_cad_mm.stl", "unpromoted cad_rebuild exposes cadPreviewPath")
check(unpromotedProject.cadToScanTransform != nil, "unpromoted cad_rebuild exposes cadToScanTransform")

// ViewerModel list and selection
let draftOnlyModels = ViewerModel.list(project: unpromotedProject, cadJob: draftJob)
check(draftOnlyModels.map(\.role) == [.scan, .cadDraft], "unpromoted CAD appears alongside Scan")
check(draftOnlyModels.first { $0.role == .cadDraft }?.title == "CAD", "solo unpromoted CAD is titled CAD")
check(ViewerModel.initialSelection(in: draftOnlyModels, preferred: .cadDraft, project: unpromotedProject)?.role == .cadDraft, "opening from CadView selects draft CAD")
check(ViewerModel.initialSelection(in: draftOnlyModels, preferred: nil, project: unpromotedProject)?.role == .scan, "opening from ProjectView defaults to bestFile")

let fallbackModels = ViewerModel.list(project: unpromotedProject, cadJob: nil)
check(fallbackModels.map(\.role) == [.scan, .cadDraft], "cadPreviewPath surfaces CAD when cadJob is nil")

let acceptedWithDraftProject = project(
    extra: #""metrology":{"calibrated":true,\#(dims)},"cad_rebuild":{"promoted":true,"job_id":"cad_0"},"pipeline_handoff":{"best_stl":{"url":"/api/sessions/scan_1/artifacts/rebuilt_cad_mm.stl","source":"cad_rebuild"}}"#
)
let bothCadModels = ViewerModel.list(project: acceptedWithDraftProject, cadJob: draftJob)
check(bothCadModels.map(\.role) == [.scan, .cad, .cadDraft], "newer unpromoted draft sits next to promoted CAD")
check(bothCadModels.first { $0.role == .cadDraft }?.title == "Draft", "unpromoted CAD beside promoted CAD is titled Draft")

// CriticalMeasurement.feature clamped to 80 chars
let longFeature = String(repeating: "x", count: 120)
let clampedMeasurement = CadContext.CriticalMeasurement(feature: longFeature, mm: 12.0)
check(clampedMeasurement.feature.count == CadContext.maxFeatureLength, "CriticalMeasurement.feature clamps to 80 chars")
let clampedDraft = CadContext.MeasurementDraft(feature: longFeature, mmText: "12.0").resolved
check(clampedDraft?.feature.count == CadContext.maxFeatureLength, "MeasurementDraft.resolved clamps feature to 80 chars")

// MARK: In-app file preview metadata & inline URL helper
for (filename, expected) in [
    ("face_relief_sheet.png", PreviewableFile.Kind.image),
    ("shot.JPG", .image),
    ("photo.webp", .image),
    ("rebuilt_cad_mm.step", .text),
    ("model.stp", .text),
    ("report.md", .text),
    ("index.html", .text),
    ("diagram.svg", .text),
    ("metrics.json", .text),
    ("script.py", .text),
    ("rebuilt_cad_mm.stl", .mesh),
    ("summary.pdf", .pdf),
    ("archive.zip", .other),
    ("README", .other),
] {
    check(PreviewableFile.inferKind(name: filename) == expected, "PreviewableFile classifies \(filename) as \(expected.rawValue)")
}
check(PreviewableFile.safeName("../../evil\r\nfile.png") == "evilfile.png", "PreviewableFile.safeName strips traversal and CR/LF")
check(PreviewableFile.inlinePreviewPath(for: "/api/a/file.png") == "/api/a/file.png?inline=1", "inlinePreviewPath appends ?inline=1")
check(PreviewableFile.inlinePreviewPath(for: "/api/a/file.png?v=2") == "/api/a/file.png?v=2&inline=1", "inlinePreviewPath appends &inline=1 with existing query")
check(PreviewableFile.inlinePreviewPath(for: "/api/a/file.png?inline=1") == "/api/a/file.png?inline=1", "inlinePreviewPath does not duplicate inline=1")
check(PreviewableFile.inlinePreviewPath(for: "/api/a/file.png?v=2&inline=true#top") == "/api/a/file.png?v=2&inline=true#top", "inlinePreviewPath preserves inline=true and fragment")
check(PreviewableFile.inlinePreviewPath(for: "//evil.com/x.png").isEmpty, "inlinePreviewPath rejects protocol-relative URLs")
check(PreviewableFile.inlinePreviewPath(for: "https://evil.com/api/x.png").isEmpty, "inlinePreviewPath rejects external hosts")
check(PreviewableFile.inlinePreviewPath(for: "/other/x.png").isEmpty, "inlinePreviewPath rejects non-/api/ paths")

let previewJob = job(
    "completed",
    #""artifacts":[{"name":"cad_vs_scan_views.png","url":"/api/cad-agent/jobs/cad_1/artifacts/cad_vs_scan_views.png"},{"name":"../model.step","url":"/api/cad-agent/jobs/cad_1/artifacts/model.step"},{"name":"dup.png","url":"/api/cad-agent/jobs/cad_1/artifacts/cad_vs_scan_views.png"},{"name":"rebuilt_cad_mm.stl","url":"/api/cad-agent/jobs/cad_1/artifacts/rebuilt_cad_mm.stl"}]"#
)
check(previewJob.previewableFiles.count == 3, "CadJob.previewableFiles deduplicates by URL path")
check(previewJob.previewableFiles.map(\.name) == ["cad_vs_scan_views.png", "model.step", "rebuilt_cad_mm.stl"],
      "CadJob.previewableFiles sanitizes display names and keeps order")
check(previewJob.previewableFiles.map(\.kind) == [.image, .text, .mesh],
      "CadJob.previewableFiles infers kinds accurately")

// MARK: Auto-Scan (Manual Arm & Turntable)
check(AutoScanState(json("{}")) == nil, "AutoScanState refuses object without status")
check(AutoScanState(json("null")) == nil, "AutoScanState refuses null")

let runningManual = AutoScanState(json("""
{"status":"running","manual_arm":true,"auto_reconstruct":true,"ring_index":2,"total_rings":null,
 "ring_completed_shots":5,"shots_per_ring":18,"captured_photos":23,"next_suggested_deg":null,"message":"Scanning ring 2"}
"""))!
check(runningManual.status == .running && runningManual.isActive && runningManual.manualArm && runningManual.autoReconstruct,
      "running manual-arm AutoScanState decodes active flags")
check(runningManual.totalRings == nil && runningManual.ringIndex == 2 && runningManual.ringCompletedShots == 5 && runningManual.shotsPerRing == 18 && runningManual.capturedPhotos == 23,
      "running manual-arm AutoScanState decodes ring counts and nil total_rings")
check(runningManual.runningSummary() == "Ring 2 · 5/18 · 23 total", "runningSummary includes total photos on ring 2+")

let runningRing1 = AutoScanState(json("""
{"status":"running","manual_arm":true,"auto_reconstruct":true,"ring_index":1,"ring_completed_shots":4,"shots_per_ring":18,"captured_photos":4}
"""))!
check(runningRing1.runningSummary() == "Ring 1 · 4/18", "runningSummary omits redundant total on ring 1")

let waitingRing1 = AutoScanState(json("""
{"status":"waiting_for_arm","manual_arm":true,"auto_reconstruct":true,"ring_index":1,"total_rings":null,
 "ring_completed_shots":18,"shots_per_ring":18,"captured_photos":18,"next_suggested_deg":40.0,"message":"Ring 1 done"}
"""))!
check(waitingRing1.status == .waitingForArm && waitingRing1.isActive, "waiting_for_arm keeps camera awake")
check(waitingRing1.armMoveGuidance == "Move to ~40°, check framing, then start.", "next_suggested_deg drives guidance text")
check(waitingRing1.canBuildOnFinish && waitingRing1.finishButtonTitle == "Finish & Build",
      "Finish & Build offered when auto_reconstruct=true and captured_photos >= 6")

let waitingCustomDeg = AutoScanState(json("""
{"status":"waiting_for_arm","manual_arm":true,"auto_reconstruct":false,"ring_index":1,"shots_per_ring":18,"captured_photos":18,"next_suggested_deg":37.6}
"""))!
check(waitingCustomDeg.armMoveGuidance == "Move to ~38°, check framing, then start.", "custom next_suggested_deg rounds cleanly")
check(!waitingCustomDeg.canBuildOnFinish && waitingCustomDeg.finishButtonTitle == "Finish Scan",
      "Finish Scan shown when auto_reconstruct is false")

let waitingTooFew = AutoScanState(json("""
{"status":"waiting_for_arm","manual_arm":true,"auto_reconstruct":true,"ring_index":1,"shots_per_ring":18,"captured_photos":5}
"""))!
check(!waitingTooFew.canBuildOnFinish && waitingTooFew.finishButtonTitle == "Finish Scan",
      "Finish Scan shown when captured_photos < 6 even with auto_reconstruct=true")
check(waitingTooFew.armMoveGuidance == "Move to ~40°, check framing, then start.", "Ring 1 fallback guidance suggests ~40°")

let waitingRing2Fallback = AutoScanState(json("""
{"status":"waiting_for_arm","manual_arm":true,"ring_index":2,"shots_per_ring":18,"captured_photos":36}
"""))!
check(waitingRing2Fallback.armMoveGuidance == "Move to ~58°, check framing, then start.", "Ring 2 fallback guidance suggests ~58°")

let waitingRing3Fallback = AutoScanState(json("""
{"status":"waiting_for_arm","manual_arm":true,"ring_index":3,"shots_per_ring":18,"captured_photos":54}
"""))!
check(waitingRing3Fallback.armMoveGuidance == "Adjust arm angle if needed, check framing, or finish.",
      "Ring 3+ fallback guidance offers adjust or finish")

// Strict JSON boolean / numeric guards and legacy completed_shots fallback
let badTypesAutoScan = AutoScanState(json("""
{"status":"running","manual_arm":1,"auto_reconstruct":"true","ring_index":true,"total_rings":true,
 "ring_completed_shots":true,"shots_per_ring":true,"captured_photos":true,"next_suggested_deg":true}
"""))!
check(!badTypesAutoScan.manualArm && !badTypesAutoScan.autoReconstruct, "AutoScanState refuses non-boolean manual_arm/auto_reconstruct")
check(badTypesAutoScan.ringIndex == 1 && badTypesAutoScan.totalRings == nil && badTypesAutoScan.ringCompletedShots == 0
      && badTypesAutoScan.shotsPerRing == 0 && badTypesAutoScan.capturedPhotos == 0 && badTypesAutoScan.nextSuggestedDeg == nil,
      "AutoScanState refuses JSON booleans in numeric fields")

let legacyAutoScan = AutoScanState(json("""
{"status":"running","ring_index":2,"total_rings":2,"completed_shots":22,"shots_per_ring":18,"captured_photos":22}
"""))!
check(legacyAutoScan.ringCompletedShots == 4 && legacyAutoScan.totalRings == 2,
      "legacy completed_shots computes per-ring shot count cleanly")

for term in ["completed", "stopped", "failed", "stop_failed", "unknown_future"] {
    let st = AutoScanState(json(#"{"status":"\#(term)","ring_index":1}"#))!
    check(!st.isActive, "terminal auto-scan status \(term) is not active")
}

let projWithAutoScan = project(extra: #""auto_scan":{"status":"waiting_for_arm","manual_arm":true,"auto_reconstruct":true,"ring_index":1,"shots_per_ring":18,"ring_completed_shots":18,"captured_photos":18,"next_suggested_deg":40}"#)
check(projWithAutoScan.autoScan?.status == .waitingForArm && projWithAutoScan.autoScan?.ringIndex == 1,
      "ProjectDetail decodes session.auto_scan")
check(projWithAutoScan != project(), "ProjectDetail equality tracks autoScan")

// MARK: Calm usage_limit Paused CAD Job & HTTP 403 Capability Guidance
let pausedJob = CadJob(json("""
{
  "id": "job_paused_1",
  "scan_id": "scan_1",
  "status": "paused",
  "stage": "usage_limit",
  "pause_reason": "usage_limit",
  "can_resume": true,
  "error": "AI provider usage or rate limit reached.",
  "usage_limit": {
    "provider": "Anthropic",
    "model": "claude-opus-4-6",
    "message": "5-hour usage limit reached",
    "reset_hint": "Resets in ~2 hours",
    "retry_after_seconds": 7200
  }
}
"""))!
check(pausedJob.status == .paused, "CadJob decodes paused status")
check(pausedJob.isUsageLimitPaused, "CadJob recognizes usage_limit pause state")
check(!pausedJob.isActive, "paused job is not active")
check(pausedJob.canResume, "CadJob decodes can_resume")
check(pausedJob.title == "Paused — usage limit reached", "calm paused title (not failed)")
check(pausedJob.problemText == nil, "usage_limit pause suppresses scary failed problemText")
check(pausedJob.usageLimitSummary?.contains("Your progress is saved") == true,
      "usage_limit summary reassures progress is saved")
check(pausedJob.usageLimitSummary?.contains("Resets in ~2 hours") == true,
      "usage_limit summary includes reset_hint")

let cad403Detail = "CAD execution from this paired device is off by default. Enable it in Studio → Paired Devices."
check(CadErrorGuidance.isCadExecutionDisabled(status: 403, detail: cad403Detail),
      "recognizes Studio default-OFF allow_cad_exec 403 response")
check(!CadErrorGuidance.isCadExecutionDisabled(status: 401, detail: cad403Detail),
      "401 unauthorized is not misclassified as allow_cad_exec")
let friendly403 = CadErrorGuidance.friendlyMessage(status: 403, detail: cad403Detail)
check(friendly403?.contains("Paired Devices") == true && friendly403?.contains("Allow CAD runs") == true,
      "403 guidance points to Studio → Paired Devices → Allow CAD runs")

print(failures == 0 ? "All checks passed" : "\(failures) checks FAILED")
exit(failures == 0 ? 0 : 1)
