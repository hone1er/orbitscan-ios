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
    @State private var maxAttempts = 8
    @State private var continueMaxAttempts = 4
    @State private var rebuildGoal: CadContext.RebuildGoal = .exactReplica
    @State private var featureFlags: Set<CadContext.FeatureFlag> = []
    @State private var partFunction = ""
    @State private var measurementRows: [CadContext.MeasurementDraft] = []
    @State private var showDetailDrawer = false
    @State private var showContinueContext = false
    @State private var confirmFreshStart = false
    @State private var hydratedProjectId: String?
    @State private var isContextDirty = false
    @State private var zoomed: ZoomedPicture?
    @State private var previewFile: PreviewableFile?
    @FocusState private var editingMessage: Bool
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private static let materials = ["PLA", "PETG", "ABS", "ASA", "TPU", "Nylon"]
    private static let startAttemptOptions = [5, 8, 10, 12]
    private static let continueAttemptOptions = [2, 4, 6, 8]
    private static let changesScrollID = "cad-changes-field"
    private var isBusy: Bool { store.busy.contains(.cad) }
    private var hasInvalidMeasurement: Bool { measurementRows.contains { $0.validationError != nil } }
    private var hasAnyDrawerInput: Bool {
        !partFunction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !featureFlags.isEmpty
            || !measurementRows.isEmpty
    }
    private var currentCadContext: CadContext {
        CadContext(
            rebuildGoal: rebuildGoal,
            featureFlags: featureFlags,
            criticalMeasurements: measurementRows.compactMap(\.resolved),
            partFunction: partFunction
        )
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if let capabilityNotice = store.cadCapabilityNotice {
                    cadCapabilityBanner(capabilityNotice)
                }
                if let job = store.cadJob, !startingOver {
                    jobSections(job, scrollProxy: proxy)
                } else {
                    startSections
                }
            }
            .studioListStyle()
        }
        .navigationTitle("Rebuild as CAD")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await store.loadCad()
            await store.loadLocalModels()
        }
        .onChange(of: store.project?.id, initial: true) { hydrateContext(from: store.project) }
        .onChange(of: store.project?.lastCadContext) { hydrateContext(from: store.project) }
        .refreshable { await store.loadLocalModels() }
        .sheet(isPresented: $addingKey) {
            if let setup = store.cadSetup {
                CadKeySheet(store: store, setup: setup, plan: setup.plan(choice), onSaved: followStudio)
            }
        }
        .sheet(item: $shared) { ActivitySheet(url: $0.url) }
        .sheet(item: $zoomed) { PictureSheet(store: store, picture: $0) }
        .sheet(item: $previewFile) { file in
            FilePreviewSheet(store: store, file: file, version: store.cadJob.map(pictureVersion) ?? "")
        }
        .confirmationDialog("Stop the rebuild?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Stop", role: .destructive) { Task { await store.cancelCad() } }
        }
        .confirmationDialog("Clear CAD & start fresh?", isPresented: $confirmFreshStart, titleVisibility: .visible) {
            Button("Clear & Start Fresh from Scan", role: .destructive) {
                message = ""
                showContinueContext = false
                startingOver = true
            }
        } message: {
            Text("The original scan is always kept. This switches back to a fresh rebuild from the scan with new context.")
        }
    }

    // MARK: Start

    @ViewBuilder
    private var startSections: some View {
        if let setup = store.cadSetup {
            let plan = setup.plan(choice)
            aiSection(setup, plan)
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Rebuild Goal")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Picker("Rebuild Goal", selection: goalBinding) {
                        ForEach(CadContext.RebuildGoal.allCases) { goal in
                            Text(goal.title).tag(goal)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(rebuildGoal.hint)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
                Picker("Material", selection: $material) {
                    ForEach(Self.materials, id: \.self) { Text($0) }
                }
                TextField("Anything the AI should know? For example: the holes are for M4 screws", text: $notes, axis: .vertical)
                    .lineLimit(2...6)
            } footer: {
                if !hasRealSize { Text("Set the real size of the model first. The CAD model is built to exact dimensions.") }
            }
            .listRowBackground(StudioTheme.card)
            detailDrawerSection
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
                .listRowBackground(StudioTheme.card)
            }
            Section {
                Button { start(plan) } label: {
                    HStack(spacing: 8) {
                        if isBusy { ProgressView().tint(StudioTheme.inkOnCyan) }
                        Text("Start the Rebuild")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(StudioPrimaryButtonStyle())
                .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
                .disabled(
                    plan.problem != nil || !hasRealSize || isBusy
                        || (typingModel && typedModel.isEmpty) || hasInvalidMeasurement
                )
                if startingOver { Button("Back to the Last Result") { startingOver = false } }
            } footer: {
                if hasInvalidMeasurement {
                    Text("Finish or remove incomplete caliper dimensions before starting.")
                        .foregroundStyle(StudioTheme.red)
                }
            }
            .listRowBackground(StudioTheme.card)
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
        .listRowBackground(StudioTheme.card)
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
        guard !hasInvalidMeasurement else { return }
        let context = currentCadContext
        Task {
            if await store.startCad(
                plan,
                material: material,
                notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
                includeScanPhotos: hasPhotos && includeScanPhotos,
                scanPhotoCount: scanPhotoCount,
                cadContext: context,
                maxAttempts: maxAttempts
            ) {
                isContextDirty = false
                startingOver = false
            }
        }
    }

    // MARK: CAD Context Drawer

    private var goalBinding: Binding<CadContext.RebuildGoal> {
        Binding(
            get: { rebuildGoal },
            set: { newGoal in
                guard rebuildGoal != newGoal else { return }
                rebuildGoal = newGoal
                isContextDirty = true
            }
        )
    }

    private var partFunctionBinding: Binding<String> {
        Binding(
            get: { partFunction },
            set: { raw in
                let clamped = raw.count > CadContext.maxPartFunctionLength
                    ? String(raw.prefix(CadContext.maxPartFunctionLength))
                    : raw
                guard partFunction != clamped else { return }
                partFunction = clamped
                isContextDirty = true
            }
        )
    }

    private var detailDrawerSection: some View {
        Section {
            DisclosureGroup(isExpanded: $showDetailDrawer) {
                TextField("What does it fit or do?", text: partFunctionBinding)
                    .lineLimit(1)

                ChipFlowLayout(spacing: 8) {
                    ForEach(CadContext.FeatureFlag.allCases) { flag in
                        featureChip(flag)
                    }
                }
                .padding(.vertical, 4)

                ForEach(measurementRows) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            TextField("Feature (e.g. M4 bore)", text: measurementFeatureBinding(for: row.id))
                                .textFieldStyle(.roundedBorder)
                            TextField("mm", text: measurementMmBinding(for: row.id))
                                .keyboardType(.decimalPad)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 78)
                                .multilineTextAlignment(.trailing)
                            Text("mm")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button {
                                removeMeasurement(row.id)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove dimension")
                        }
                        if let error = row.validationError {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Button {
                    addMeasurement()
                } label: {
                    Label("Add Caliper Dimension", systemImage: "plus.circle")
                }
                .disabled(measurementRows.count >= CadContext.maxMeasurements)

                if hasAnyDrawerInput {
                    Button("Reset Details", role: .destructive) {
                        resetDetails()
                    }
                    .font(.subheadline)
                }

                Picker("Max refinement attempts", selection: $maxAttempts) {
                    ForEach(Self.startAttemptOptions, id: \.self) { count in
                        Text("\(count)").tag(count)
                    }
                }
            } label: {
                HStack {
                    Text("Help the AI Nail Small Details")
                    Spacer(minLength: 8)
                    Text(currentCadContext.drawerSummary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listRowBackground(StudioTheme.card)
    }

    private func featureChip(_ flag: CadContext.FeatureFlag) -> some View {
        let selected = featureFlags.contains(flag)
        return Button {
            if selected {
                featureFlags.remove(flag)
            } else {
                featureFlags.insert(flag)
            }
            isContextDirty = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.subheadline)
                    .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                Text(flag.title)
                    .font(.subheadline)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? AnyShapeStyle(.tint.opacity(0.16)) : AnyShapeStyle(Color(.secondarySystemFill)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? AnyShapeStyle(.tint.opacity(0.45)) : AnyShapeStyle(Color.clear), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func measurementFeatureBinding(for id: UUID) -> Binding<String> {
        Binding(
            get: { measurementRows.first(where: { $0.id == id })?.feature ?? "" },
            set: { value in
                guard let idx = measurementRows.firstIndex(where: { $0.id == id }) else { return }
                measurementRows[idx].feature = value
                isContextDirty = true
            }
        )
    }

    private func measurementMmBinding(for id: UUID) -> Binding<String> {
        Binding(
            get: { measurementRows.first(where: { $0.id == id })?.mmText ?? "" },
            set: { value in
                guard let idx = measurementRows.firstIndex(where: { $0.id == id }) else { return }
                measurementRows[idx].mmText = value
                isContextDirty = true
            }
        )
    }

    private func addMeasurement() {
        guard measurementRows.count < CadContext.maxMeasurements else { return }
        measurementRows.append(CadContext.MeasurementDraft())
        isContextDirty = true
    }

    private func removeMeasurement(_ id: UUID) {
        measurementRows.removeAll { $0.id == id }
        isContextDirty = true
    }

    private func resetDetails() {
        partFunction = ""
        featureFlags = []
        measurementRows = []
        isContextDirty = true
    }

    private func hydrateContext(from project: ProjectDetail?) {
        guard let project else { return }
        let switchedProject = project.id != hydratedProjectId
        if switchedProject {
            hydratedProjectId = project.id
            isContextDirty = false
            showDetailDrawer = false
            showContinueContext = false
            maxAttempts = 8
            continueMaxAttempts = 4
            includeScanPhotos = false
            startingOver = false
        }
        guard switchedProject || !isContextDirty else { return }
        let context = project.lastCadContext ?? CadContext()
        rebuildGoal = context.rebuildGoal
        featureFlags = context.featureFlags
        partFunction = context.partFunction
        measurementRows = context.criticalMeasurements.map {
            CadContext.MeasurementDraft(feature: $0.feature, mmText: CadContext.formatMeasurementMm($0.mm))
        }
    }

    // MARK: Capability & Usage-Limit Guidance

    private func cadCapabilityBanner(_ message: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label(CadErrorGuidance.cadExecDisabledTitle, systemImage: "lock.shield")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Dismiss") {
                    store.cadCapabilityNotice = nil
                }
                .font(.footnote.weight(.semibold))
            }
            .padding(.vertical, 4)
        }
        .listRowBackground(Color.orange.opacity(0.12))
    }

    // MARK: Job

    @ViewBuilder
    private func jobSections(_ job: CadJob, scrollProxy: ScrollViewProxy) -> some View {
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
                if let usageSummary = job.usageLimitSummary {
                    Text(usageSummary)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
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
        .listRowBackground(job.isUsageLimitPaused ? Color.orange.opacity(0.12) : StudioTheme.card)
        if !job.isActive && (job.picturePath != nil || !job.perFaceMm.isEmpty || job.hasAccuracyIssues) {
            Section {
                if let path = job.picturePath {
                    Button { zoomed = ZoomedPicture(path: path, version: pictureVersion(job)) } label: {
                        StudioPicture(store: store, path: path, version: pictureVersion(job), fills: false)
                            .frame(maxWidth: .infinity, minHeight: 180)
                    }
                    .accessibilityLabel("Compare the CAD model with the scan")
                }
                if let distance = job.distanceMm {
                    LabeledContent("Difference from the scan") { Text(String(format: "up to %.2f mm", distance)) }
                }
                if !job.perFaceMm.isEmpty {
                    perFaceAccuracyStrip(job.perFaceMm)
                }
                if let size = job.size { LabeledContent("Size", value: size.text) }
                if job.hasAccuracyIssues {
                    if canAskForChanges(job) {
                        Button {
                            refineMissedAreas(job, scrollProxy: scrollProxy)
                        } label: {
                            Label("Refine Missed Areas", systemImage: "wand.and.stars")
                        }
                    } else {
                        Button {
                            retryWithMissedFaceHints(job)
                        } label: {
                            Label("Retry with Missed-Face Hints", systemImage: "arrow.clockwise")
                        }
                    }
                }
            } header: {
                Text("Result")
            } footer: {
                if job.distanceMm != nil {
                    Text("Blue is the scan, orange is the CAD model. 95% of the surface is at least this close. Tap the picture to zoom in.")
                }
            }
            .listRowBackground(StudioTheme.card)
        }
        let isUsable = job.isUsable(in: store.project)
        let canView3D = job.canViewIn3D(in: store.project)
        let stepPath = isUsable ? (store.project?.stepPath ?? job.cadStepPath) : job.cadStepPath
        if canView3D || stepPath != nil {
            Section {
                if canView3D {
                    NavigationLink(value: Screen.model(isUsable ? .cad : .cadDraft)) {
                        Label("View CAD in 3D", systemImage: "rotate.3d")
                    }
                }
                if let stepPath {
                    Button { share(stepPath, "step") } label: { Label("Share Editable CAD (STEP)", systemImage: "square.and.arrow.up") }
                        .disabled(store.busy.contains(.share))
                }
            } footer: {
                if canView3D && !isUsable {
                    Text("This CAD model did not pass the automatic match check yet. You can inspect it in 3D and switch between CAD and Scan to compare.")
                }
            }
            .listRowBackground(StudioTheme.card)
        }
        if !job.previewableFiles.isEmpty {
            Section {
                ForEach(job.previewableFiles) { file in
                    Button {
                        previewFile = file
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: file.icon)
                                .foregroundStyle(StudioTheme.cyan)
                                .frame(width: 22)
                            Text(file.name)
                                .foregroundStyle(StudioTheme.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 6)
                            StudioBadge(text: file.badgeLabel, color: file.kind == .mesh ? StudioTheme.green : (file.kind == .image ? StudioTheme.cyan : StudioTheme.sky))
                            Image(systemName: "eye")
                                .font(.caption)
                                .foregroundStyle(StudioTheme.muted)
                        }
                    }
                    .accessibilityLabel("Preview \(file.name)")
                }
            } header: {
                StudioSectionKicker("Files & Renders")
            } footer: {
                Text("Tap any file or render to preview it right here before downloading or sharing.")
            }
            .listRowBackground(StudioTheme.card)
        }
        if job.status == .waitingForReply {
            messageSection(job)
        } else if canAskForChanges(job) {
            continueSection(job)
        }
        if !job.log.isEmpty {
            Section {
                DisclosureGroup("What happened") {
                    ForEach(Array(job.log.suffix(60).enumerated()), id: \.offset) { Text($0.element).font(.caption) }
                }
            }
            .listRowBackground(StudioTheme.card)
        }
        if !job.isActive && !canAskForChanges(job) {
            Section {
                Button("Start a New Rebuild") { startingOver = true }
            }
            .listRowBackground(StudioTheme.card)
        }
    }

    private func isOutdated(_ job: CadJob) -> Bool { job.accepted && !job.isUsable(in: store.project) }
    private func pictureVersion(_ job: CadJob) -> String { "\(job.id)-\(job.revision)-\(job.files.count)" }

    private func canAskForChanges(_ job: CadJob) -> Bool {
        !job.isActive && job.status != .waitingForAgent && !isOutdated(job) && job.file("rebuilt_cad_mm.stl") != nil
    }

    private func perFaceAccuracyStrip(_ perFaceMm: [CadFace: Double]) -> some View {
        let columns = Array(
            repeating: GridItem(.flexible(), spacing: 8),
            count: verticalSizeClass == .compact ? 6 : 3
        )
        return VStack(alignment: .leading, spacing: 8) {
            Text("Per-Face Accuracy")
                .font(.caption)
                .foregroundStyle(.secondary)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(CadFace.allCases) { face in
                    faceAccuracyCell(face: face, mm: perFaceMm[face])
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func faceAccuracyCell(face: CadFace, mm: Double?) -> some View {
        let status = CadFaceStatus.of(mm)
        let color: Color
        let symbol: String
        let valueText: String
        let voiceOverStatus: String
        switch status {
        case .good:
            color = .green
            symbol = "✓"
            valueText = mm.map { String(format: "%.2f mm", $0) } ?? "—"
            voiceOverStatus = "\(valueText), within tolerance"
        case .warn:
            color = .orange
            symbol = "!"
            valueText = mm.map { String(format: "%.2f mm", $0) } ?? "—"
            voiceOverStatus = "\(valueText), moderate difference"
        case .miss:
            color = .red
            symbol = "✕"
            valueText = mm.map { String(format: "%.2f mm", $0) } ?? "—"
            voiceOverStatus = "\(valueText), needs refinement"
        case .missing:
            color = .secondary
            symbol = "—"
            valueText = "—"
            voiceOverStatus = "not measured"
        }
        return VStack(spacing: 3) {
            Text(face.title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 3) {
                Text(symbol)
                    .font(.caption.bold())
                    .foregroundStyle(color)
                if status != .missing {
                    Text(valueText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(status == .missing ? Color(.secondarySystemFill) : color.opacity(0.12))
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(face.title): \(voiceOverStatus)")
    }

    private func refineMissedAreas(_ job: CadJob, scrollProxy: ScrollViewProxy) {
        if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let hint = job.missedFaceHintText {
            message = hint
        }
        withAnimation {
            scrollProxy.scrollTo(Self.changesScrollID, anchor: .center)
        }
        editingMessage = true
    }

    private func retryWithMissedFaceHints(_ job: CadJob) {
        if let hint = job.missedFaceHintText {
            let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                notes = hint
            } else if !trimmed.contains(hint) {
                notes = "\(trimmed)\n\(hint)"
            }
        }
        showDetailDrawer = true
        startingOver = true
    }

    private func continueSection(_ job: CadJob) -> some View {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return Section {
            HStack(spacing: 8) {
                StudioBadge(text: "REV \(job.revision)", color: StudioTheme.cyan)
                if let grade = job.grade?.uppercased() {
                    StudioBadge(
                        text: grade,
                        color: grade == "PASS" ? StudioTheme.green : (grade == "WARN" ? StudioTheme.amber : StudioTheme.red)
                    )
                }
                if let distance = job.distanceMm {
                    Text(String(format: "p95 %.2f mm", distance))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(StudioTheme.muted)
                }
                Spacer()
            }
            .padding(.vertical, 2)

            TextField(
                "What should the AI fix or add next? E.g. add AC prong cutouts on top and embossed text on the side",
                text: $message, axis: .vertical
            )
            .lineLimit(2...6)
            .focused($editingMessage)
            .id(Self.changesScrollID)

            DisclosureGroup(isExpanded: $showContinueContext) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Rebuild Goal")
                        .font(.caption)
                        .foregroundStyle(StudioTheme.muted)
                    Picker("Rebuild Goal", selection: goalBinding) {
                        ForEach(CadContext.RebuildGoal.allCases) { goal in
                            Text(goal.title).tag(goal)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                TextField("What does it fit or do?", text: partFunctionBinding)
                    .lineLimit(1)
                ChipFlowLayout(spacing: 8) {
                    ForEach(CadContext.FeatureFlag.allCases) { flag in
                        featureChip(flag)
                    }
                }
                .padding(.vertical, 4)
                ForEach(measurementRows) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            TextField("Feature (e.g. Slot width)", text: measurementFeatureBinding(for: row.id))
                                .textFieldStyle(.roundedBorder)
                            TextField("mm", text: measurementMmBinding(for: row.id))
                                .keyboardType(.decimalPad)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 78)
                                .multilineTextAlignment(.trailing)
                            Text("mm").font(.subheadline).foregroundStyle(.secondary)
                            Button { removeMeasurement(row.id) } label: {
                                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove dimension")
                        }
                        if let error = row.validationError {
                            Text(error).font(.caption).foregroundStyle(StudioTheme.red)
                        }
                    }
                }
                Button { addMeasurement() } label: {
                    Label("Add Caliper Dimension", systemImage: "plus.circle")
                }
                .disabled(measurementRows.count >= CadContext.maxMeasurements)
                if hasPhotos {
                    Toggle("Include scan photos", isOn: $includeScanPhotos)
                    if includeScanPhotos {
                        Picker("Angles to send", selection: $scanPhotoCount) {
                            ForEach([4, 8, 12, 16], id: \.self) { Text("\($0)").tag($0) }
                        }
                    }
                }
                Picker("Refinement attempts", selection: $continueMaxAttempts) {
                    ForEach(Self.continueAttemptOptions, id: \.self) { Text("\($0)").tag($0) }
                }
            } label: {
                HStack {
                    Text("Context, Photos & Attempts")
                    Spacer(minLength: 6)
                    Text("\(continueMaxAttempts) tries")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(StudioTheme.muted)
                }
            }

            Button {
                sendContinue()
            } label: {
                HStack(spacing: 8) {
                    if isBusy { ProgressView().tint(StudioTheme.inkOnCyan) }
                    Image(systemName: "wand.and.stars")
                    Text("Continue Refining CAD")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(StudioPrimaryButtonStyle())
            .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
            .disabled(trimmed.isEmpty || isBusy || hasInvalidMeasurement)

            Button(role: .destructive) {
                confirmFreshStart = true
            } label: {
                Label("Clear CAD & Start Fresh from Scan", systemImage: "arrow.counterclockwise")
            }
            .disabled(isBusy)
        } header: {
            StudioSectionKicker("Continue & Improve This CAD")
        } footer: {
            if hasInvalidMeasurement {
                Text("Finish or remove incomplete caliper dimensions before continuing.")
                    .foregroundStyle(StudioTheme.red)
            } else {
                Text("Builds on your current CAD against the original scan. Clearing starts a fresh rebuild while always keeping the scan.")
            }
        }
        .listRowBackground(StudioTheme.card)
    }

    private func sendContinue() {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !hasInvalidMeasurement else { return }
        let context = currentCadContext
        Task {
            let sent = await store.changeCad(
                text,
                cadContext: context,
                includeScanPhotos: hasPhotos && includeScanPhotos,
                scanPhotoCount: scanPhotoCount,
                maxAttempts: continueMaxAttempts
            )
            if sent {
                message = ""
                isContextDirty = false
            }
        }
    }

    private func messageSection(_ job: CadJob) -> some View {
        let isReply = job.status == .waitingForReply
        return Section {
            TextField(
                isReply ? "Your answer" : "What should be different? For example: the slot is too narrow",
                text: $message, axis: .vertical
            )
            .lineLimit(2...6)
            .focused($editingMessage)
            .id(Self.changesScrollID)
            Button(isReply ? "Send the Answer" : "Ask for Changes") { send(isReply: isReply) }
                .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy || (isReply && !job.canReply))
        } header: {
            Text(isReply ? "Answer" : "Changes")
        } footer: {
            if isReply && !job.canReply { Text("This question can only be answered in Studio on your Mac.") }
        }
        .listRowBackground(StudioTheme.card)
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
        case .paused: return "pause.circle.fill"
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
        case .paused, .failed, .interrupted, .waitingForReply: return .orange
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
            .studioListStyle()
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

/// Wraps toggle chips across rows while respecting each chip's natural height.
private struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            let width = min(size.width, maxWidth)
            if x > 0 && x + width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + width)
            rowHeight = max(rowHeight, size.height)
            x += width + spacing
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            let width = min(size.width, maxWidth)
            if x > 0 && x + width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: bounds.minX + x, y: bounds.minY + y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: size.height)
            )
            rowHeight = max(rowHeight, size.height)
            x += width + spacing
        }
    }
}
