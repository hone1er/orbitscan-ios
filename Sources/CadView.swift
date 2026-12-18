// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// Rebuild the scan as an editable CAD model with the AI and CAD app that Studio is set up to use.
struct CadView: View {
    @ObservedObject var store: StudioStore

    @AppStorage("orbitscan.material") private var material = "PETG"
    // The choice made on this phone. Empty follows Studio.
    @AppStorage("orbitscan.cadProvider") private var providerId = ""
    @AppStorage("orbitscan.cadModel") private var model = ""
    @AppStorage("orbitscan.cadApp") private var cadAppId = ""
    @State private var addingKey = false
    @State private var typingModel = false
    @State private var typedModel = ""
    @State private var notes = ""
    @State private var message = ""
    @State private var confirmCancel = false
    @State private var shared: SharedFile?
    @State private var startingOver = false
    /// Off each time, because photos show more than the part.
    @State private var includeScanPhotos = false
    @State private var scanPhotoCount = 8
    @State private var zoomed: ZoomedPicture?

    private static let materials = ["PLA", "PETG", "ABS", "ASA", "TPU", "Nylon"]
    private var isBusy: Bool { store.busy.contains(.cad) }

    var body: some View {
        List {
            if let job = store.cadJob, !startingOver {
                jobSections(job)
            } else {
                startSections
            }
        }
        .navigationTitle("Rebuild as CAD")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await store.loadCad()
            await store.loadLocalModels()
        }
        .refreshable { await store.loadLocalModels() }
        .sheet(isPresented: $addingKey) {
            if let setup = store.cadSetup {
                CadKeySheet(store: store, setup: setup, plan: setup.plan(choice), onSaved: followStudio)
            }
        }
        .sheet(item: $shared) { ActivitySheet(url: $0.url) }
        .sheet(item: $zoomed) { PictureSheet(store: store, picture: $0) }
        .confirmationDialog("Stop the rebuild?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Stop", role: .destructive) { Task { await store.cancelCad() } }
        }
    }

    // MARK: Start

    @ViewBuilder
    private var startSections: some View {
        if let setup = store.cadSetup {
            let plan = setup.plan(choice)
            aiSection(setup, plan)
            Section {
                Picker("Material", selection: $material) {
                    ForEach(Self.materials, id: \.self) { Text($0) }
                }
                TextField("Anything the AI should know? For example: the holes are for M4 screws", text: $notes, axis: .vertical)
                    .lineLimit(2...6)
            } footer: {
                if !hasRealSize { Text("Set the real size of the model first. The CAD model is built to exact dimensions.") }
            }
            if hasPhotos {
                Section {
                    Toggle("Include scan photos", isOn: $includeScanPhotos)
                    if includeScanPhotos {
                        Picker("Angles to send", selection: $scanPhotoCount) {
                            ForEach([4, 8, 12, 16], id: \.self) { Text("\($0)").tag($0) }
                        }
                    }
                } footer: {
                    Text("Optional. The AI can often rebuild fine details more accurately with 4–16 photos from front, sides, back, and different heights. Leave off to send mesh renders only.")
                }
            }
            Section {
                Button { start(plan) } label: {
                    HStack {
                        if isBusy { ProgressView() }
                        Text("Start the Rebuild")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(plan.problem != nil || !hasRealSize || isBusy || (typingModel && typedModel.isEmpty))
                if startingOver { Button("Back to the Last Result") { startingOver = false } }
            }
        } else {
            HStack {
                Text("Checking what Studio can use…")
                Spacer()
                ProgressView()
            }
        }
    }

    private var hasPhotos: Bool { (store.project?.photos.count ?? 0) > 0 }

    private var hasRealSize: Bool { store.project?.model?.hasRealSize ?? false }

    private var choice: CadSetup.Choice { .init(provider: providerId, model: model, cadApp: cadAppId) }

    private func followStudio() {
        providerId = ""
        model = ""
        cadAppId = ""
        typingModel = false
        typedModel = ""
    }

    /// Remember which AI it belongs to: Studio may be set to another one later.
    private func choose(model: String? = nil, cadApp: String? = nil) {
        providerId = store.cadSetup?.plan(choice).provider?.id ?? ""
        if let model { self.model = model }
        if let cadApp { cadAppId = cadApp }
    }

    private func aiSection(_ setup: CadSetup, _ plan: CadPlan) -> some View {
        Section {
            Picker("AI", selection: Binding(
                get: { plan.provider?.id ?? "" },
                set: { id in
                    followStudio()
                    if id != setup.saved?.provider { providerId = id }
                }
            )) {
                if plan.provider == nil { Text("Choose").tag("") }
                ForEach(setup.providers) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.navigationLink)
            if let provider = plan.provider, !plan.waitsForAgent {
                modelPicker(setup.models(of: provider), plan)
                if typingModel {
                    TextField("Exact name of the model", text: Binding(
                        get: { typedModel },
                        set: {
                            typedModel = $0
                            choose(model: $0.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                    ))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                cadAppPicker(setup.cadApps(for: provider), plan)
            }
            if let problem = plan.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if plan.needsKey { Button("Add the API Key") { addingKey = true } }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if plan.problem == nil { Text(privacyNote(plan)) }
                if let saved = setup.saved, plan.provider?.id != saved.provider,
                   let name = setup.providers.first(where: { $0.id == saved.provider })?.name {
                    Text("Only for rebuilds you start on this iPhone. Studio itself stays set to \(name).")
                }
            }
        }
    }

    private func modelPicker(_ models: [String], _ plan: CadPlan) -> some View {
        Picker("Model", selection: Binding(
            get: { typingModel ? Self.otherModel : plan.model },
            set: { name in
                typingModel = name == Self.otherModel
                typedModel = ""
                if !typingModel { choose(model: name) }
            }
        )) {
            if !models.contains(plan.model) { Text(plan.model).tag(plan.model) }
            ForEach(models, id: \.self) { Text($0).tag($0) }
            Text("Another Model…").tag(Self.otherModel)
        }
        .pickerStyle(.navigationLink)
    }

    private static let otherModel = "\u{0}other"

    private func cadAppPicker(_ apps: [CadSetup.CadApp], _ plan: CadPlan) -> some View {
        Picker("CAD app", selection: Binding(get: { plan.cadApp?.id ?? "" }, set: { choose(cadApp: $0) })) {
            if let app = plan.cadApp, !apps.contains(app) { Text(app.name).tag(app.id) }
            if plan.cadApp == nil { Text("None").tag("") }
            ForEach(apps) { Text($0.name).tag($0.id) }
        }
        .pickerStyle(.navigationLink)
    }

    private func privacyNote(_ plan: CadPlan) -> String {
        if plan.waitsForAgent { return "Studio prepares everything, then waits for an AI agent that you start on your Mac." }
        if plan.isLocal { return "Runs on your Mac. Nothing about the scan is sent anywhere." }
        if hasPhotos && includeScanPhotos {
            return "Mesh views, measurements, and up to \(scanPhotoCount) scan photos are sent to \(plan.provider?.name ?? "the AI"). It may charge your account for this."
        }
        return "Pictures and measurements of the scan are sent to \(plan.provider?.name ?? "the AI"). It may charge your account for this."
    }

    private func start(_ plan: CadPlan) {
        Task {
            if await store.startCad(
                plan, material: material, notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
                includeScanPhotos: hasPhotos && includeScanPhotos, scanPhotoCount: scanPhotoCount
            ) {
                startingOver = false
            }
        }
    }

    // MARK: Job

    @ViewBuilder
    private func jobSections(_ job: CadJob) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label(job.title, systemImage: icon(job)).font(.headline).foregroundStyle(color(job))
                if job.status == .running {
                    ProgressView(value: job.progress)
                    Text(job.stageText)
                    if let seconds = job.seconds {
                        Text("\(BuildJob.duration(seconds)) so far").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if let question = job.question { Text(question) }
                if job.status == .waitingForAgent {
                    Text("Start your AI agent on the Mac. The result appears here when it is done.")
                }
                if let problem = job.problemText { Text(problem).font(.subheadline).foregroundStyle(.secondary) }
                if isOutdated(job) {
                    Text("The scan changed after this rebuild, so its size may be wrong. Start a new one.").foregroundStyle(.orange)
                }
            }
            .padding(.vertical, 4)
            if job.isActive {
                Button("Stop the Rebuild", role: .destructive) { confirmCancel = true }.disabled(isBusy)
            }
        }
        if let path = job.picturePath, !job.isActive {
            Section {
                Button { zoomed = ZoomedPicture(path: path, version: pictureVersion(job)) } label: {
                    StudioPicture(store: store, path: path, version: pictureVersion(job), fills: false)
                        .frame(maxWidth: .infinity, minHeight: 180)
                }
                .accessibilityLabel("Compare the CAD model with the scan")
                if let distance = job.distanceMm {
                    LabeledContent("Difference from the scan") { Text(String(format: "up to %.2f mm", distance)) }
                }
                if let size = job.size { LabeledContent("Size", value: size.text) }
            } header: {
                Text("Result")
            } footer: {
                if job.distanceMm != nil {
                    Text("Blue is the scan, orange is the CAD model. 95% of the surface is at least this close. Tap the picture to zoom in.")
                }
            }
        }
        if job.isUsable(in: store.project) {
            Section {
                NavigationLink(value: Screen.model) { Label("View 3D Model", systemImage: "rotate.3d") }
                if let path = store.project?.stepPath {
                    Button { share(path, "step") } label: { Label("Share Editable CAD (STEP)", systemImage: "square.and.arrow.up") }
                        .disabled(store.busy.contains(.share))
                }
            }
        }
        if job.status == .waitingForReply || canAskForChanges(job) { messageSection(job) }
        if !job.log.isEmpty {
            Section {
                DisclosureGroup("What happened") {
                    ForEach(Array(job.log.suffix(60).enumerated()), id: \.offset) { Text($0.element).font(.caption) }
                }
            }
        }
        if !job.isActive {
            Section { Button("Start a New Rebuild") { startingOver = true } }
        }
    }

    private func isOutdated(_ job: CadJob) -> Bool { job.accepted && !job.isUsable(in: store.project) }
    private func pictureVersion(_ job: CadJob) -> String { "\(job.id)-\(job.revision)-\(job.files.count)" }

    private func canAskForChanges(_ job: CadJob) -> Bool {
        !job.isActive && job.status != .waitingForAgent && !isOutdated(job) && job.file("rebuilt_cad_mm.stl") != nil
    }

    private func messageSection(_ job: CadJob) -> some View {
        let isReply = job.status == .waitingForReply
        return Section {
            TextField(
                isReply ? "Your answer" : "What should be different? For example: the slot is too narrow",
                text: $message, axis: .vertical
            )
            .lineLimit(2...6)
            Button(isReply ? "Send the Answer" : "Ask for Changes") { send(isReply: isReply) }
                .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy || (isReply && !job.canReply))
        } header: {
            Text(isReply ? "Answer" : "Changes")
        } footer: {
            if isReply && !job.canReply { Text("This question can only be answered in Studio on your Mac.") }
        }
    }

    private func send(isReply: Bool) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let sent = isReply ? await store.replyToCad(text) : await store.changeCad(text)
            if sent { message = "" }
        }
    }

    private func share(_ path: String, _ fileExtension: String) {
        Task {
            let name = SharedFile.name(for: store.project?.name ?? "", fileExtension)
            if let url = await store.fileToShare(path, name: name) { shared = SharedFile(url: url) }
        }
    }

    private func icon(_ job: CadJob) -> String {
        switch job.status {
        case .running: return "gearshape.2"
        case .waitingForReply: return "questionmark.bubble"
        case .waitingForAgent: return "desktopcomputer"
        case .completed: return "checkmark.circle.fill"
        case .failed, .interrupted: return "exclamationmark.triangle.fill"
        case .cancelled, .other: return "stop.circle"
        }
    }

    private func color(_ job: CadJob) -> Color {
        switch job.status {
        case .completed: return .green
        case .failed, .interrupted, .waitingForReply: return .orange
        default: return .primary
        }
    }
}

/// Hands a key to Studio. The app does not keep it.
private struct CadKeySheet: View {
    @ObservedObject var store: StudioStore
    let setup: CadSetup
    let plan: CadPlan
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @FocusState private var typing: Bool

    private var cleaned: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isBusy: Bool { store.busy.contains(.cadKey) }
    private var name: String { plan.provider?.name ?? "the AI" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("API key", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($typing)
                    PasteButton(payloadType: String.self) { key = $0.first ?? "" }
                } header: {
                    Text(name).textCase(nil)
                } footer: {
                    Text("The key is sent to Studio on your Mac and kept there, not on this iPhone. Studio will be set to \(name).")
                }
                if let lost {
                    Label("Studio keeps one key at a time. This removes the one for \(lost).", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            .navigationTitle("API Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isBusy { ProgressView() } else { Button("Save", action: save).disabled(cleaned.isEmpty) }
                }
            }
            .interactiveDismissDisabled(isBusy)
            .onAppear { typing = true }
        }
    }

    /// The AI whose key would be replaced.
    private var lost: String? {
        guard setup.hasKey, let saved = setup.saved, saved.provider != plan.provider?.id else { return nil }
        return setup.providers.first { $0.id == saved.provider }?.name
    }

    private func save() {
        Task {
            if await store.saveKey(cleaned, for: plan) { onSaved() }
            dismiss()
        }
    }
}
