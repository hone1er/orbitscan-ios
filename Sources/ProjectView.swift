// SPDX-License-Identifier: MPL-2.0
import PhotosUI
import SwiftUI

/// The open project, from photos to a printable part. The button for the next step stands out.
struct ProjectView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var store: StudioStore
    @ObservedObject var sync: OrbitSyncManager
    @ObservedObject var uploads: UploadQueue

    @State private var showUploads = false

    // Sheets and `onChange` below go on one row, never on a Section: SwiftUI would copy them to each of its rows.
    var body: some View {
        Group {
            if let project = store.project {
                List {
                    if !sync.studioReady {
                        Section { ReconnectRow(sync: sync, link: app.link) }
                            .listRowBackground(StudioTheme.card)
                    }
                    PhotosSection(
                        app: app, store: store, sync: sync, project: project,
                        waiting: waiting(for: project), showUploads: $showUploads
                    )
                    .listRowBackground(StudioTheme.card)
                    ModelSection(store: store, project: project, waiting: waiting(for: project))
                        .listRowBackground(StudioTheme.card)
                    if let model = project.model {
                        SizeSection(store: store, project: project, model: model)
                            .listRowBackground(StudioTheme.card)
                        ImproveSection(store: store, project: project)
                            .listRowBackground(StudioTheme.card)
                        ShareSection(store: store, project: project, model: model)
                            .listRowBackground(StudioTheme.card)
                        PipelineSection(store: store)
                            .listRowBackground(StudioTheme.card)
                    }
                }
                .studioListStyle()
                .navigationTitle(project.name)
                .refreshable { await store.refreshAll() }
            } else {
                ProgressView("Opening the project…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .studioCanvas()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showUploads) { PendingUploadsSheet(sync: sync, uploads: uploads) }
    }

    private func waiting(for project: ProjectDetail) -> Int {
        uploads.items.filter { $0.sessionId == project.id }.count
    }
}

extension View {
    /// The one thing to do next is filled in; everything else is quieter.
    @ViewBuilder
    func stepButton(isNext: Bool) -> some View {
        if isNext {
            buttonStyle(StudioPrimaryButtonStyle())
                .listRowSeparator(.hidden)
        } else {
            buttonStyle(.bordered)
                .controlSize(.large)
                .tint(StudioTheme.cyan)
                .listRowSeparator(.hidden)
        }
    }
}

/// A button as wide as the screen, with a spinner while it works.
private struct WideLabel: View {
    let title: String
    let icon: String
    var isBusy = false

    var body: some View {
        HStack {
            if isBusy { ProgressView() } else { Image(systemName: icon) }
            Text(title)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Photos

private struct PhotosSection: View {
    let app: AppModel
    let store: StudioStore
    let sync: OrbitSyncManager
    let project: ProjectDetail
    let waiting: Int
    @Binding var showUploads: Bool

    @State private var picked: [PhotosPickerItem] = []
    @State private var importing = 0
    @State private var importNote: String?

    var body: some View {
        Section {
            if !project.photos.isEmpty {
                NavigationLink(value: Screen.photos) {
                    HStack(spacing: 4) {
                        ForEach(project.photos.suffix(4).reversed()) { photo in
                            StudioPicture(store: store, path: photo.thumbnailPath)
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        Spacer()
                        Text("\(project.photos.count)").foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("All \(project.photos.count) photos")
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            }
            if project.model == nil { Text(project.photoAdvice) }
            if waiting > 0 {
                Button { showUploads = true } label: {
                    Label("\(waiting) still on this iPhone", systemImage: "arrow.up.circle")
                }
            }
            Button { app.openCamera() } label: { WideLabel(title: "Take Photos", icon: "camera.fill") }
                .stepButton(isNext: NextStep.of(project) == .takePhotos)
            PhotosPicker(selection: $picked, matching: .images, preferredItemEncoding: .current) {
                if importing > 0 {
                    Label("Adding \(importing)…", systemImage: "photo.on.rectangle")
                } else {
                    Label("Add from Photos", systemImage: "photo.on.rectangle")
                }
            }
            .disabled(importing > 0)
            .onChange(of: picked) { _, items in add(items) }
            if let importNote { Text(importNote).font(.footnote).foregroundStyle(.orange) }
        } header: {
            Text("Photos")
        }
    }

    private func add(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        // Remember the project now: another one may be open by the time the last photo is read.
        let target = sync.captureTarget(sessionId: project.id)
        picked = []
        importing = items.count
        importNote = nil
        Task {
            var unreadable = 0
            for item in items {
                if let photo = await ImportedPhoto.read(item) {
                    sync.uploadImported(
                        photo.data, fileExtension: photo.fileExtension, mimeType: photo.mimeType, target: target
                    )
                } else {
                    unreadable += 1
                }
                importing -= 1
            }
            if unreadable > 0 { importNote = "\(unreadable) could not be read and \(unreadable == 1 ? "was" : "were") not added." }
        }
    }
}

// MARK: - 3D model

private struct ModelSection: View {
    @ObservedObject var store: StudioStore
    let project: ProjectDetail
    let waiting: Int

    @AppStorage("orbitscan.buildDetail") private var detail = StudioStore.Detail.full
    @State private var confirmBuild = false

    private var isBusy: Bool { store.busy.contains(.build) }

    var body: some View {
        Section {
            if project.build.status == .running {
                running
            } else {
                if project.model != nil || project.cadPreviewPath != nil {
                    NavigationLink(value: Screen.model(nil)) { Label("View 3D Model", systemImage: "rotate.3d") }
                }
                if project.build.status == .failed || project.build.status == .cancelled { stopped }
                Picker("Quality", selection: $detail) {
                    ForEach(StudioStore.Detail.allCases) { Text($0.title).tag($0) }
                }
                Button { start(detail) } label: {
                    WideLabel(title: project.model == nil ? "Build 3D Model" : "Build Again", icon: "cube", isBusy: isBusy)
                }
                .stepButton(isNext: NextStep.of(project) == .build)
                .disabled(!project.canBuild || isBusy)
                .confirmationDialog(confirmTitle, isPresented: $confirmBuild, titleVisibility: .visible) {
                    Button(project.model == nil ? "Build Anyway" : "Build Again") { Task { await store.build(detail) } }
                } message: {
                    Text(confirmMessage)
                }
            }
        } header: {
            Text("3D Model")
        } footer: {
            if project.build.status == .running {
                Text("Your Mac does the work. You can close the app and come back later.")
            } else if !project.canBuild {
                Text("Needs at least \(ProjectDetail.fewestPhotos) photos that are not blurry.")
            } else {
                Text(detail.explanation)
            }
        }
    }

    private var running: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(project.build.stageText)
            ProgressView(value: project.build.progress)
            HStack {
                Text(project.build.timeText ?? "Starting…").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .destructive) { Task { await store.cancelBuild() } }
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var stopped: some View {
        if project.build.status == .cancelled {
            Text("The last build was cancelled.").foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Label("The model could not be built", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                if let error = project.build.error { Text(error).font(.subheadline) }
                if let hint = project.build.hint { Text(hint).font(.subheadline).foregroundStyle(.secondary) }
            }
            if detail != .medium, project.canBuild {
                Button("Try Again with Balanced Quality") {
                    detail = .medium
                    start(.medium)
                }
                .disabled(isBusy)
            }
        }
    }

    private var confirmTitle: String { project.model == nil ? "Some photos are missing" : "Replace the 3D model?" }

    private var confirmMessage: String {
        var lines: [String] = []
        if waiting > 0 {
            lines.append("\(waiting) photo\(waiting == 1 ? " is" : "s are") still on this iPhone and would not be used.")
        }
        if project.model != nil {
            lines.append("The current model is replaced, with its size, clean-up and CAD rebuild.")
        }
        return lines.joined(separator: " ")
    }

    private func start(_ quality: StudioStore.Detail) {
        if project.model != nil || waiting > 0 {
            confirmBuild = true
        } else {
            Task { await store.build(quality) }
        }
    }
}

// MARK: - Size

private struct SizeSection: View {
    let store: StudioStore
    let project: ProjectDetail
    let model: ScanModel
    @State private var showSize = false

    var body: some View {
        Section {
            if model.hasRealSize, let size = model.size {
                if let entered = model.enteredSize {
                    LabeledContent("Your measurement") { Text(String(format: "%.1f mm", entered)).monospacedDigit() }
                }
                LabeledContent("Width × depth × height, as it lies") { Text(size.text).monospacedDigit() }
            } else {
                Text("The model has the right shape, but not its real size yet. Measure one side of the part and enter it.")
            }
            if let warning = model.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(.orange)
            }
            Button { showSize = true } label: {
                WideLabel(title: model.hasRealSize ? "Correct the Size" : "Set the Real Size", icon: "ruler")
            }
            .stepButton(isNext: NextStep.of(project) == .setSize)
            .sheet(isPresented: $showSize) { SizeSheet(store: store, model: model, measured: nil) }
        } header: {
            Text("Size")
        }
    }
}

/// Make one known dimension exact. The rest of the model follows.
struct SizeSheet: View {
    @ObservedObject var store: StudioStore
    let model: ScanModel
    /// The distance between two points the user tapped on the model, if they did.
    let measured: Double?

    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""
    @State private var axis = "longest"
    @FocusState private var typing: Bool

    private var known: Double? { UserNumber.millimetres(typed) }

    var body: some View {
        NavigationStack {
            Form {
                if measured == nil {
                    Picker("What did you measure?", selection: $axis) {
                        Text("The longest side").tag("longest")
                        side("Width", "x", model.size?.x)
                        side("Depth", "y", model.size?.y)
                        side("Height", "z", model.size?.z)
                    }
                    .pickerStyle(.inline)
                } else if let measured, model.hasRealSize {
                    LabeledContent("Now") { Text(String(format: "%.1f mm", measured)) }
                }
                Section {
                    HStack {
                        TextField("Real size", text: $typed)
                            .keyboardType(.decimalPad)
                            .focused($typing)
                        Text("mm").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text(footer)
                }
            }
            .navigationTitle(measured == nil ? "Real Size" : "Real Distance")
            .navigationBarTitleDisplayMode(.inline)
            .studioListStyle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if store.busy.contains(.rescale) {
                        ProgressView()
                    } else {
                        Button("Apply", action: apply).disabled(known == nil)
                    }
                }
            }
            .interactiveDismissDisabled(store.busy.contains(.rescale))
            .onAppear { typing = true }
        }
    }

    private var footer: String {
        let derived = store.project?.files.contains { $0.kind != .scan } ?? false
        return "Calipers are best. The whole model is resized to match."
            + (derived ? " The cleaned and CAD versions are removed, because they have the old size." : "")
    }

    private func side(_ name: String, _ axis: String, _ size: Double?) -> some View {
        let now = model.hasRealSize ? size.map { String(format: ", now %.1f mm", $0) } ?? "" : ""
        return Text(name + now).tag(axis)
    }

    private func apply() {
        guard let known else { return }
        Task {
            let done = await store.setSize(known: known, axis: axis, measured: measured)
            dismiss()
            if done { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        }
    }
}

// MARK: - Clean up and CAD

private struct ImproveSection: View {
    @ObservedObject var store: StudioStore
    let project: ProjectDetail

    @State private var confirmRevert = false

    private var isCleaned: Bool { project.files.contains { $0.kind == .cleaned } }
    private var isEdited: Bool { project.files.contains { $0.kind == .edited } }

    var body: some View {
        Section {
            Button { Task { await store.cleanUp() } } label: {
                HStack {
                    Label(isCleaned ? "Clean Up Again" : "Clean Up the Surface", systemImage: "sparkles")
                    Spacer()
                    if store.busy.contains(.cleanup) {
                        ProgressView()
                    } else if isCleaned {
                        Image(systemName: "checkmark").accessibilityLabel("Done")
                    }
                }
            }
            .disabled(store.busy.contains(.cleanup) || project.build.status == .running)
            if isCleaned {
                Button(role: .destructive) { confirmRevert = true } label: {
                    Label("Revert to Original Scan", systemImage: "arrow.uturn.backward")
                }
                .disabled(store.busy.contains(.cleanup) || project.build.status == .running)
                .confirmationDialog("Remove the cleaned version?", isPresented: $confirmRevert, titleVisibility: .visible) {
                    Button("Revert to Original Scan", role: .destructive) { Task { await store.revertCleanUp() } }
                } message: {
                    Text("Your original scan is kept, and you can clean it up again later."
                         + (isEdited ? " Edits you made to the model are kept too." : ""))
                }
            }
            NavigationLink(value: Screen.cad) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Rebuild as CAD")
                        if let job = store.cadJob, !job.accepted || job.isUsable(in: project) { Text(job.title).font(.subheadline).foregroundStyle(.secondary) }
                    }
                } icon: {
                    Image(systemName: "square.on.circle")
                }
            }
        } header: {
            Text("Improve, Optional")
        } footer: {
            Text("Clean-up smooths noise and flattens flat faces. A CAD rebuild gives exact edges and holes you can edit.")
        }
    }
}

// MARK: - Print and share

private struct ShareSection: View {
    @ObservedObject var store: StudioStore
    let project: ProjectDetail
    let model: ScanModel

    @State private var shared: SharedFile?
    @State private var openedOnMac = false
    /// The version the user chose. Without one, the best is used.
    @State private var selectedKind: ModelFile.Kind?

    private var selectedFile: ModelFile? { project.files.first { $0.kind == selectedKind } ?? project.bestFile }
    private var isBusy: Bool { store.busy.contains(.share) }
    private var canShare: Bool { model.hasRealSize && selectedFile != nil && project.build.status != .running }

    var body: some View {
        Section {
            if project.files.count > 1 {
                Picker("Version", selection: Binding(get: { selectedFile?.kind }, set: { selectedKind = $0 })) {
                    ForEach(project.files) { Text($0.kind == .scan ? "Original Scan" : $0.title).tag(Optional($0.kind)) }
                }
                .disabled(isBusy)
            } else if let file = selectedFile {
                LabeledContent("Version", value: file.title)
            }
            if !store.printers.isEmpty {
                Picker("Printer", selection: Binding(
                    get: { store.printerId ?? "" },
                    set: { id in Task { await store.choosePrinter(id) } }
                )) {
                    ForEach(store.printers) { Text($0.name).tag($0.id) }
                }
                .disabled(store.busy.contains(.printer))
            }
            if model.hasRealSize, let text = model.fitText {
                Label(text, systemImage: model.fits == false ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(model.fits == false ? Color.orange : Color.green)
            }
            Button { share(selectedFile?.path, "stl") } label: {
                WideLabel(title: "Share for Printing", icon: "square.and.arrow.up", isBusy: isBusy)
            }
            .stepButton(isNext: NextStep.of(project) == .useModel)
            .disabled(!canShare || isBusy)
            .sheet(item: $shared) { ActivitySheet(url: $0.url) }
            .onChange(of: project.id) { selectedKind = nil }
            .onChange(of: project.files) { _, files in
                // A choice that is gone must not come back by itself with the next clean-up.
                if files.count < 2 || !files.contains(where: { $0.kind == selectedKind }) { selectedKind = nil }
            }
            .onChange(of: [project.id, project.modelVersion, selectedFile?.path]) { openedOnMac = false }
            if let stepPath = project.stepPath {
                Button { share(stepPath, "step") } label: { Label("Share Editable CAD (STEP)", systemImage: "square.and.pencil") }
                    .disabled(!canShare || isBusy)
            }
            if !store.studioSlicers.isEmpty {
                Button {
                    Task { openedOnMac = await store.openInSlicerOnMac(version: selectedFile?.kind) }
                } label: {
                    Label(openedOnMac ? "Opened on Your Mac" : "Open in Slicer on Your Mac", systemImage: "desktopcomputer")
                }
                .disabled(!canShare || isBusy)
            }
        } header: {
            Text("Print and Share")
        } footer: {
            Text(model.hasRealSize
                 ? "Sends an STL file to your printer's app, Files, AirDrop or Mail. The printer's app slices and prints it."
                 : "Set the real size first, so the part does not print at the wrong size.")
        }
    }

    private func share(_ path: String?, _ fileExtension: String) {
        guard let path else { return }
        Task {
            if let url = await store.fileToShare(path, name: SharedFile.name(for: project.name, fileExtension)) {
                shared = SharedFile(url: url)
            }
        }
    }
}

// MARK: - Pipelines

private struct PipelineSection: View {
    @ObservedObject var store: StudioStore

    var body: some View {
        Section {
            NavigationLink(value: Screen.pipelines) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pipelines")
                        if let run = store.runs.first {
                            Text("\(run.name): \(run.title)")
                                .font(.subheadline)
                                .foregroundStyle(run.status == .needsAnswer ? Color.orange : Color.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: "arrow.triangle.branch")
                }
            }
        } header: {
            Text("Run Extensions, Optional")
        } footer: {
            Text("A pipeline hands the model to one extension after another, for example a printability check, a cost quote and the slicer on your Mac.")
        }
    }
}

struct SharedFile: Identifiable {
    let url: URL
    var id: URL { url }

    /// The project's name without anything other apps and computers do not accept in a file name.
    static func name(for project: String, _ fileExtension: String) -> String {
        let kept = project.map { $0.isLetter || $0.isNumber || " -_".contains($0) ? $0 : "-" }
        let name = String(kept).trimmingCharacters(in: CharacterSet(charactersIn: " -")).prefix(60)
        return "\(name.isEmpty ? "OrbitScan part" : String(name)).\(fileExtension)"
    }
}

struct ActivitySheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
