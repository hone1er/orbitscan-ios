// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import UIKit

/// Dedicated full-screen AutoRig kinematic calibration view.
/// Runs over an isolated non-project channel and uploads directly to `/api/rig/calibrate/upload`
/// so zero calibration photos are ever added to a scan project.
struct RigCalibrationView: View {
    @ObservedObject var camera: PrecisionCameraController
    @ObservedObject var sync: OrbitSyncManager
    @ObservedObject var link: StudioLink
    let onDone: () -> Void

    @State private var rigConnected = false
    @State private var armHomed = false
    @State private var rigProfile = "xl_450"
    @State private var starting = false
    @State private var errorMsg: String?
    @State private var localStatus = "Mount iPhone on AutoRig arm, clear the platter, and tap Start."
    @State private var lastUploadedMarkers: Int?
    @State private var busyUploading = false

    private var run: RigCalibrationRunState? { sync.rigCalibrationRun }
    private var isActive: Bool { run?.active == true || starting }

    var body: some View {
        ZStack {
            CameraPreviewView(camera: camera)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                headerBar
                Spacer()
                bottomControlCard
            }
            .padding()
        }
        .background(Color.black)
        .onAppear {
            sync.cameraIsOpen = true
            wireCalibrationCapture()
            Task {
                await refreshRigStatus()
                if sync.rigCalibrationRun?.active != true {
                    camera.runCalibrationFocusSweep { pos in
                        localStatus = String(format: "Focused on platter markers (lens %.2f)", pos)
                    }
                }
            }
        }
        .onDisappear {
            sync.onRigCalibrationCapture = nil
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Button(action: onDone) {
                Image(systemName: "chevron.left")
                    .font(.body.bold())
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .disabled(isActive)
            .accessibilityLabel("Close calibration")

            VStack(alignment: .leading, spacing: 1) {
                Text("AutoRig Calibration")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                Text("No project photos saved")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
            }

            Spacer()

            HStack(spacing: 6) {
                Circle()
                    .fill(rigConnected ? (armHomed ? Color.green : Color.orange) : Color.red)
                    .frame(width: 8, height: 8)
                Text(rigConnected ? (armHomed ? "Rig Homed" : "Needs Home") : "Rig Offline")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }
    }

    private var bottomControlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Zoom & focus controls
            HStack(spacing: 8) {
                ForEach([0.5, 1.0, 1.5], id: \.self) { z in
                    let selected = abs(camera.zoomFactor - z) < 0.08
                    Button {
                        camera.setRemoteZoom(z)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            camera.runCalibrationFocusSweep()
                        }
                    } label: {
                        Text(z == 0.5 ? "0.5×" : (z == 1.0 ? "1×" : "1.5×"))
                            .font(.caption.weight(.bold))
                            .foregroundStyle(selected ? .black : .white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(selected ? StudioTheme.cyan : Color.white.opacity(0.14), in: Capsule())
                    }
                    .disabled(isActive)
                }
                Spacer()
                Button {
                    camera.runCalibrationFocusSweep { pos in
                        localStatus = String(format: "Focused on platter markers (lens %.2f)", pos)
                    }
                } label: {
                    HStack(spacing: 5) {
                        if camera.isFocusingForCalibration {
                            ProgressView().tint(.white).scaleEffect(0.75)
                        } else {
                            Image(systemName: "viewfinder")
                        }
                        Text(camera.isFocusingForCalibration ? "Focusing…" : "Focus Platter")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.white.opacity(0.16), in: Capsule())
                }
                .disabled(camera.isFocusingForCalibration || isActive)
            }

            if let run, run.active {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: Double(run.pct), total: 100.0)
                        .tint(StudioTheme.cyan)
                    HStack {
                        Text(run.message.isEmpty ? "Calibrating…" : run.message)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        Spacer()
                        if let m = lastUploadedMarkers {
                            Text("\(m) mkrs")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(StudioTheme.cyan)
                        }
                    }
                }
            } else if let run, run.phase == "done", let rms = run.rmsMm {
                resultCard(run: run, rms: rms)
            } else {
                Text(localStatus)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
            }

            if let errorMsg {
                Text(errorMsg)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack(spacing: 10) {
                if isActive {
                    Button {
                        Task {
                            await sync.stopRigCalibration()
                            starting = false
                        }
                    } label: {
                        Label("EMERGENCY STOP", systemImage: "stop.fill")
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    if rigConnected && !armHomed {
                        Button("Home Arm") {
                            Task {
                                do {
                                    try await sync.homeRig()
                                    await refreshRigStatus()
                                } catch {
                                    errorMsg = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(.orange)
                    }
                    Button {
                        startRun()
                    } label: {
                        Label(
                            run?.phase == "done" ? "Re-Run Calibration" : "Start Calibration",
                            systemImage: "scope"
                        )
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioTheme.cyan)
                    .disabled(!sync.studioReady || !rigConnected || !armHomed || busyUploading)

                    if run?.phase == "done" {
                        Button("Done", action: onDone)
                            .buttonStyle(.bordered)
                            .tint(.white)
                    }
                }
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(Color.white.opacity(0.15), lineWidth: 1)
        )
    }

    private func resultCard(run: RigCalibrationRunState, rms: Double) -> some View {
        let statusLower = run.calStatus?.lowercased()
        let badgeColor: Color
        if let st = statusLower {
            badgeColor = st == "green" ? .green : (st == "amber" ? .orange : .red)
        } else {
            badgeColor = rms <= 0.50 ? .green : .orange
        }

        var detailParts: [String] = []
        if let r4k = run.kinematicReprojRms4kPx {
            detailParts.append(String(format: "2D Reproj %.2f px @4K", r4k))
        }
        if let rot = run.rotationRmsDeg {
            detailParts.append(String(format: "Rot %.2f°", rot))
        }
        if let sc = run.armAngleScale {
            detailParts.append(String(format: "Arm Scale %.4f×", sc))
        }
        if let sag = run.armSagCosDeg, abs(sag) >= 0.1 {
            detailParts.append(String(format: "Arm Sag %+.1f°", sag))
        }
        if let cam = run.camCenterRmsMm, abs(cam - rms) >= 0.01 {
            detailParts.append(String(format: "Cam ±%.2f mm", cam))
        }

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(String(format: "RMS ±%.2f mm", rms))
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(badgeColor)
                if let st = run.calStatus {
                    StudioBadge(text: st.uppercased(), color: badgeColor)
                }
                Spacer()
                if let n = run.poseCount {
                    Text("\(n) poses")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !detailParts.isEmpty {
                Text(detailParts.joined(separator: " · "))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))
            }
            if let note = run.armScaleNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            if let warning = run.turntableSlipWarning {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                    Text(warning)
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.22), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.red.opacity(0.65), lineWidth: 1)
                )
            }
            HStack(spacing: 12) {
                if let f35 = run.focal35mmEquiv {
                    Text(String(format: "Lens %.1f mm eq", f35))
                }
                if let pol = run.markerPolarity {
                    Text(pol == "inverted" ? "Inverted White-on-Black" : "Standard Black-on-White")
                }
            }
            .font(.caption)
            .foregroundStyle(.white.opacity(0.8))
        }
        .padding(10)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private func wireCalibrationCapture() {
        sync.onRigCalibrationCapture = { req, _ in
            guard req.isRigCalibration,
                  let runId = req.runId,
                  let pairId = req.shotId else { return }
            let captureAction = {
                busyUploading = true
                camera.captureFullResolutionPhoto(
                    shotId: pairId,
                    remoteMeta: req,
                    exposed: {
                        sync.sendShutterCaptured(shotId: pairId)
                    }
                ) { _, payload in
                    guard let payload else {
                        DispatchQueue.main.async { busyUploading = false }
                        return
                    }
                    sync.uploadCalibrationPhoto(payload: payload, runId: runId, pairId: pairId) { result in
                        busyUploading = false
                        switch result {
                        case .success(let info):
                            if let m = info["detected_markers"] as? Int {
                                lastUploadedMarkers = m
                            } else if let n = info["detected_markers"] as? NSNumber {
                                lastUploadedMarkers = n.intValue
                            }
                            if let sh = (info["sharpness_global"] as? NSNumber)?.doubleValue {
                                localStatus = String(format: "Shot %@ · %d mkrs · sharp %.0f", pairId, lastUploadedMarkers ?? 0, sh)
                            }
                        case .failure(let err):
                            errorMsg = "Upload failed: \(err.localizedDescription)"
                        }
                    }
                }
            }
            if req.refocusSweep {
                camera.runCalibrationFocusSweep { _ in
                    captureAction()
                }
            } else {
                captureAction()
            }
        }
    }

    private func refreshRigStatus() async {
        guard let info = await sync.fetchRigCalibrationStatus() else { return }
        let rig = info["rig"] as? [String: Any]
        rigConnected = (rig?["connected"] as? Bool) ?? false
        armHomed = (rig?["arm_homed"] as? Bool) ?? false
        rigProfile = (rig?["rig_profile"] as? String) ?? "xl_450"
    }

    private func startRun() {
        errorMsg = nil
        starting = true
        lastUploadedMarkers = nil
        let matPreset = rigProfile.contains("xl") ? "xl_450" : "standard"
        let zoom = camera.zoomFactor
        let model = UIDevice.current.model
        Task {
            do {
                _ = try await sync.startRigCalibration(matPreset: matPreset, lensZoom: zoom, phoneModel: model)
            } catch {
                errorMsg = error.localizedDescription
            }
            starting = false
            await refreshRigStatus()
        }
    }
}
