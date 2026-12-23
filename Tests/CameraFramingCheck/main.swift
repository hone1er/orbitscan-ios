// SPDX-License-Identifier: MPL-2.0
// Checks the zoom, lens, depth, level and preset decisions on macOS, without a camera:
//   swiftc Sources/CameraFraming.swift Tests/CameraFramingCheck/main.swift -o /tmp/camera-framing-check && /tmp/camera-framing-check
import Foundation

func check(_ condition: @autoclosure () -> Bool, _ label: String) {
    guard condition() else {
        print("FAILED: \(label)")
        exit(1)
    }
    print("ok: \(label)")
}

func near(_ a: Double?, _ b: Double, _ tolerance: Double = 0.01) -> Bool {
    a.map { abs($0 - b) <= tolerance } ?? false
}

// MARK: Framing by part size

check(FramingMemory().preset == .standard && FramingPreset.standard.zoom == 1.5, "a new install frames at 1.5×")
check(FramingPreset.suggested(matPreset: "standard") == .standard, "standard mat: 1.5×")
check(FramingPreset.suggested(matPreset: "macro").zoom == 2, "macro mat: 2×")
check(FramingPreset.suggested(matPreset: "xl_450").zoom == 1, "XL mat: 1×")
check(FramingPreset.suggested(matPreset: nil).zoom == 1 && FramingPreset.suggested(matPreset: "").zoom == 1, "no mat: 1×")

var memory = FramingMemory()
check(memory.open(projectId: "", matPreset: "macro", hasPhotos: false) == nil, "no project: leave the zoom alone")
check(near(memory.open(projectId: "a", matPreset: nil, hasPhotos: false), 1.5), "Studio has not answered: frame like last time")
check(near(memory.open(projectId: "a", matPreset: "macro", hasPhotos: false), 2), "Studio answered: use the framing of the mat")
check(memory.open(projectId: "a", matPreset: "macro", hasPhotos: true) == nil, "the first photos do not change the zoom")
check(memory.zoomManuallySetForSessionId == nil, "nothing was set by hand yet")

memory.zoomedByHand(to: 1.3)
check(memory.zoomManuallySetForSessionId == "a", "zooming by hand is remembered for the project")
check(memory.open(projectId: "a", matPreset: "macro", hasPhotos: true) == nil, "the zoom set by hand stays in the same project")
check(near(memory.open(projectId: "b", matPreset: "standard", hasPhotos: false), 1.5), "another project gets its own framing")
check(memory.zoomManuallySetForSessionId == nil, "the hand-set zoom belongs to the other project")
check(near(memory.open(projectId: "a", matPreset: "macro", hasPhotos: true), 1.3), "back in the first project, its own zoom returns")
check(near(memory.choose(.wide), 1) && memory.zoomManuallySetForSessionId == nil, "picking a framing replaces the hand-set zoom")
check(memory.open(projectId: "a", matPreset: "macro", hasPhotos: true) == nil && memory.preset == .wide, "a picked framing wins over the mat")
check(near(memory.open(projectId: "old", matPreset: "standard", hasPhotos: true), 1), "a project with earlier 1× photos stays at 1×")

var offline = FramingMemory()
_ = offline.open(projectId: "c", matPreset: nil, hasPhotos: false)
offline.photoTaken()
check(offline.open(projectId: "c", matPreset: "xl_450", hasPhotos: true) == nil && offline.preset == .standard,
      "photos taken while Studio was away settle the framing")

let restored = try! JSONDecoder().decode(FramingMemory.self, from: JSONEncoder().encode(memory))
var relaunched = restored
check(restored.openProjectId == nil && near(relaunched.open(projectId: "a", matPreset: nil, hasPhotos: false), 1),
      "after a restart the project keeps its framing, also without Studio")
for number in 0..<200 { _ = memory.open(projectId: "p\(number)", matPreset: "standard", hasPhotos: false) }
check(memory.entries.count == FramingMemory.limit && memory.entries["p199"] != nil, "old projects are forgotten")

// MARK: Zoom buttons and limits

check(CameraZoom.clamped(0.4, limit: 16) == 1 && CameraZoom.clamped(9, limit: 16) == 4, "pinching stays between 1× and 4×")
check(CameraZoom.clamped(3, limit: 2.5) == 2.5 && CameraZoom.clamped(2, limit: 0) == 1, "the camera's own limit is never passed")
check(CameraZoom.clamped(.nan, limit: 16) == 1 && CameraZoom.clamped(.infinity, limit: 16) == 1, "a broken value gives the full view")

let pro = CameraZoom.rearStops(ultraWide: 0.5, telephoto: 5, wideLimit: 16)
check(pro.map(\.label) == ["0.5×", "1×", "1.5×", "2×", "5×"], "a Pro iPhone gets every button")
check(pro.map(\.lens) == [.ultraWide, .wide, .wide, .wide, .telephoto], "1× to 2× stay on the main lens")
check(CameraZoom.rearStops(ultraWide: nil, telephoto: nil, wideLimit: 16).map(\.label) == ["1×", "1.5×", "2×"], "one lens: three buttons")
check(CameraZoom.rearStops(ultraWide: nil, telephoto: 2, wideLimit: 16).count == 3, "a 2× telephoto adds no second 2× button")
check(CameraZoom.mainStops(lens: .front, limit: 1.6).map(\.zoom) == [1, 1.5], "no button above the camera's limit")

func zooms(_ points: [Double], _ wide: Bool, _ tele: Bool) -> [Double?] {
    let found = CameraZoom.lensZooms(switchPoints: points, hasUltraWide: wide, hasTelephoto: tele)
    return [found.ultraWide, found.telephoto]
}
check(zooms([2, 6], true, true) == [0.5, 3], "3× telephoto")
check(zooms([2, 10], true, true) == [0.5, 5], "5× telephoto")
check(zooms([2, 8], true, true) == [0.5, 4], "4× telephoto")
check(zooms([2], true, false) == [0.5, nil], "no telephoto")
check(zooms([2], false, true) == [nil, 2], "no ultra wide")
check(zooms([], false, false) == [nil, nil] && zooms([], true, true) == [0.5, 3], "missing information")
check(CameraZoom.label(1.04) == "1×" && CameraZoom.label(2.449) == "2.4×", "zoom labels")

// MARK: Depth and zoom

let steps = DepthZoomRule(ranges: [1...1, 2...2], pausesOutside: true)
let strictSteps = DepthZoomRule(ranges: [1...1, 2...2], pausesOutside: false)
let smooth = DepthZoomRule(ranges: [1...3], pausesOutside: true)
check(strictSteps.allows(1) && strictSteps.allows(2) && !strictSteps.allows(1.5), "separate steps: depth goes off before 1.5×")
check(steps.allows(1.5) && !steps.delivers(at: 1.5), "a camera that pauses depth can zoom freely")
check(smooth.delivers(at: 1.5) && smooth.delivers(at: 2) && !smooth.delivers(at: 3.2), "smooth range: depth from 1× to 3×")
check(strictSteps.snapped(2.0004) == 2 && strictSteps.allows(2.0004), "a rounding error is set as the exact step")
let unknown = DepthZoomRule(ranges: [], pausesOutside: true)
check(unknown == .fullViewOnly && !unknown.allows(1.5), "no information: depth only at the full view")
check(CameraLens.wide.hasDepthSensor && !CameraLens.ultraWide.hasDepthSensor && !CameraLens.telephoto.hasDepthSensor, "only the main lens has LiDAR")

// MARK: Level

func roll(_ x: Double, _ y: Double, _ angle: Int) -> Double { Horizon.rollDeg(gravityX: x, gravityY: y, uprightAngle: angle) }
let ten = 10 * Double.pi / 180
check(near(roll(0, -1, 90), 0) && near(roll(-1, 0, 0), 0) && near(roll(1, 0, 180), 0) && near(roll(0, 1, 270), 0), "level in all four directions")
// Turning the phone clockwise by ten degrees: the edge on the right goes down.
check(near(roll(sin(ten), -cos(ten), 90), 10), "upright, turned clockwise: +10°")
check(near(roll(-cos(ten), -sin(ten), 0), 10), "on its left side, turned clockwise: +10°")
check(near(roll(cos(ten), sin(ten), 180), 10), "on its right side, turned clockwise: +10°")
check(near(roll(-sin(ten), -cos(ten), 90), -10), "turned the other way: −10°")
check(roll(0.1, 0.1, 90) == 0 && roll(0, 0, 0) == 0, "pointing straight down: no horizon, so 0")
check(near(roll(0.3 * sin(ten), -0.3 * cos(ten), 90), 10), "looking down at the part, the lean is still right")
check(Horizon.isLevel(2.5) && Horizon.isLevel(-2.5) && !Horizon.isLevel(2.6), "level within 2.5°")
check([0.0, 90, 180, 270].map { Horizon.uprightAngle(cameraAngle: $0, isFront: false) } == [0, 90, 180, 270], "rear camera angles")
check([0.0, 90, 180, 270].map { Horizon.uprightAngle(cameraAngle: $0, isFront: true) } == [180, 90, 0, 270], "front camera angles")
check(Horizon.uprightAngle(cameraAngle: 360, isFront: false) == 0 && Horizon.uprightAngle(cameraAngle: -90, isFront: false) == 270, "angles wrap around")

// MARK: Presets

var now = CameraSettingsSnapshot(zoom: 1.5, hasDepthSensor: true)
check(CameraPreset.matching(now) == .turntable, "1.5× and everything off: turntable")
(now.exposureLocked, now.focusLocked, now.whiteBalanceLocked) = (true, true, true)
check(CameraPreset.matching(now) == .turntable, "locking before spinning is still the turntable preset")
now = CameraSettingsSnapshot(zoom: 1, depth: true, hasDepthSensor: true)
check(CameraPreset.matching(now) == .handheld, "1× with LiDAR: handheld")
now.focusLocked = true
check(CameraPreset.matching(now) == nil, "handheld with locked focus is a custom mix")
check(CameraPreset.matching(CameraSettingsSnapshot(zoom: 1)) == .handheld, "handheld without LiDAR hardware")
check(CameraPreset.matching(CameraSettingsSnapshot(zoom: 1, hasDepthSensor: true)) == nil, "1× with LiDAR off is a custom mix")
check(CameraPreset.matching(CameraSettingsSnapshot(zoom: 1, hasDepthSensor: true, isXL: true)) == .turntable, "XL turntable: 1×")
check(CameraPreset.matching(CameraSettingsSnapshot(zoom: 2, focusStack: true, hasDepthSensor: true)) == .macro, "2× with the stack: macro")
check(CameraPreset.matching(CameraSettingsSnapshot(zoom: 2, proRAW: true, focusStack: true)) == nil, "ProRAW is a custom mix")
check(CameraPreset.matching(CameraSettingsSnapshot(isRear: false, lens: .front, zoom: 1)) == nil, "the front camera matches no preset")
check(CameraPreset.matching(CameraSettingsSnapshot(lens: .ultraWide, zoom: 1)) == nil, "another lens matches no preset")

check(CameraLabel.megapixels("8064×6048") == "48MP" && CameraLabel.megapixels("4032×3024") == "12MP", "photo size labels")
check(CameraLabel.megapixels("--") == "--", "photo size before the camera starts")

// MARK: Canonical Depth & Orientation Telemetry (docs/IOS_TELEMETRY_CONTRACT.md)

check(CaptureTelemetry.exifOrientation(forCaptureRotationAngle: 0) == 1, "0° -> EXIF 1 (landscape-left)")
check(CaptureTelemetry.exifOrientation(forCaptureRotationAngle: 90) == 6, "90° -> EXIF 6 (portrait upright)")
check(CaptureTelemetry.exifOrientation(forCaptureRotationAngle: 180) == 3, "180° -> EXIF 3 (landscape-right)")
check(CaptureTelemetry.exifOrientation(forCaptureRotationAngle: 270) == 8, "270° -> EXIF 8 (portrait upside-down)")
check(CaptureTelemetry.exifOrientation(forCaptureRotationAngle: -90) == 8, "-90° wraps to EXIF 8")
check(CaptureTelemetry.exifOrientation(forCaptureRotationAngle: .nan) == 1, "NaN defaults safely to EXIF 1")

let portraitMotion: [String: Any] = [
    "gravity": [0.0, -0.866, -0.5],
    "pitch_deg": 60.0,
    "roll_deg": 0.0,
    "yaw_deg": 120.0,
    "camera_azimuth_deg": 120.0,
    "tilt_elevation_deg": 30,
]
let depthMeta = CaptureTelemetry.depthMetadataDictionary(
    width: 768,
    height: 576,
    isFiltered: true,
    accuracy: "absolute",
    captureRotationAngle: 90,
    motion: portraitMotion
)
check((depthMeta["width"] as? Int) == 768 && (depthMeta["height"] as? Int) == 576, "depth_meta preserves native landscape dimensions")
check((depthMeta["orientation"] as? Int) == 6, "depth_meta includes explicit EXIF orientation 6 for portrait")
check((depthMeta["captureRotationAngle"] as? Int) == 90, "depth_meta includes explicit captureRotationAngle")
check((depthMeta["camera_azimuth_deg"] as? Double) == 120.0, "depth_meta preserves camera_azimuth_deg")
check((depthMeta["tilt_elevation_deg"] as? Int) == 30, "depth_meta keeps backward-compatible tilt_elevation_deg")
let grav = depthMeta["gravity"] as? [Double]
check(grav == [0.0, -0.866, -0.5], "depth_meta preserves signed 3-float gravity vector")

let landRightMeta = CaptureTelemetry.depthMetadataDictionary(
    width: 128, height: 96, isFiltered: true, accuracy: "absolute", captureRotationAngle: 180, motion: portraitMotion
)
check((landRightMeta["orientation"] as? Int) == 3 && (landRightMeta["captureRotationAngle"] as? Int) == 180,
      "landscape-right depth_meta emits EXIF 3 and captureRotationAngle 180")

print("All camera framing checks passed.")
