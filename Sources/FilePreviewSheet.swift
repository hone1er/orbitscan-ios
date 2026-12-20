// SPDX-License-Identifier: MPL-2.0
import PDFKit
import SceneKit
import SwiftUI
import UIKit

/// In-app preview for any Studio file, render, source text, STEP, PDF, or STL BEFORE downloading/sharing.
struct FilePreviewSheet: View {
    @ObservedObject var store: StudioStore
    let file: PreviewableFile
    var version = ""

    @Environment(\.dismiss) private var dismiss
    @State private var textContent: String?
    @State private var textTruncated = false
    @State private var totalBytes = 0
    @State private var copied = false
    @State private var mesh: STLMesh?
    @State private var pdfURL: URL?
    @State private var tempFolder: URL?
    @State private var loadError: String?
    @State private var isLoading = false
    @State private var shared: SharedFile?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                headerStrip
                Divider().overlay(StudioTheme.borderSubtle)
                contentBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .studioCanvas()
            .navigationTitle(file.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(StudioTheme.bg2.opacity(0.96), for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        shareFile()
                    } label: {
                        if store.busy.contains(.share) {
                            ProgressView()
                        } else {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                    }
                    .disabled(store.busy.contains(.share))
                    .accessibilityLabel("Download and share \(file.name)")
                }
            }
            .sheet(item: $shared) { ActivitySheet(url: $0.url) }
            .task(id: "\(file.id)#\(version)") { await loadPreview() }
            .onDisappear { cleanupTemp() }
        }
    }

    private var headerStrip: some View {
        HStack(spacing: 8) {
            StudioBadge(text: file.badgeLabel, color: badgeColor)
            Text(previewLabel)
                .font(.caption)
                .foregroundStyle(StudioTheme.muted)
            Spacer()
            if file.kind == .text, let textContent {
                Button {
                    UIPasteboard.general.string = textContent
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.6))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(StudioTheme.cyan)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(StudioTheme.bg2)
    }

    @ViewBuilder
    private var contentBody: some View {
        switch file.kind {
        case .image:
            ZoomablePicture(store: store, path: file.inlinePath, version: version)
                .background(StudioTheme.bg)
        case .text:
            textBody
        case .mesh:
            meshBody
        case .pdf:
            pdfBody
        case .other:
            ContentUnavailableView {
                Label("Preview unavailable", systemImage: "doc")
            } description: {
                Text("This \(file.badgeLabel) file can’t be previewed inline. Tap Download & Share if you want to open it in another app.")
            } actions: {
                Button {
                    shareFile()
                } label: {
                    Label("Download & Share", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(StudioPrimaryButtonStyle())
                .frame(maxWidth: 260)
                .disabled(store.busy.contains(.share))
            }
        }
    }

    @ViewBuilder
    private var textBody: some View {
        if isLoading {
            ProgressView("Loading preview…")
        } else if let loadError {
            errorView(loadError)
        } else if let textContent {
            ScrollView([.vertical, .horizontal]) {
                VStack(alignment: .leading, spacing: 10) {
                    if textTruncated {
                        Label(
                            "Showing the first 512 KB of \(ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)). Tap Share to get the full file.",
                            systemImage: "info.circle"
                        )
                        .font(.caption)
                        .foregroundStyle(StudioTheme.amber)
                    }
                    Text(textContent.isEmpty ? "(Empty file)" : textContent)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(StudioTheme.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(14)
                .background(StudioTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(StudioTheme.borderSubtle, lineWidth: 1)
                )
                .padding(14)
            }
        } else {
            ProgressView("Loading preview…")
        }
    }

    @ViewBuilder
    private var meshBody: some View {
        if isLoading {
            ProgressView("Loading 3D preview…")
        } else if let loadError {
            errorView(loadError)
        } else if let mesh {
            VStack(spacing: 0) {
                EmbeddedSTLSceneView(mesh: mesh)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("3D preview of \(file.name)")
                    .accessibilityHint("Drag to rotate, pinch to zoom")
                let dims = mesh.high - mesh.low
                HStack {
                    Text(String(format: "%.1f × %.1f × %.1f mm", dims.x, dims.y, dims.z))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(StudioTheme.text)
                    Spacer()
                    Text("\(mesh.triangleCount) tris")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(StudioTheme.muted)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(StudioTheme.bg2)
            }
        } else {
            ProgressView("Loading 3D preview…")
        }
    }

    @ViewBuilder
    private var pdfBody: some View {
        if isLoading {
            ProgressView("Loading PDF preview…")
        } else if let loadError {
            errorView(loadError)
        } else if let pdfURL {
            PDFKitPreview(url: pdfURL)
                .background(StudioTheme.bg)
        } else {
            ProgressView("Loading PDF preview…")
        }
    }

    private func errorView(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Could not load preview", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { Task { await loadPreview() } }
                .buttonStyle(.borderedProminent)
                .tint(StudioTheme.blue)
        }
    }

    private var badgeColor: Color {
        switch file.kind {
        case .image: return StudioTheme.cyan
        case .text: return StudioTheme.sky
        case .mesh: return StudioTheme.green
        case .pdf: return StudioTheme.amber
        case .other: return StudioTheme.muted
        }
    }

    private var previewLabel: String {
        switch file.kind {
        case .image: return "Pinch or double-tap to zoom"
        case .text: return "Safe plain-text preview"
        case .mesh: return "Interactive 3D preview"
        case .pdf: return "In-app PDF preview"
        case .other: return "Download required"
        }
    }

    private func loadPreview() async {
        loadError = nil
        switch file.kind {
        case .image, .other:
            return
        case .text:
            isLoading = true
            defer { isLoading = false }
            do {
                let result = try await store.previewText(file.path)
                if !Task.isCancelled {
                    textContent = result.text
                    textTruncated = result.truncated
                    totalBytes = result.totalBytes
                }
            } catch {
                if !Task.isCancelled { loadError = error.localizedDescription }
            }
        case .mesh:
            isLoading = true
            defer { isLoading = false }
            do {
                let loaded = try await store.mesh(file.path)
                if !Task.isCancelled { mesh = loaded }
            } catch {
                if !Task.isCancelled { loadError = error.localizedDescription }
            }
        case .pdf:
            isLoading = true
            defer { isLoading = false }
            do {
                let url = try await store.downloadForPreview(file.path, name: file.name)
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                } else {
                    cleanupTemp()
                    tempFolder = url.deletingLastPathComponent()
                    pdfURL = url
                }
            } catch {
                if !Task.isCancelled { loadError = error.localizedDescription }
            }
        }
    }

    private func shareFile() {
        Task {
            if let url = await store.fileToShare(file.path, name: file.name) {
                shared = SharedFile(url: url)
            }
        }
    }

    private func cleanupTemp() {
        if let tempFolder {
            try? FileManager.default.removeItem(at: tempFolder)
            self.tempFolder = nil
        }
        pdfURL = nil
    }
}

private struct PDFKitPreview: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = UIColor(StudioTheme.bg)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
        }
    }
}

private struct EmbeddedSTLSceneView: UIViewRepresentable {
    let mesh: STLMesh

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.antialiasingMode = .multisampling4X
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.worldUp = SCNVector3(0, 0, 1)

        let scene = SCNScene()
        let node = SCNNode()
        let material = SCNMaterial()
        material.diffuse.contents = UIColor(red: 0.72, green: 0.85, blue: 0.96, alpha: 1)
        material.lightingModel = .blinn
        material.specular.contents = UIColor(white: 0.28, alpha: 1)
        material.isDoubleSided = true

        let stride = MemoryLayout<SIMD3<Float>>.stride
        let vertices = SCNGeometrySource(
            data: mesh.corners.withUnsafeBytes { Data($0) },
            semantic: .vertex,
            vectorCount: mesh.corners.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: 4,
            dataOffset: 0,
            dataStride: stride
        )
        let normals = SCNGeometrySource(
            data: mesh.normals.withUnsafeBytes { Data($0) },
            semantic: .normal,
            vectorCount: mesh.normals.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: 4,
            dataOffset: 0,
            dataStride: stride
        )
        let indices = SCNGeometryElement(indices: (0..<Int32(mesh.corners.count)).map { $0 }, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: [vertices, normals], elements: [indices])
        geometry.materials = [material]
        node.geometry = geometry
        node.simdPosition = SIMD3(-mesh.center.x, -mesh.center.y, -mesh.low.z)
        scene.rootNode.addChildNode(node)

        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.fieldOfView = 40
        camera.camera?.automaticallyAdjustsZRange = true
        let target = SIMD3<Float>(0, 0, (mesh.high.z - mesh.low.z) / 2)
        let distance = max(mesh.radius * 3.1, 10)
        let dir = simd_normalize(SIMD3<Float>(0.55, -1, 0.5))
        camera.simdPosition = target + dir * distance
        camera.simdLook(at: target, up: SIMD3(0, 0, 1), localFront: SIMD3(0, 0, -1))
        scene.rootNode.addChildNode(camera)

        view.scene = scene
        view.pointOfView = camera
        view.defaultCameraController.target = SCNVector3(target.x, target.y, target.z)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {}
}
