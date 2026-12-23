// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// Camera settings: one-tap presets first, then every control with a line about when to use it.
struct ManualCameraControlsSheet: View {
    @ObservedObject var camera: PrecisionCameraController
    @Binding var focusStackEnabled: Bool
    /// The open project uses the XL mat.
    var isXL = false
    @Environment(\.dismiss) private var dismiss

    @State private var isoValue: Float = 100
    @State private var shutterIndex: Double = 4
    @State private var focusValue: Float = 0.5
    @State private var wbTemp: Float = 5200
    @State private var wbTint: Float = 0

    private let shutterPresets: [(label: String, seconds: Double)] = [
        ("1/4000s", 1.0 / 4000.0),
        ("1/2000s", 1.0 / 2000.0),
        ("1/1000s", 1.0 / 1000.0),
        ("1/500s", 1.0 / 500.0),
        ("1/250s", 1.0 / 250.0),
        ("1/125s", 1.0 / 125.0),
        ("1/60s", 1.0 / 60.0),
        ("1/30s", 1.0 / 30.0),
        ("1/15s", 1.0 / 15.0),
    ]

    private var isBusy: Bool {
        camera.isSwitchingLens || camera.isCapturingBracket || camera.inFlightCaptureCount > 0
    }

    private var matchedPreset: CameraPreset? {
        CameraPreset.matching(camera.settings(focusStack: focusStackEnabled, isXL: isXL))
    }

    var body: some View {
        NavigationStack {
            Form {
                presetsSection
                framingSection
                photoSection
                exposureSection
                focusSection
                whiteBalanceSection
                Section {
                    Button("Reset All to Auto") {
                        camera.resetToAuto()
                    }
                    .frame(maxWidth: .infinity)
                    .disabled(camera.isCapturingBracket)
                } footer: {
                    Text("Focus, exposure and white balance go back to automatic.")
                }
            }
            .navigationTitle("Camera Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                showExposure()
                focusValue = camera.currentLensPosition
                wbTemp = max(2800, min(8000, camera.whiteBalanceTemperature))
                wbTint = max(-60, min(60, camera.whiteBalanceTint))
            }
        }
    }

    // MARK: - Sections

    private var presetsSection: some View {
        Section {
            ForEach(CameraPreset.allCases) { preset in
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    camera.apply(preset, isXL: isXL)
                    focusStackEnabled = preset.usesFocusStack
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: Self.icon(preset))
                            .font(.title3)
                            .foregroundColor(.cyan)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(preset.title).font(.headline).foregroundColor(.primary)
                                if preset.isRecommended {
                                    Text("Recommended").font(.caption2.bold()).foregroundColor(.cyan)
                                }
                            }
                            Text(preset.explanation)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        if matchedPreset == preset {
                            Image(systemName: "checkmark.circle.fill").foregroundColor(.cyan)
                        }
                    }
                }
                .accessibilityAddTraits(matchedPreset == preset ? .isSelected : [])
            }
            .disabled(isBusy)
        } header: {
            HStack {
                Text("Quick Presets")
                Spacer()
                if matchedPreset == nil {
                    Text("Custom").font(.caption2.bold()).foregroundColor(.secondary)
                }
            }
        }
    }

    private static func icon(_ preset: CameraPreset) -> String {
        switch preset {
        case .turntable: return "rotate.3d"
        case .handheld: return "figure.walk"
        case .macro: return "camera.macro"
        }
    }

    private var framingSection: some View {
        Section {
            Picker("Part Size Framing", selection: Binding(get: { camera.framing.preset }, set: camera.chooseFraming)) {
                ForEach(FramingPreset.allCases) { Text($0.title).tag($0) }
            }
            .disabled(isBusy || camera.sensorMode != .rear48MP)
            LabeledContent("Current Zoom") {
                Text(CameraZoom.label(camera.zoomFactor)).monospacedDigit().foregroundColor(.cyan)
            }
        } header: {
            Text("Framing & Lens")
        } footer: {
            Text("Fill most of the frame with your part while keeping all calibration mat markers visible. You can also tap **1×** / **1.5×** / **2×** or pinch right on the viewfinder.")
        }
    }

    private var photoSection: some View {
        Section("Sensor & Photo Quality") {
            explained("Use **Rear** for almost every part (sharpest 48 MP lens). **Front TrueDepth** is only for quick face or self-held scans.") {
                Picker("Camera", selection: Binding(get: { camera.sensorMode }, set: { camera.configure(mode: $0) })) {
                    ForEach(CaptureSensorMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .disabled(isBusy)
            }

            if camera.proRAWSupported {
                explained("Captures extra highlight and shadow detail for glossy or dark plastic in uneven light. Slower between shots — leave **Off** for fast bursts.") {
                    Toggle("Apple ProRAW Pipeline", isOn: $camera.useAppleProRAW)
                }
            }

            if camera.depthHardwarePresent {
                explained(depthExplanation) {
                    Toggle("Attach LiDAR Depth Map", isOn: $camera.depthCaptureEnabled)
                        .disabled(!camera.depthSupportedOnCurrentLens)
                }
            } else {
                LabeledContent("Depth Hardware", value: "Optional (Not detected)")
                    .foregroundColor(.secondary)
            }

            explained("Takes 3 photos at near, mid, and far focus and blends them into one sharp image. Best for small parts (<60 mm) on a turntable — keep the phone still.") {
                Toggle("3× Macro Focus Stack", isOn: $focusStackEnabled)
            }
        }
    }

    private var depthExplanation: LocalizedStringKey {
        if !camera.depthSupportedOnCurrentLens {
            return "Unavailable on Ultra-Wide or Telephoto — switch back to **1×**–**2×** to use LiDAR."
        }
        if camera.depthCaptureEnabled && !camera.lidarAvailable && !camera.isSwitchingLens {
            return "This iPhone cannot measure depth at \(CameraZoom.label(camera.zoomFactor)). Switch to **1×** to use LiDAR."
        }
        return camera.depthCaptureEnabled
            ? "Photos drop to 12 MP while depth is on. Best when scanning **without** a calibration mat so Studio can estimate size."
            : "Full 48 MP resolution for maximum edge detail. Best **with** a printed calibration mat."
    }

    private var exposureSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                valueRow("ISO", "Brightness — lower = cleaner", String(format: "%.0f", isoValue))
                Slider(value: $isoValue, in: camera.minISO...camera.maxISO) { editing in
                    if !editing { applyExposure() }
                }
                .accessibilityLabel("ISO")
            }

            VStack(alignment: .leading, spacing: 6) {
                let idx = max(0, min(shutterPresets.count - 1, Int(shutterIndex.rounded())))
                valueRow("Shutter Speed", "Faster = less motion blur, aim for 1/125s+", shutterPresets[idx].label)
                Slider(value: $shutterIndex, in: 0...Double(shutterPresets.count - 1), step: 1) { editing in
                    if !editing { applyExposure() }
                }
                .accessibilityLabel("Shutter Speed")
            }

            lockButtons(lock: "Lock Current", auto: "Auto", onLock: lockCurrentExposure, onAuto: camera.unlockExposure)
            Toggle("Lock Exposure & WB Across Rings", isOn: $camera.lockExposureAndWBForRings)
        } header: {
            lockHeader("Exposure (ISO & Shutter)", isLocked: camera.exposureLocked)
        } footer: {
            Text("Lock exposure on a turntable so brightness never flickers as the part rotates. When \"Lock Exposure & WB Across Rings\" is on, auto-turntable scans automatically lock exposure and white balance after metering and unlock when the scan ends.")
        }
    }

    private var focusSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                valueRow("Focus Distance", nil, String(format: "%.2f", focusValue))
                labelledSlider("Close", "Far") {
                    Slider(value: $focusValue, in: 0.0...1.0) { editing in
                        // Only when the finger lifts: at the start this is still the old position.
                        if !editing { camera.applyManualFocus(lensPosition: focusValue) }
                    }
                    .accessibilityLabel("Focus Distance")
                }
            }

            Button("Auto Focus") {
                camera.unlockFocus()
            }
            .buttonStyle(.bordered)
        } header: {
            lockHeader("Manual Focus", isLocked: camera.focusLocked)
        } footer: {
            Text("Locks focus at one exact distance so the lens doesn't hunt on smooth plastic. Tip: you can also tap your part on the viewfinder to focus.")
        }
    }

    private var whiteBalanceSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                valueRow("Warmth (Kelvin)", nil, String(format: "%.0f K", wbTemp))
                // A higher value makes the picture warmer: it tells the camera that the light is bluer.
                labelledSlider("Cool", "Warm") {
                    Slider(value: $wbTemp, in: 2800...8000, step: 100) { editing in
                        if !editing { applyWhiteBalance() }
                    }
                    .accessibilityLabel("Warmth")
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                valueRow("Tint", nil, String(format: "%+.0f", wbTint))
                labelledSlider("Green", "Magenta") {
                    Slider(value: $wbTint, in: -60...60, step: 2) { editing in
                        if !editing { applyWhiteBalance() }
                    }
                    .accessibilityLabel("Tint")
                }
            }

            lockButtons(lock: "Lock WB", auto: "Auto WB", onLock: applyWhiteBalance, onAuto: camera.unlockWhiteBalance)
        } header: {
            lockHeader("White Balance", isLocked: camera.whiteBalanceLocked)
        } footer: {
            Text("Prevents color shifts between warm and cool lighting across a 360° scan so surface textures blend evenly.")
        }
    }

    // MARK: - Parts

    private func explained(_ why: LocalizedStringKey, @ViewBuilder control: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            control()
            Text(why)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private func valueRow(_ title: String, _ subtitle: String?, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundColor(.secondary)
                }
            }
            Spacer()
            Text(value)
                .monospacedDigit()
                .foregroundColor(.cyan)
        }
    }

    private func labelledSlider(_ low: String, _ high: String, @ViewBuilder slider: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(low).font(.caption).foregroundColor(.secondary)
            slider()
            Text(high).font(.caption).foregroundColor(.secondary)
        }
    }

    private func lockButtons(
        lock: String, auto: String, onLock: @escaping () -> Void, onAuto: @escaping () -> Void
    ) -> some View {
        HStack {
            Button(lock, action: onLock)
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
            Spacer()
            Button(auto, action: onAuto)
                .buttonStyle(.bordered)
        }
    }

    private func lockHeader(_ title: String, isLocked: Bool) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(isLocked ? "LOCKED" : "AUTO")
                .font(.caption2.bold())
                .foregroundColor(isLocked ? .orange : .secondary)
        }
    }

    private func applyWhiteBalance() {
        camera.applyManualWhiteBalance(temperature: wbTemp, tint: wbTint)
    }

    /// Keep what the camera uses right now, and show it on the sliders.
    private func lockCurrentExposure() {
        showExposure()
        camera.applyManualExposure(iso: camera.currentISO, shutterSeconds: camera.currentShutterSeconds)
    }

    private func showExposure() {
        isoValue = max(camera.minISO, min(camera.maxISO, camera.currentISO))
        shutterIndex = Double(closestShutterPresetIndex(to: camera.currentShutterSeconds))
    }

    private func applyExposure() {
        let idx = max(0, min(shutterPresets.count - 1, Int(shutterIndex.rounded())))
        camera.applyManualExposure(iso: isoValue, shutterSeconds: shutterPresets[idx].seconds)
    }

    private func closestShutterPresetIndex(to seconds: Double) -> Int {
        var bestIdx = 4
        var bestDiff = Double.greatestFiniteMagnitude
        for (idx, preset) in shutterPresets.enumerated() {
            let diff = abs(preset.seconds - seconds)
            if diff < bestDiff {
                bestDiff = diff
                bestIdx = idx
            }
        }
        return bestIdx
    }
}
