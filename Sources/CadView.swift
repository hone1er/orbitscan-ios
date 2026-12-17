// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// Rebuild the scan as an editable CAD model with the AI and CAD app that Studio is set up to use.
struct CadView: View {
    @ObservedObject var store: StudioStore

    @AppStorage("orbitscan.material") private var material = "PETG"
    @State private var notes = ""
    @State private var message = ""
    @State private var confirmCancel = false
    @State private var shared: SharedFile?
    @State private var startingOver = false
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
        .task { await store.loadCad() }
        .refreshable { await store.loadCad() }
        .sheet(item: $shared) { ActivitySheet(url: $0.url).presentationDetents([.medium, .large]) }
        .sheet(item: $zoomed) { PictureSheet(store: store, picture: $0) }
        .confirmationDialog("Stop the rebuild?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Stop", role: .destructive) { Task { await store.cancelCad() } }
        }
    }

    // MARK: Start

    @ViewBuilder
    private var startSections: some View {
        if let setup = store.cadSetup {
            Section {
                if let problem = setup.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else {
                    LabeledContent("AI", value: setup.model.isEmpty ? setup.providerName : "\(setup.providerName), \(setup.model)")
                    LabeledContent("CAD app", value: setup.cadName)
                }
            } footer: {
                if setup.problem == nil { Text(privacyNote(setup)) }
            }
            Section {
                Picker("Material", selection: $material) {
                    ForEach(Self.materials, id: \.self) { Text($0) }
                }
                TextField("Anything the AI should know? For example: the holes are for M4 screws", text: $notes, axis: .vertical)
                    .lineLimit(2...6)
            } footer: {
                if !hasRealSize { Text("Set the real size of the model first. The CAD model is built to exact dimensions.") }
            }
            Section {
                Button(action: start) {
                    HStack {
                        if isBusy { ProgressView() }
                        Text("Start the Rebuild")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(setup.problem != nil || !hasRealSize || isBusy)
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

    private var hasRealSize: Bool { store.project?.model?.hasRealSize ?? false }

    private func privacyNote(_ setup: CadSetup) -> String {
        if setup.waitsForAgent { return "Studio prepares everything, then waits for an AI agent that you start on your Mac." }
        if setup.isLocal { return "Runs on your Mac. Nothing about the scan is sent anywhere." }
        return "Pictures and measurements of the scan are sent to \(setup.providerName). It may charge your account for this."
    }

    private func start() {
        Task {
            if await store.startCad(material: material, notes: notes.trimmingCharacters(in: .whitespacesAndNewlines)) {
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
                if let path = job.file("rebuilt_cad_mm.step") {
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
