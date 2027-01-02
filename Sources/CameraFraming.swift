// SPDX-License-Identifier: MPL-2.0
import Foundation

// The camera decisions that need no camera: which zoom to use, which lens it needs, whether depth still works
// there, and which way is up. Foundation only, so Tests/CameraFramingCheck can run it on a Mac.

// MARK: - Which zoom fits the part

/// How tightly to frame, by the size of the part.
enum FramingPreset: String, CaseIterable, Identifiable, Codable {
    case macro, standard, wide

    var id: String { rawValue }

    var title: String {
        switch self {
        case .macro: return "Small / Macro (≤60 mm)"
        case .standard: return "Standard (≤180 mm)"
        case .wide: return "XL (>180 mm) / Handheld Wide"
        }
    }

    var zoom: Double {
        switch self {
        case .macro: return 2.0
        case .standard: return 1.5
        case .wide: return 1.0
        }
    }

    /// The framing that goes with a calibration mat. No mat means walking around the part, which needs the wide view.
    static func suggested(matPreset: String?) -> FramingPreset {
        switch matPreset {
        case "standard": return .standard
        case "macro": return .macro
        default: return .wide
        }
    }
}

/// Remembers the zoom of each project, because photos of one part fit together best at one zoom.
/// What the user chose for a project always wins over the suggestion.
struct FramingMemory: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var preset: FramingPreset
        /// Set when the user zoomed by hand.
        var manualZoom: Double?
    }

    private(set) var entries: [String: Entry] = [:]
    /// Oldest first.
    private var order: [String] = []
    private(set) var openProjectId: String?
    /// The last chosen framing, used until Studio says which mat the project has.
    private(set) var preset: FramingPreset

    static let limit = 60

    init(preset: FramingPreset = .standard) { self.preset = preset }

    private enum CodingKeys: String, CodingKey { case entries, order, preset }

    /// The project whose zoom the user set by hand, if it is the open one.
    var zoomManuallySetForSessionId: String? {
        openProjectId.flatMap { entries[$0]?.manualZoom == nil ? nil : $0 }
    }

    /// Call when the camera shows a project. Returns the zoom to set, or nil to leave the zoom alone.
    /// `matPreset` is nil while Studio has not said what is in the project.
    mutating func open(projectId: String, matPreset: String?, hasPhotos: Bool) -> Double? {
        guard !projectId.isEmpty else { return nil }
        let isNew = openProjectId != projectId
        openProjectId = projectId
        if let entry = entries[projectId] {
            preset = entry.preset
            return isNew ? entry.manualZoom ?? entry.preset.zoom : nil
        }
        // Not known yet: frame it like the last one, and decide when Studio answers.
        guard let matPreset else { return isNew ? preset.zoom : nil }
        // Photos that are already there were taken at 1×, by a version of this app without zoom or by another camera.
        let suggestion = hasPhotos ? .wide : FramingPreset.suggested(matPreset: matPreset)
        preset = suggestion
        remember(Entry(preset: suggestion), for: projectId)
        return suggestion.zoom
    }

    /// The user picked a framing. Returns the zoom to set.
    mutating func choose(_ chosen: FramingPreset) -> Double {
        preset = chosen
        if let openProjectId { remember(Entry(preset: chosen), for: openProjectId) }
        return chosen.zoom
    }

    /// The user pinched or tapped a zoom button.
    mutating func zoomedByHand(to zoom: Double) {
        guard let openProjectId else { return }
        remember(Entry(preset: entries[openProjectId]?.preset ?? preset, manualZoom: zoom), for: openProjectId)
    }

    /// A photo was taken. From now on the project keeps this framing, whatever Studio says about its mat later.
    mutating func photoTaken() {
        guard let openProjectId, entries[openProjectId] == nil else { return }
        remember(Entry(preset: preset), for: openProjectId)
    }

    private mutating func remember(_ entry: Entry, for projectId: String) {
        entries[projectId] = entry
        order.removeAll { $0 == projectId }
        order.append(projectId)
        while order.count > Self.limit { entries[order.removeFirst()] = nil }
    }
}

// MARK: - Zoom and lenses

enum CameraLens: String {
    case wide
    case ultraWide = "ultra_wide"
    case telephoto
    case front

    var hasDepthSensor: Bool { self == .wide || self == .front }
}

/// A zoom button: the zoom it stands for, and the lens that takes the picture.
struct ZoomStop: Equatable, Identifiable {
    let lens: CameraLens
    /// What the user reads. 1 is the main camera's full view.
    let zoom: Double

    var id: String { "\(lens.rawValue)-\(zoom)" }
    var label: String { CameraZoom.label(zoom) }
}

enum CameraZoom {
    /// How far pinching goes on one lens, counted from that lens's full view.
    static let pinchRange = 1.0...4.0

    /// Buttons for the rear camera. `ultraWide` and `telephoto` are the zooms of those lenses, nil when there is none.
    static func rearStops(ultraWide: Double?, telephoto: Double?, wideLimit: Double) -> [ZoomStop] {
        var stops: [ZoomStop] = []
        if let ultraWide { stops.append(ZoomStop(lens: .ultraWide, zoom: ultraWide)) }
        stops += mainStops(lens: .wide, limit: wideLimit)
        // A 2× telephoto would look the same as the 2× button, and LiDAR would stop for nothing.
        if let telephoto, telephoto > 2.05 { stops.append(ZoomStop(lens: .telephoto, zoom: telephoto)) }
        return stops
    }

    static func mainStops(lens: CameraLens, limit: Double) -> [ZoomStop] {
        [1.0, 1.5, 2.0].filter { $0 <= max(1, limit) }.map { ZoomStop(lens: lens, zoom: $0) }
    }

    /// The zoom to set on one lens (1 is its full view), inside what the lens and pinching allow.
    static func clamped(_ lensZoom: Double, limit: Double) -> Double {
        guard lensZoom.isFinite else { return 1 }
        let top = min(pinchRange.upperBound, max(1, limit))
        return min(top, max(pinchRange.lowerBound, lensZoom))
    }

    /// Reads the lens zooms from where iOS's combined camera changes lenses, counted from its widest lens.
    /// `[2, 6]` with an ultra wide lens means 0.5× and 3×. Without one, `[2]` means a 2× telephoto.
    static func lensZooms(
        switchPoints: [Double], hasUltraWide: Bool, hasTelephoto: Bool
    ) -> (ultraWide: Double?, telephoto: Double?) {
        let points = switchPoints.filter { $0 > 1 }.sorted()
        var ultraWide: Double?
        var telephoto: Double?
        if hasUltraWide { ultraWide = points.first.map { rounded(1 / $0) } ?? 0.5 }
        if hasTelephoto {
            if hasUltraWide {
                telephoto = points.count >= 2 ? rounded(points[points.count - 1] / points[0]) : 3
            } else {
                telephoto = points.first.map(rounded) ?? 2
            }
        }
        return (ultraWide, telephoto)
    }

    static func label(_ zoom: Double) -> String {
        let tenths = (zoom * 10).rounded() / 10
        return tenths == tenths.rounded() ? "\(Int(tenths))×" : String(format: "%.1f×", tenths)
    }

    static func isSame(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.05 }

    /// Pick the physical lens and per-lens zoom factor for a continuous Studio/AI zoom request.
    /// Switches to `.ultraWide` below wide `1.0×` (e.g. `0.86×` -> `.ultraWide` `1.72×`), switches to
    /// `.telephoto` at or above its native stop (e.g. `3.60×` -> `.telephoto` `1.20×`), and keeps
    /// exact continuous precision on the chosen lens without ±0.05 button snapping.
    static func remoteTarget(
        requestedZoom: Double,
        activeLens: CameraLens,
        stops: [ZoomStop],
        lensZooms: [CameraLens: Double]
    ) -> (lens: CameraLens, lensZoom: Double) {
        let fallbackLens: CameraLens = activeLens == .front ? .front : .wide
        guard requestedZoom.isFinite, requestedZoom > 0 else {
            return (fallbackLens, 1.0)
        }
        if activeLens == .front {
            let frontBase = max(0.01, lensZooms[.front] ?? 1.0)
            return (.front, max(1.0, requestedZoom / frontBase))
        }
        let wideZoom = max(0.01, lensZooms[.wide] ?? 1.0)
        if let uwStop = stops.first(where: { $0.lens == .ultraWide }),
           requestedZoom < wideZoom - 0.005 {
            let uwBase = max(0.01, lensZooms[.ultraWide] ?? uwStop.zoom)
            return (.ultraWide, max(1.0, requestedZoom / uwBase))
        }
        if let teleStop = stops.first(where: { $0.lens == .telephoto }) {
            let teleBase = max(0.01, lensZooms[.telephoto] ?? teleStop.zoom)
            if requestedZoom >= teleBase - 0.005 {
                return (.telephoto, max(1.0, requestedZoom / teleBase))
            }
        }
        return (.wide, max(1.0, requestedZoom / wideZoom))
    }

    private static func rounded(_ value: Double) -> Double { (value * 10).rounded() / 10 }
}

/// The zooms a camera can measure depth at. Setting another zoom while depth is on can crash the app:
/// iOS throws an exception on cameras that support only separate zoom steps.
struct DepthZoomRule: Equatable {
    var ranges: [ClosedRange<Double>]
    /// The camera accepts other zooms too, and only pauses depth there.
    var pausesOutside: Bool

    /// With no information, trust only the full view.
    static let fullViewOnly = DepthZoomRule(ranges: [1...1], pausesOutside: false)

    init(ranges: [ClosedRange<Double>], pausesOutside: Bool) {
        self.ranges = ranges.isEmpty ? [1...1] : ranges
        self.pausesOutside = !ranges.isEmpty && pausesOutside
    }

    /// Depth arrives at this zoom.
    func delivers(at zoom: Double) -> Bool {
        ranges.contains { $0.lowerBound - 0.001 <= zoom && zoom <= $0.upperBound + 0.001 }
    }

    /// This zoom can be set while depth is on.
    func allows(_ zoom: Double) -> Bool { pausesOutside || delivers(at: zoom) }

    /// The exact value to set: iOS compares with the limits, so a rounding error must not fall outside.
    func snapped(_ zoom: Double) -> Double {
        guard let range = ranges.first(where: { $0.lowerBound - 0.001 <= zoom && zoom <= $0.upperBound + 0.001 }) else { return zoom }
        return min(range.upperBound, max(range.lowerBound, zoom))
    }
}

// MARK: - Which way is up

enum Horizon {
    /// Degrees the picture leans. 0 is level, positive is turned clockwise.
    /// `gravityX`/`gravityY` are in the phone's own axes: x to the right edge, y to the top edge.
    /// `uprightAngle` says how the phone is held: 90 upright, 0 on its left side, 180 on its right side, 270 upside down.
    static func rollDeg(gravityX: Double, gravityY: Double, uprightAngle: Int) -> Double {
        // Pointing straight down there is no horizon, and the direction would be noise.
        guard hypot(gravityX, gravityY) >= 0.15 else { return 0 }
        let (right, down): (Double, Double)
        switch uprightAngle {
        case 0: (right, down) = (-gravityY, -gravityX)
        case 180: (right, down) = (gravityY, gravityX)
        case 270: (right, down) = (-gravityX, gravityY)
        default: (right, down) = (gravityX, -gravityY)
        }
        return atan2(right, down) * 180 / .pi
    }

    static func isLevel(_ rollDeg: Double) -> Bool { abs(rollDeg) <= 2.5 }

    /// The camera's turn angle as one of four ways to hold the phone. The front camera is mounted the other way round.
    static func uprightAngle(cameraAngle: Double, isFront: Bool) -> Int {
        let quarter = (Int((cameraAngle / 90).rounded()) % 4 + 4) % 4 * 90
        return isFront ? (180 - quarter + 360) % 360 : quarter
    }
}

// MARK: - One-tap camera settings

/// The settings a camera preset decides. Focus and exposure locks are left out where the preset asks for a lock later.
struct CameraSettingsSnapshot: Equatable {
    var isRear = true
    var lens = CameraLens.wide
    var zoom = 1.0
    var proRAW = false
    var depth = false
    var focusStack = false
    var exposureLocked = false
    var focusLocked = false
    var whiteBalanceLocked = false
    /// This iPhone can measure depth.
    var hasDepthSensor = false
    /// The open project uses the XL mat.
    var isXL = false
}

enum CameraPreset: String, CaseIterable, Identifiable {
    case turntable, handheld, macro

    var id: String { rawValue }

    var title: String {
        switch self {
        case .turntable: return "Turntable + Mat"
        case .handheld: return "Handheld (No Mat)"
        case .macro: return "Small / Macro Part"
        }
    }

    var isRecommended: Bool { self == .turntable }

    var explanation: String {
        switch self {
        case .turntable:
            return "Full-size photos, fast shutter, tighter framing. Frame your part, then tap Lock AE/AF on the viewfinder before spinning."
        case .handheld:
            return "Wider view for walking around a part. Uses LiDAR depth to help judge size, with auto focus and lighting."
        case .macro:
            return "Zoomed in with 3 focus planes per shot so tiny details stay sharp front to back. Best on a stand or rig."
        }
    }

    func framing(isXL: Bool) -> FramingPreset {
        switch self {
        case .turntable: return isXL ? .wide : .standard
        case .handheld: return .wide
        case .macro: return .macro
        }
    }

    func usesDepth(hasDepthSensor: Bool) -> Bool { self == .handheld && hasDepthSensor }
    var usesFocusStack: Bool { self == .macro }

    func matches(_ now: CameraSettingsSnapshot) -> Bool {
        guard now.isRear, now.lens == .wide, !now.proRAW,
              CameraZoom.isSame(now.zoom, framing(isXL: now.isXL).zoom),
              now.focusStack == usesFocusStack,
              !now.hasDepthSensor || now.depth == usesDepth(hasDepthSensor: true) else { return false }
        switch self {
        // Locking before the first turn is part of this preset.
        case .turntable: return true
        case .handheld: return !now.exposureLocked && !now.focusLocked && !now.whiteBalanceLocked
        // The stack moves the focus by itself.
        case .macro: return !now.exposureLocked && !now.whiteBalanceLocked
        }
    }

    /// The preset these settings add up to, or nil for the user's own mix.
    static func matching(_ now: CameraSettingsSnapshot) -> CameraPreset? {
        allCases.first { $0.matches(now) }
    }
}

// MARK: - Canonical Capture Telemetry (docs/IOS_TELEMETRY_CONTRACT.md)

enum CaptureTelemetry {
    /// Maps AVCapture `videoRotationAngle` (degrees: 0, 90, 180, 270) to canonical EXIF tag 274:
    /// 0° -> 1 (landscape-left), 90° -> 6 (portrait upright), 180° -> 3 (landscape-right), 270° -> 8 (portrait upside-down).
    static func exifOrientation(forCaptureRotationAngle angle: Double) -> Int {
        guard angle.isFinite else { return 1 }
        let normalized = ((Int(angle.rounded()) % 360) + 360) % 360
        let quarter = ((normalized + 45) / 90) % 4 * 90
        switch quarter {
        case 90: return 6
        case 180: return 3
        case 270: return 8
        default: return 1
        }
    }

    /// Builds canonical `depth_meta` dictionary including explicit `orientation` and `captureRotationAngle`
    /// alongside sensor dimensions and motion telemetry (`gravity`, `camera_azimuth_deg`, `tilt_elevation_deg`).
    static func depthMetadataDictionary(
        width: Int,
        height: Int,
        isFiltered: Bool,
        accuracy: String,
        captureRotationAngle: Double,
        motion: [String: Any]
    ) -> [String: Any] {
        let normalizedAngle = captureRotationAngle.isFinite
            ? ((Int(captureRotationAngle.rounded()) % 360) + 360) % 360
            : 0
        var meta: [String: Any] = [
            "width": width,
            "height": height,
            "is_filtered": isFiltered,
            "accuracy": accuracy,
            "orientation": exifOrientation(forCaptureRotationAngle: captureRotationAngle),
            "captureRotationAngle": normalizedAngle,
        ]
        for (k, v) in motion {
            meta[k] = v
        }
        return meta
    }
}

// MARK: - Short labels

enum CameraLabel {
    /// "48MP" from "8064×6048". The text as it is when it has no size in it.
    static func megapixels(_ resolution: String) -> String {
        let sides = resolution.split(separator: "×").compactMap { Double($0) }
        guard sides.count == 2 else { return resolution }
        return "\(Int(sides[0] * sides[1] / 1_000_000))MP"
    }
}
