// SPDX-License-Identifier: MPL-2.0
// Checks how the app reads Studio's replies, decides the next step and reads 3D models.
// Run: swiftc Sources/StudioModels.swift Sources/STLMesh.swift Tests/StudioModelsCheck/main.swift -o /tmp/check && /tmp/check
import Foundation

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

// MARK: CAD setup
func setup(_ provider: String, kind: String = "cloud", key: Bool = true, exec: Bool = false, url: String = "", configured: Bool = true) -> CadSetup {
    CadSetup(json("""
    {"configured":\(configured),"code_exec_enabled":\(exec),
     "config":{"ai_provider":"\(provider)","model":"m","cad_adapter":"c","base_url":"\(url)","api_key_configured":\(key)},
     "providers":[{"id":"\(provider)","name":"AI","kind":"\(kind)","requires_api_key":\(kind == "cloud")}],
     "cad_adapters":[{"id":"c","name":"CAD","available":true,"requires_code_exec_opt_in":\(provider == "external_agent")}]}
    """))
}
check(setup("gemini").problem == nil && !setup("gemini").isLocal, "a cloud AI can start, and is named as one")
check(setup("gemini", key: false).problem != nil, "a missing key is explained")
check(setup("gemini", configured: false).problem != nil, "no setup is explained")
check(setup("claude", kind: "harness").problem != nil, "running programs needs consent on the Mac")
check(setup("claude", kind: "harness", exec: true).problem == nil, "with consent it can start")
check(setup("ollama", kind: "local", url: "http://127.0.0.1:11434").isLocal, "an AI on the Mac is local")
check(!setup("ollama", kind: "local", url: "http://127.0.0.1.example.com").isLocal, "a similar host name is not local")
check(setup("external_agent", kind: "agent").problem == nil, "hand-off needs no consent")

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

print(failures == 0 ? "All checks passed" : "\(failures) checks FAILED")
exit(failures == 0 ? 0 : 1)
