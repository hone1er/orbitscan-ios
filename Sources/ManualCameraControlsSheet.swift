// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// Modular sheet for manual ISO, shutter speed, focus lens position, white balance, ProRAW, and LiDAR depth settings.
struct ManualCameraControlsSheet: View {
    @ObservedObject var camera: PrecisionCameraController
    @Binding var focusStackEnabled: Bool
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

    var body: some View {
        NavigationStack {
            Form {
                Section("Capture Pipeline") {
                    Picker("Sensor", selection: $camera.sensorMode) {
                        ForEach(CaptureSensorMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .onChange(of: camera.sensorMode) { _, newMode in
                        camera.configure(mode: newMode)
                    }

                    if camera.proRAWSupported {
                        Toggle("48MP Apple ProRAW Pipeline", isOn: $camera.useAppleProRAW)
                    }

                    if camera.lidarAvailable {
                        Toggle("Attach LiDAR / Depth Map", isOn: $camera.depthCaptureEnabled)
                        Text(camera.depthCaptureEnabled
                             ? "Photos are 12 MP while depth is on. Useful without the calibration mat, to help judge size."
                             : "Photos are full resolution, for the most detail. Best with the calibration mat.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        LabeledContent("Depth Hardware", value: "Optional (Not detected)")
                            .foregroundColor(.secondary)
                    }

                    Toggle("3× Macro Focus Stack", isOn: $focusStackEnabled)
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("ISO")
                            Spacer()
                            Text(String(format: "%.0f", isoValue))
                                .monospacedDigit()
                                .foregroundColor(.cyan)
                        }
                        Slider(value: $isoValue, in: camera.minISO...camera.maxISO) { editing in
                            if !editing {
                                applyExposure()
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        let idx = max(0, min(shutterPresets.count - 1, Int(shutterIndex.rounded())))
                        HStack {
                            Text("Shutter Speed")
                            Spacer()
                            Text(shutterPresets[idx].label)
                                .monospacedDigit()
                                .foregroundColor(.cyan)
                        }
                        Slider(
                            value: $shutterIndex,
                            in: 0...Double(shutterPresets.count - 1),
                            step: 1
                        ) { editing in
                            if !editing {
                                applyExposure()
                            }
                        }
                    }

                    HStack {
                        Button("Lock Manual AE") {
                            applyExposure()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)

                        Spacer()

                        Button("Auto AE") {
                            camera.unlockExposure()
                        }
                        .buttonStyle(.bordered)
                    }
                } header: {
                    HStack {
                        Text("Exposure (ISO & Shutter)")
                        Spacer()
                        Text(camera.exposureLocked ? "LOCKED" : "AUTO")
                            .font(.caption2.bold())
                            .foregroundColor(camera.exposureLocked ? .orange : .secondary)
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Lens Position (Macro → ∞)")
                            Spacer()
                            Text(String(format: "%.2f", focusValue))
                                .monospacedDigit()
                                .foregroundColor(.cyan)
                        }
                        Slider(value: $focusValue, in: 0.0...1.0) { _ in
                            camera.applyManualFocus(lensPosition: focusValue)
                        }
                    }

                    Button("Auto Focus") {
                        camera.unlockFocus()
                    }
                    .buttonStyle(.bordered)
                } header: {
                    HStack {
                        Text("Manual Focus")
                        Spacer()
                        Text(camera.focusLocked ? "LOCKED" : "AUTO")
                            .font(.caption2.bold())
                            .foregroundColor(camera.focusLocked ? .orange : .secondary)
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Color Temperature")
                            Spacer()
                            Text(String(format: "%.0f K", wbTemp))
                                .monospacedDigit()
                                .foregroundColor(.cyan)
                        }
                        Slider(value: $wbTemp, in: 2800...8000, step: 100) { editing in
                            if !editing {
                                camera.applyManualWhiteBalance(temperature: wbTemp, tint: wbTint)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Tint")
                            Spacer()
                            Text(String(format: "%+.0f", wbTint))
                                .monospacedDigit()
                                .foregroundColor(.cyan)
                        }
                        Slider(value: $wbTint, in: -60...60, step: 2) { editing in
                            if !editing {
                                camera.applyManualWhiteBalance(temperature: wbTemp, tint: wbTint)
                            }
                        }
                    }

                    HStack {
                        Button("Lock WB") {
                            camera.applyManualWhiteBalance(temperature: wbTemp, tint: wbTint)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)

                        Spacer()

                        Button("Auto WB") {
                            camera.unlockWhiteBalance()
                        }
                        .buttonStyle(.bordered)
                    }
                } header: {
                    HStack {
                        Text("White Balance")
                        Spacer()
                        Text(camera.whiteBalanceLocked ? "LOCKED" : "AUTO")
                            .font(.caption2.bold())
                            .foregroundColor(camera.whiteBalanceLocked ? .orange : .secondary)
                    }
                }
            }
            .navigationTitle("Manual Camera Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                isoValue = max(camera.minISO, min(camera.maxISO, camera.currentISO))
                focusValue = camera.currentLensPosition
                wbTemp = max(2800, min(8000, camera.whiteBalanceTemperature))
                wbTint = max(-60, min(60, camera.whiteBalanceTint))
                shutterIndex = Double(closestShutterPresetIndex(to: camera.currentShutterSeconds))
            }
        }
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
