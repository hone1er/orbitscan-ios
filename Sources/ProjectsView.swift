// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// The first screen: every project in Studio, or how to connect when there is no Studio yet.
struct ProjectsView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var store: StudioStore
    @ObservedObject var sync: OrbitSyncManager
    @ObservedObject var link: StudioLink
    @ObservedObject var uploads: UploadQueue

    @State private var showNewProject = false
    @State private var showUploads = false
    @State private var renaming: ProjectSummary?
    @State private var newName = ""
    @State private var deleting: ProjectSummary?
    @AppStorage(StudioStore.lastNameKey) private var lastName = ""

    var body: some View {
        Group {
            if store.projects.isEmpty && !sync.studioReady {
                notConnected
            } else if store.projects.isEmpty && store.projectsLoaded {
                ContentUnavailableView {
                    Label("No projects yet", systemImage: "cube.transparent")
                } description: {
                    Text("Start one, then take photos all around the part.")
                } actions: {
                    Button("New Project") { showNewProject = true }.buttonStyle(.borderedProminent)
                }
            } else {
                list
            }
        }
        .navigationTitle("Projects")
        .studioCanvas()
        .toolbarBackground(StudioTheme.bg2.opacity(0.95), for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { StudioStatusButton(sync: sync, link: link) }
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    StudioBrandMark(size: 24)
                    Text("OrbitScan").font(.subheadline.weight(.bold)).foregroundStyle(StudioTheme.text)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showNewProject = true } label: { Label("New Project", systemImage: "plus") }
                    .disabled(!sync.studioReady)
            }
        }
        .sheet(isPresented: $showNewProject) {
            NewProjectSheet(store: store) { app.path = [.project] }
        }
        .sheet(isPresented: $showUploads) { PendingUploadsSheet(sync: sync, uploads: uploads) }
        .alert("Rename project", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let project = renaming, !name.isEmpty { Task { await store.rename(project.id, to: name) } }
            }
        }
        .confirmationDialog(
            "Delete “\(deleting?.name ?? "")”?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible,
            presenting: deleting
        ) { project in
            Button("Delete Project", role: .destructive) { Task { await store.delete(project.id) } }
        } message: { _ in
            Text("Its photos and 3D models are deleted from your Mac too. This cannot be undone.")
        }
    }

    private var list: some View {
        List {
            if !sync.studioReady {
                Section {
                    ReconnectRow(sync: sync, link: link)
                    if canShootOffline { offlineCamera }
                } footer: {
                    if canShootOffline { Text(offlineNote) }
                }
                .listRowBackground(StudioTheme.card)
            }
            if sync.studioReady {
                Section {
                    Button { app.openCalibration() } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "scope")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(StudioTheme.cyan)
                                .frame(width: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Calibrate AutoRig").font(.headline).foregroundStyle(Color.primary)
                                Text("Isolated workspace — saves no photos to any project.")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(StudioTheme.muted)
                        }
                    }
                }
                .listRowBackground(StudioTheme.card)
            }
            if !uploads.items.isEmpty {
                Section {
                    Button { showUploads = true } label: {
                        Label(
                            "\(uploads.items.count) photo\(uploads.items.count == 1 ? "" : "s") still on this iPhone",
                            systemImage: "arrow.up.circle"
                        )
                    }
                }
                .listRowBackground(StudioTheme.card)
            }
            Section {
                ForEach(store.projects) { project in
                    Button { open(project) } label: {
                        ProjectRow(project: project, isOpen: project.id == sync.sessionId, store: store)
                    }
                    .disabled(!sync.studioReady || store.busy.contains(.open))
                    .swipeActions {
                        Button("Delete", role: .destructive) { deleting = project }
                        Button("Rename") { startRenaming(project) }
                    }
                    .contextMenu {
                        Button { startRenaming(project) } label: { Label("Rename", systemImage: "pencil") }
                        Button(role: .destructive) { deleting = project } label: { Label("Delete", systemImage: "trash") }
                    }
                }
            }
            .listRowBackground(StudioTheme.card)
        }
        .studioListStyle()
        .refreshable { await store.refreshAll() }
    }

    /// Photos can be taken before Studio is back, for the project that was open last.
    private var canShootOffline: Bool { !sync.sessionId.isEmpty }

    private var offlineCamera: some View {
        Button { app.openCamera() } label: { Label("Take Photos Now", systemImage: "camera.fill") }
    }

    private var offlineNote: String {
        "Photos go to \(lastName.isEmpty ? "the last open project" : "“\(lastName)”"), and are sent when Studio is back."
    }

    /// Scrolls when the phone lies on its side, where the buttons would not fit.
    private var notConnected: some View {
        GeometryReader { geo in
            ScrollView {
                notConnectedMessage.frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var notConnectedMessage: some View {
        let hasFailure = !sync.wantsConnection && !sync.statusMessage.isEmpty && sync.statusMessage != "Disconnected"
        let targetURL = link.hubURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return ContentUnavailableView {
            Label(
                sync.wantsConnection ? "Looking for Studio…" : (hasFailure ? "Could Not Connect" : "Connect to your Mac"),
                systemImage: hasFailure ? "exclamationmark.triangle" : "desktopcomputer"
            )
        } description: {
            Text((sync.wantsConnection || hasFailure)
                 ? sync.statusMessage
                 : "OrbitScan Studio on your Mac builds the 3D models. Connect once, then do everything from here.")
            if (sync.wantsConnection || hasFailure) && !targetURL.isEmpty {
                Text("Target: \(targetURL)").font(.caption.monospaced())
            }
            Text("Tip: Plugging in USB-C to your Mac also connects automatically if Wi-Fi is slow or isolated.")
            if canShootOffline { Text(offlineNote) }
        } actions: {
            if canShootOffline { offlineCamera.buttonStyle(.bordered) }
            Button("Scan Studio's QR Code") { link.openScanner() }
                .buttonStyle(StudioPrimaryButtonStyle())
                .frame(maxWidth: 260)
            if needsSignIn(sync) {
                Button("Sign In with API Token") { link.openSignInOrConnection() }.buttonStyle(.bordered)
            } else if hasFailure {
                Button("Try Again") { link.connect() }.buttonStyle(.bordered)
            }
            Button("Connect Another Way") { link.openConnection() }
        }
    }

    private func open(_ project: ProjectSummary) {
        Task {
            if await store.open(project.id) { app.path = [.project] }
        }
    }

    private func startRenaming(_ project: ProjectSummary) {
        newName = project.name
        renaming = project
    }
}

/// A dot and a word: is Studio there? Opens the connection menu.
struct StudioStatusButton: View {
    @ObservedObject var sync: OrbitSyncManager
    @ObservedObject var link: StudioLink

    var body: some View {
        Button { link.openConnection() } label: {
            HStack(spacing: 6) {
                Circle().fill(sync.studioReady ? StudioTheme.green : StudioTheme.amber).frame(width: 8, height: 8)
                Text(sync.studioReady ? "Studio" : (sync.wantsConnection ? "Connecting…" : "Connect"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(StudioTheme.text)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(StudioTheme.card2, in: Capsule())
            .overlay(Capsule().strokeBorder(sync.studioReady ? StudioTheme.green.opacity(0.45) : StudioTheme.amber.opacity(0.45), lineWidth: 1))
        }
        .accessibilityLabel(sync.studioReady ? "Connected to Studio" : "Not connected to Studio")
        .accessibilityHint("Opens the connection menu")
    }
}

/// Studio answered, wants a token, and the app has stopped trying without one.
private func needsSignIn(_ sync: OrbitSyncManager) -> Bool {
    sync.authRequired && !sync.studioReady && !sync.wantsConnection
}

struct ReconnectRow: View {
    @ObservedObject var sync: OrbitSyncManager
    @ObservedObject var link: StudioLink

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Studio is not connected")
                Text(sync.statusMessage).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if sync.wantsConnection {
                ProgressView()
            } else if needsSignIn(sync) {
                Button("Sign In with API Token") { link.openSignInOrConnection() }.buttonStyle(.bordered)
            } else {
                Button("Connect") { link.connect() }.buttonStyle(.bordered)
            }
        }
    }
}

private struct ProjectRow: View {
    let project: ProjectSummary
    let isOpen: Bool
    let store: StudioStore

    var body: some View {
        HStack(spacing: 12) {
            StudioPicture(store: store, path: project.thumbnailPath)
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(project.name).foregroundStyle(Color.primary).lineLimit(2)
                Text(project.statusText).font(.subheadline).foregroundStyle(Color.secondary)
            }
            Spacer(minLength: 0)
            if isOpen { StudioBadge(text: "OPEN", color: StudioTheme.cyan) }
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(StudioTheme.muted)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A picture from Studio, with a quiet placeholder until it is there.
struct StudioPicture: View {
    let store: StudioStore
    let path: String?
    var version = ""
    var fills = true

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                if fills {
                    Color.clear.overlay(Image(uiImage: image).resizable().scaledToFill()).clipped()
                } else {
                    Image(uiImage: image).resizable().scaledToFit()
                }
            } else {
                Rectangle().fill(.quaternary)
                if path == nil || failed {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
        }
        .task(id: "\(path ?? "")#\(version)") {
            image = nil
            failed = false
            guard let path else { return }
            image = await store.picture(path, version: version)
            failed = image == nil
        }
    }
}

struct NewProjectSheet: View {
    @ObservedObject var store: StudioStore
    let onCreated: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var matPreset = "standard"
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("What are you scanning?", text: $name)
                        .focused($typing)
                        .submitLabel(.done)
                }
                Section {
                    Picker("Calibration mat", selection: $matPreset) {
                        Text("Standard, parts up to 110 mm").tag("standard")
                        Text("Macro, parts up to 60 mm").tag("macro")
                        Text("XL, parts up to 450 mm").tag("xl_450")
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Calibration mat")
                } footer: {
                    Text("With a printed mat under the part, the model gets its real size by itself. Without one, leave this as it is and enter one measurement later.")
                }
            }
            .navigationTitle("New Project")
            .navigationBarTitleDisplayMode(.inline)
            .studioListStyle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if store.busy.contains(.create) {
                        ProgressView()
                    } else {
                        Button("Create", action: create).disabled(cleaned.isEmpty)
                    }
                }
            }
            .onAppear { typing = true }
        }
    }

    private var cleaned: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func create() {
        Task {
            let created = await store.create(name: cleaned, matPreset: matPreset)
            dismiss()
            if created { onCreated() }
        }
    }
}
