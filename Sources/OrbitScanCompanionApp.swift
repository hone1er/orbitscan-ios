// SPDX-License-Identifier: MPL-2.0
import Combine
import SwiftUI
import UIKit

@main
struct OrbitScanCompanionApp: App {
    var body: some Scene {
        WindowGroup {
            RootView(app: .shared)
                .preferredColorScheme(.dark)
                .tint(StudioTheme.cyan)
        }
    }
}

/// The screens behind the project list.
enum Screen: Hashable {
    case project, photos, cad, pipelines
    case model(ViewerModel.Role?)
    case pipeline(String), run(String)
}

/// Everything that lives as long as the app does. Created once, so the upload queue on disk has exactly one owner
/// and photos still being saved survive closing the camera.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let sync = OrbitSyncManager()
    let camera = PrecisionCameraController()
    let discovery = StudioDiscoveryManager()
    let store: StudioStore
    let link: StudioLink

    @Published private(set) var cameraIsOpen = false
    @Published private(set) var calibrationIsOpen = false
    @Published var path: [Screen] = []

    private var cameraIsConfigured = false
    private var showedOpenProject = false
    private var watchers: Set<AnyCancellable> = []

    private init() {
        store = StudioStore(sync: sync)
        link = StudioLink(sync: sync)
        camera.clockOffsetProvider = { [weak sync] in
            sync?.currentClockOffsetMs ?? 0
        }
        sync.imuAvailableProvider = { [weak camera] in
            camera?.isImuAvailable ?? false
        }
        sync.onImuStreamControl = { [weak camera] enabled, rateHz, onSample in
            camera?.setHighRateImuStream(enabled: enabled, rateHz: rateHz, onSample: onSample)
        }
        ignoreRemoteShutter()
        link.beforeOpenScanner = { [weak self] done in
            guard let self, self.cameraIsOpen else { return done() }
            self.camera.pauseSession(completion: done)
        }

        sync.$liveViewEnabled.removeDuplicates().filter { $0 }
            .sink { [weak self] _ in self?.openCamera() }.store(in: &watchers)
        let autoScanActive = store.$autoScan
            .map { $0?.isActive == true }
            .removeDuplicates()
        autoScanActive.filter { $0 }
            .sink { [weak self] _ in self?.openCamera() }.store(in: &watchers)
        sync.$rigCalibrationRun.compactMap { $0?.active }.removeDuplicates().filter { $0 }
            .sink { [weak self] _ in self?.openCalibration() }.store(in: &watchers)
        // Continue where the user left off, once.
        store.$project.compactMap { $0?.id }.removeDuplicates()
            .sink { [weak self] _ in self?.projectShown() }.store(in: &watchers)
        sync.$needsProject.removeDuplicates().filter { $0 }
            .sink { [weak self] _ in self?.path = [] }.store(in: &watchers)
        sync.$wantsConnection.combineLatest($cameraIsOpen, $calibrationIsOpen, sync.uploads.$isSending)
            .combineLatest(autoScanActive, sync.$imuStreamActive)
            .map { state, scanning, imuStreaming in
                let (wanted, camera, calibrating, sending) = state
                return scanning || camera || calibrating || imuStreaming || (wanted && sending)
            }
            .removeDuplicates()
            // The screen locking would stop the camera, or the sending, in the middle.
            .sink { UIApplication.shared.isIdleTimerDisabled = $0 }.store(in: &watchers)
    }

    private func projectShown() {
        if path.count > 1 {
            path = [.project]
        } else if !showedOpenProject, path.isEmpty {
            path = [.project]
        }
        showedOpenProject = true
    }

    func openCalibration() {
        if cameraIsOpen { cameraIsOpen = false }
        calibrationIsOpen = true
        sync.connectCalibrationChannelIfNeeded()
        if cameraIsConfigured {
            camera.resumeSession()
        } else {
            cameraIsConfigured = true
            camera.configure(mode: camera.sensorMode)
        }
    }

    func closeCalibration() {
        guard calibrationIsOpen else { return }
        calibrationIsOpen = false
        sync.cameraIsOpen = false
        sync.onRigCalibrationCapture = nil
        sync.leaveCalibrationChannelIfNeeded()
        if camera.torchEnabled { camera.setTorch(enabled: false) }
        ignoreRemoteShutter()
        Task {
            while camera.inFlightCaptureCount > 0 || camera.isShutterBusy || camera.isFocusingForCalibration {
                try? await Task.sleep(for: .milliseconds(200))
            }
            if !cameraIsOpen && !calibrationIsOpen { camera.pauseSession() }
        }
    }

    func openCamera() {
        if calibrationIsOpen { closeCalibration() }
        guard !cameraIsOpen else { return }
        cameraIsOpen = true
        if cameraIsConfigured {
            camera.resumeSession()
        } else {
            cameraIsConfigured = true
            camera.configure(mode: camera.sensorMode)
        }
    }

    func closeCamera() {
        guard cameraIsOpen else { return }
        cameraIsOpen = false
        camera.stopContinuousSweep(reason: .cameraClosed)
        sync.stopContinuousSweep(reason: .cameraClosed)
        sync.cameraIsOpen = false
        if sync.liveViewEnabled { sync.setLiveView(enabled: false) }
        if camera.torchEnabled { camera.setTorch(enabled: false) }
        ignoreRemoteShutter()
        Task {
            // Photos that were just taken still need the camera.
            while camera.inFlightCaptureCount > 0 || camera.isCapturingBracket || camera.isContinuousSweepActive || camera.isShutterBusy {
                try? await Task.sleep(for: .milliseconds(200))
            }
            if !cameraIsOpen { camera.pauseSession() }
        }
    }

    /// While the camera is closed, a photo asked for by Studio cannot be taken. Open it, and say so.
    private func ignoreRemoteShutter() {
        sync.onRemoteTorchChange = nil
        sync.onRemoteZoomChange = nil
        sync.onRemoteExposureBiasChange = nil
        sync.onRemoteFocusChange = { [weak self] cmd in
            Task { @MainActor in
                guard let self else { return }
                self.openCamera()
                try? await Task.sleep(for: .milliseconds(350))
                self.camera.applyRemoteFocus(cmd) { pos, locked, source in
                    self.sync.sendFocusComplete(lensPosition: pos, locked: locked, source: source)
                }
            }
        }
        sync.onStartContinuousSweep = nil
        sync.onStopContinuousSweep = nil
        sync.onSetCaptureProfile = nil
        sync.onCapturePhotoRequest = nil
        sync.onScheduledShutter = { [weak self] _, _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.openCamera()
                self.sync.captureProblem = "Studio asked for a photo while the camera was closed. The camera is open now. Take the photo again."
            }
        }
    }
}

struct RootView: View {
    @ObservedObject var app: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            if app.calibrationIsOpen {
                RigCalibrationView(
                    camera: app.camera,
                    sync: app.sync,
                    link: app.link,
                    onDone: app.closeCalibration
                )
                .transition(.move(edge: .bottom))
            } else if app.cameraIsOpen {
                CaptureView(
                    camera: app.camera, sync: app.sync, uploads: app.sync.uploads, store: app.store, link: app.link,
                    onDone: app.closeCamera
                )
                .transition(.move(edge: .bottom))
            } else {
                NavigationStack(path: $app.path) {
                    ProjectsView(app: app, store: app.store, sync: app.sync, link: app.link, uploads: app.sync.uploads)
                        .navigationDestination(for: Screen.self) { screen in
                            switch screen {
                            case .project:
                                ProjectView(app: app, store: app.store, sync: app.sync, uploads: app.sync.uploads)
                            case .photos: PhotosView(store: app.store)
                            case .model(let initialRole): ModelScreen(store: app.store, initialRole: initialRole)
                            case .cad: CadView(store: app.store)
                            case .pipelines: PipelinesView(store: app.store)
                            case .pipeline(let id):
                                PipelineView(store: app.store, id: id) { app.path.append(.run($0)) }
                            case .run(let id): PipelineRunView(store: app.store, id: id)
                            }
                        }
                }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: app.cameraIsOpen)
        .animation(.easeInOut(duration: 0.25), value: app.calibrationIsOpen)
        .studioCanvas()
        .studioSheets(app.link, discovery: app.discovery)
        .modifier(ProblemAlert(store: app.store))
        .modifier(PhotoProblemAlert(sync: app.sync))
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                app.sync.appBecameActive()
                Task { await app.store.refreshAll() }
            case .background:
                app.camera.stopContinuousSweep(reason: .backgrounded)
                app.sync.appEnteredBackground()
            default: break
            }
        }
        .onAppear { app.sync.connectOnLaunch(resolution: app.camera.lastResolution) }
    }
}

private struct ProblemAlert: ViewModifier {
    @ObservedObject var store: StudioStore

    func body(content: Content) -> some View {
        content.alert(
            "That did not work",
            isPresented: Binding(get: { store.problem != nil }, set: { if !$0 { store.problem = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.problem ?? "")
        }
    }
}

/// On every screen: a photo from the library can fail to save while the camera is closed.
private struct PhotoProblemAlert: ViewModifier {
    @ObservedObject var sync: OrbitSyncManager

    func body(content: Content) -> some View {
        content
            .alert(
                "Photo problem",
                isPresented: Binding(get: { sync.captureProblem != nil }, set: { if !$0 { sync.captureProblem = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(sync.captureProblem ?? "")
            }
    }
}
