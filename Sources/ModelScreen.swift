// SPDX-License-Identifier: MPL-2.0
import SceneKit
import SwiftUI

/// Turn the 3D model around, compare its versions, and measure between two points.
struct ModelScreen: View {
    @ObservedObject var store: StudioStore
    let initialRole: ViewerModel.Role?

    @State private var selectedRole: ViewerModel.Role?
    @State private var mesh: STLMesh?
    @State private var displayedModel: ViewerModel?
    @State private var loadedProjectId: String?
    @State private var isLoading = false
    @State private var problem: String?
    @State private var isMeasuring = false
    @State private var points: [SCNVector3] = []
    @State private var showSize = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init(store: StudioStore, initialRole: ViewerModel.Role? = nil) {
        self.store = store
        self.initialRole = initialRole
        _selectedRole = State(initialValue: initialRole)
    }

    /// The phone lies on its side: height is scarce.
    private var isFlat: Bool { verticalSizeClass == .compact }

    private var files: [ViewerModel] { ViewerModel.list(project: store.project, cadJob: store.cadJob) }
    private var file: ViewerModel? {
        files.first { $0.role == selectedRole }
            ?? ViewerModel.initialSelection(in: files, preferred: initialRole, project: store.project)
    }
    private var hasAlignedCad: Bool { files.contains { $0.isCad && $0.toScanTransform != nil } }
    private var loadKey: String { "\(store.project?.id ?? "")|\(file?.path ?? "")#\(file?.versionTag ?? "")" }

    private var distance: Double? {
        guard points.count == 2 else { return nil }
        let (a, b) = (points[0], points[1])
        return Double(simd_distance(SIMD3(a.x, a.y, a.z), SIMD3(b.x, b.y, b.z)))
    }

    var body: some View {
        ZStack {
            StudioTheme.canvasBackground
            if let mesh, let displayedModel {
                ModelSceneView(
                    mesh: mesh,
                    meshIdentity: "\(displayedModel.path)#\(displayedModel.versionTag)",
                    modelTransform: displayedModel.toScanTransform,
                    isCad: displayedModel.isCad,
                    hasAlignedCad: hasAlignedCad,
                    projectId: loadedProjectId ?? "",
                    isMeasuring: isMeasuring,
                    points: $points
                )
                .ignoresSafeArea(edges: .bottom)
                .accessibilityLabel("3D model")
                .accessibilityHint("Drag to turn, pinch to zoom")

                if isLoading {
                    ProgressView("Loading…")
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                } else if let problem {
                    VStack(spacing: 8) {
                        Text(problem)
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                        Button("Try Again") { Task { await load() } }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                    .padding(14)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding()
                }
            } else if let problem {
                ContentUnavailableView {
                    Label("The model could not be shown", systemImage: "cube.transparent")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            } else {
                ProgressView("Loading the model…")
            }
        }
        .safeAreaInset(edge: .top) {
            if files.count > 1, !isFlat {
                versionPicker
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(StudioTheme.bg2.opacity(0.95))
            }
        }
        .safeAreaInset(edge: .bottom) { footer }
        .navigationTitle(file?.title ?? "3D Model")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(StudioTheme.bg2.opacity(0.95), for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            if files.count > 1, isFlat {
                ToolbarItem(placement: .principal) { versionPicker.frame(width: 320) }
            }
            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: $isMeasuring) { Label("Measure", systemImage: "ruler") }
                    .disabled(mesh == nil)
            }
        }
        .onChange(of: isMeasuring) { points = [] }
        .task { if store.cadJob == nil { await store.loadCad() } }
        .task(id: loadKey) { await load() }
        .sheet(isPresented: $showSize) {
            if let model = store.project?.model { SizeSheet(store: store, model: model, measured: distance) }
        }
    }

    private var versionPicker: some View {
        Picker("Version", selection: Binding(get: { file?.role }, set: { selectedRole = $0 })) {
            ForEach(files) { Text($0.title).tag(Optional($0.role)) }
        }
        .pickerStyle(.segmented)
    }

    private var footer: some View {
        let layout = isFlat ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 6))
        return layout {
            if isMeasuring {
                if let distance {
                    if hasRealSize {
                        Text(String(format: "%.1f mm", distance)).font(.title2.bold().monospacedDigit())
                    }
                    HStack(spacing: 10) {
                        Button(hasRealSize ? "Correct This Distance" : "Enter the Real Distance") { showSize = true }
                            .buttonStyle(.borderedProminent)
                        clearButton
                    }
                } else {
                    HStack(spacing: 10) {
                        Text(points.isEmpty ? "Tap the first point" : "Tap the second point")
                        if !points.isEmpty { clearButton }
                    }
                }
            } else if let size = (hasRealSize || displayedModel?.isCad == true) ? meshSize : nil {
                Text(size).monospacedDigit()
                if displayedModel?.role == .cadDraft {
                    Text("CAD draft · not promoted")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if mesh != nil {
                Text("Real size not set yet").foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, isFlat ? 6 : 12)
        .background(StudioTheme.bg2.opacity(0.95))
    }

    private var clearButton: some View {
        Button("Clear") { points = [] }
            .buttonStyle(.bordered)
            .accessibilityLabel("Clear the measuring points")
    }

    private var hasRealSize: Bool { store.project?.model?.hasRealSize ?? false }

    private var meshSize: String? {
        mesh.map { mesh in
            let size = mesh.high - mesh.low
            return String(format: "%.1f × %.1f × %.1f mm", size.x, size.y, size.z)
        }
    }

    private func load() async {
        guard let file else {
            problem = "There is no 3D model in this project yet."
            isLoading = false
            return
        }
        if store.project?.id != loadedProjectId {
            mesh = nil
            displayedModel = nil
        }
        isLoading = true
        problem = nil
        points = []
        do {
            let loaded = try await store.mesh(file.path)
            if !Task.isCancelled {
                mesh = loaded
                displayedModel = file
                loadedProjectId = store.project?.id
                isLoading = false
            }
        } catch {
            // Switching versions cancels the download of the one before.
            if !Task.isCancelled {
                problem = error.localizedDescription
                isLoading = false
            }
        }
    }
}

private struct ModelSceneView: UIViewRepresentable {
    let mesh: STLMesh
    let meshIdentity: String
    let modelTransform: AlignmentMatrix?
    let isCad: Bool
    let hasAlignedCad: Bool
    let projectId: String
    let isMeasuring: Bool
    @Binding var points: [SCNVector3]

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// The narrower side of the screen decides how much fits.
    final class FittingView: SCNView {
        override func layoutSubviews() {
            super.layoutSubviews()
            pointOfView?.camera?.projectionDirection = bounds.width < bounds.height ? .horizontal : .vertical
        }
    }

    func makeUIView(context: Context) -> SCNView {
        let view = FittingView()
        view.backgroundColor = .clear
        view.antialiasingMode = .multisampling4X
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.scene = context.coordinator.makeScene()
        view.pointOfView = context.coordinator.camera
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.worldUp = SCNVector3(0, 0, 1)
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
        context.coordinator.parent = self
        context.coordinator.apply(
            mesh: mesh,
            meshIdentity: meshIdentity,
            modelTransform: modelTransform,
            isCad: isCad,
            hasAlignedCad: hasAlignedCad,
            projectId: projectId,
            to: view
        )
        context.coordinator.showPoints(points, size: mesh.radius)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.apply(
            mesh: mesh,
            meshIdentity: meshIdentity,
            modelTransform: modelTransform,
            isCad: isCad,
            hasAlignedCad: hasAlignedCad,
            projectId: projectId,
            to: view
        )
        context.coordinator.showPoints(points, size: mesh.radius)
    }

    final class Coordinator: NSObject {
        var parent: ModelSceneView?
        let camera = SCNNode()
        private let model = SCNNode()
        private let marks = SCNNode()
        private var lastMeshIdentity: String?
        private var lastProjectId: String?
        private var lastHasAlignedCad = false
        private var hasFramedCamera = false
        private var projectOriginOffset = SIMD3<Float>(repeating: 0)

        /// The scene keeps Studio's coordinates, in millimetres with Z up, so distances need no conversion.
        func makeScene() -> SCNScene {
            let scene = SCNScene()
            scene.rootNode.addChildNode(model)
            scene.rootNode.addChildNode(marks)
            camera.camera = SCNCamera()
            camera.camera?.fieldOfView = 40
            camera.camera?.automaticallyAdjustsZRange = true
            scene.rootNode.addChildNode(camera)
            return scene
        }

        func apply(
            mesh: STLMesh,
            meshIdentity: String,
            modelTransform: AlignmentMatrix?,
            isCad: Bool,
            hasAlignedCad: Bool,
            projectId: String,
            to view: SCNView
        ) {
            let projectChanged = projectId != lastProjectId
            let needsGeometry = meshIdentity != lastMeshIdentity || projectChanged || hasAlignedCad != lastHasAlignedCad
            guard needsGeometry else { return }

            let isNewProject = projectChanged || !hasFramedCamera
            let rawTransform = (hasAlignedCad && isCad ? modelTransform?.simd : nil) ?? matrix_identity_float4x4

            let finalTransform: simd_float4x4
            if hasAlignedCad {
                if isNewProject || hasAlignedCad != lastHasAlignedCad {
                    let center4 = rawTransform * SIMD4(mesh.center.x, mesh.center.y, mesh.center.z, 1)
                    var minZ = Float.greatestFiniteMagnitude
                    for x in [mesh.low.x, mesh.high.x] {
                        for y in [mesh.low.y, mesh.high.y] {
                            for z in [mesh.low.z, mesh.high.z] {
                                let p = rawTransform * SIMD4(x, y, z, 1)
                                minZ = min(minZ, p.z)
                            }
                        }
                    }
                    projectOriginOffset = SIMD3(-center4.x, -center4.y, -minZ)
                }
                finalTransform = Self.translation(projectOriginOffset) * rawTransform
            } else {
                finalTransform = Self.translation(SIMD3(-mesh.center.x, -mesh.center.y, -mesh.low.z))
            }

            let count = mesh.corners.count
            let material = SCNMaterial()
            material.diffuse.contents = isCad
                ? UIColor(red: 0.74, green: 0.84, blue: 0.94, alpha: 1)
                : UIColor(white: 0.78, alpha: 1)
            material.lightingModel = .blinn
            material.specular.contents = UIColor(white: 0.25, alpha: 1)
            material.isDoubleSided = true
            let geometry = SCNGeometry(
                sources: [Self.source(mesh.corners, .vertex), Self.source(mesh.normals, .normal)],
                elements: [SCNGeometryElement(indices: (0..<Int32(count)).map { $0 }, primitiveType: .triangles)]
            )
            geometry.materials = [material]

            SCNTransaction.begin()
            SCNTransaction.disableActions = true
            model.geometry = geometry
            model.simdTransform = finalTransform
            SCNTransaction.commit()

            if isNewProject {
                let c4 = finalTransform * SIMD4(mesh.center.x, mesh.center.y, mesh.center.z, 1)
                let worldCenter = SIMD3(c4.x, c4.y, c4.z)
                let distance = mesh.radius * 3.1
                let direction = simd_normalize(SIMD3<Float>(0.55, -1, 0.5))
                camera.simdPosition = worldCenter + direction * distance
                camera.simdLook(at: worldCenter, up: SIMD3(0, 0, 1), localFront: SIMD3(0, 0, -1))
                view.defaultCameraController.target = SCNVector3(worldCenter.x, worldCenter.y, worldCenter.z)
                hasFramedCamera = true
            }

            lastMeshIdentity = meshIdentity
            lastProjectId = projectId
            lastHasAlignedCad = hasAlignedCad
        }

        private static func translation(_ offset: SIMD3<Float>) -> simd_float4x4 {
            simd_float4x4(columns: (
                SIMD4(1, 0, 0, 0),
                SIMD4(0, 1, 0, 0),
                SIMD4(0, 0, 1, 0),
                SIMD4(offset.x, offset.y, offset.z, 1)
            ))
        }

        private static func source(_ values: [SIMD3<Float>], _ semantic: SCNGeometrySource.Semantic) -> SCNGeometrySource {
            let stride = MemoryLayout<SIMD3<Float>>.stride
            return SCNGeometrySource(
                data: values.withUnsafeBytes { Data($0) }, semantic: semantic, vectorCount: values.count,
                usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: stride
            )
        }

        @objc func tapped(_ tap: UITapGestureRecognizer) {
            guard let parent, parent.isMeasuring, let view = tap.view as? SCNView else { return }
            let options: [SCNHitTestOption: Any] = [.rootNode: model, .backFaceCulling: false]
            guard let hit = view.hitTest(tap.location(in: view), options: options).first else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            parent.points = parent.points.count == 2 ? [hit.worldCoordinates] : parent.points + [hit.worldCoordinates]
        }

        func showPoints(_ points: [SCNVector3], size: Float) {
            marks.childNodes.forEach { $0.removeFromParentNode() }
            for point in points {
                let ball = SCNNode(geometry: SCNSphere(radius: CGFloat(size * 0.02)))
                ball.geometry?.materials = [Self.markMaterial]
                ball.position = point
                marks.addChildNode(ball)
            }
            guard points.count == 2 else { return }
            let a = SIMD3(points[0].x, points[0].y, points[0].z), b = SIMD3(points[1].x, points[1].y, points[1].z)
            let length = simd_distance(a, b)
            guard length > 0 else { return }
            let line = SCNNode(geometry: SCNCylinder(radius: CGFloat(size * 0.006), height: CGFloat(length)))
            line.geometry?.materials = [Self.markMaterial]
            line.simdPosition = (a + b) / 2
            line.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: (b - a) / length)
            marks.addChildNode(line)
        }

        /// Drawn over the model, so a line through the part stays visible.
        private static let markMaterial: SCNMaterial = {
            let material = SCNMaterial()
            material.diffuse.contents = UIColor.systemOrange
            material.lightingModel = .constant
            material.readsFromDepthBuffer = false
            return material
        }()
    }
}
