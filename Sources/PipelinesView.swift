// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// The pipelines Studio has, and what they did for this project.
struct PipelinesView: View {
    @ObservedObject var store: StudioStore
    @State private var isLoaded = false

    var body: some View {
        List {
            if !isLoaded && store.pipelines.isEmpty {
                HStack {
                    Text("Asking your extensions…")
                    Spacer()
                    ProgressView()
                }
            } else {
                Section {
                    if store.pipelines.isEmpty {
                        Text("There are no pipelines yet. Make one in Studio on your Mac, under Extensions & Pipelines.")
                    }
                    ForEach(store.pipelines) { pipeline in
                        NavigationLink(value: Screen.pipeline(pipeline.id)) { row(pipeline) }
                    }
                } footer: {
                    if isLoaded && !store.extensions.contains(where: \.isRunning) {
                        Text("No extension is running. Start them on the Mac that runs Studio, then pull down to refresh.")
                    }
                }
                .listRowBackground(StudioTheme.card)
            }
            if !store.runs.isEmpty {
                Section("Runs for This Project") {
                    ForEach(store.runs) { run in
                        NavigationLink(value: Screen.run(run.id)) { RunRow(run: run) }
                    }
                }
                .listRowBackground(StudioTheme.card)
            }
        }
        .navigationTitle("Pipelines")
        .navigationBarTitleDisplayMode(.inline)
        .studioListStyle()
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        await store.loadPipelines()
        isLoaded = true
    }

    private func row(_ pipeline: Pipeline) -> some View {
        let steps = pipeline.steps.map { $0.title(store.extensions) }
        return VStack(alignment: .leading, spacing: 4) {
            Text(pipeline.name)
            Text(steps.joined(separator: ", ")).font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

private struct RunRow: View {
    let run: PipelineRun

    private var subtitle: String {
        guard let date = run.createdAt else { return run.title }
        return run.title + ", " + date.formatted(.dateTime.month().day().hour().minute())
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(run.name)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
        } icon: {
            if run.isActive { ProgressView() } else { Image(systemName: run.status.icon).foregroundStyle(run.status.color) }
        }
    }
}

private extension PipelineRun.Status {
    var icon: String {
        switch self {
        case .running: return "gearshape.2"
        case .needsAnswer: return "questionmark.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .failed, .interrupted: return "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .running: return .primary
        case .completed: return .green
        case .needsAnswer, .failed, .interrupted: return .orange
        }
    }
}

// MARK: - Before a run

/// One pipeline: its steps, their settings for this run, and the button to start it.
struct PipelineView: View {
    @ObservedObject var store: StudioStore
    let id: String
    let onStart: (String) -> Void

    @State private var changes: Pipeline.Changes = [:]

    private var isBusy: Bool { store.busy.contains(.pipeline) }

    var body: some View {
        List {
            if let pipeline = store.pipeline(id) {
                Section {
                    if !pipeline.summary.isEmpty { Text(pipeline.summary) }
                    if let automatic = pipeline.automatic { Label(automatic, systemImage: "clock.arrow.circlepath") }
                    runButton(pipeline)
                }
                ForEach(Array(pipeline.steps.enumerated()), id: \.element.id) { index, step in
                    StepSettings(
                        number: index + 1, step: step,
                        found: store.extensions.first { $0.id == step.extensionId },
                        title: step.title(store.extensions),
                        changes: Binding(get: { changes[step.id] ?? [:] }, set: { changes[step.id] = $0 })
                    )
                }
            } else {
                Text("This pipeline is no longer in Studio.")
            }
        }
        .navigationTitle(store.pipeline(id)?.name ?? "Pipeline")
        .navigationBarTitleDisplayMode(.inline)
        .studioListStyle()
        .scrollDismissesKeyboard(.interactively)
        .task { await store.loadPipelines() }
        .refreshable { await store.loadPipelines() }
    }

    @ViewBuilder
    private func runButton(_ pipeline: Pipeline) -> some View {
        let problem = problem(pipeline)
        if let problem {
            Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        Button {
            Task { if let run = await store.start(pipeline, changes: changes) { onStart(run) } }
        } label: {
            HStack {
                if isBusy { ProgressView() } else { Image(systemName: "play.fill") }
                Text("Run on This Project")
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
        .disabled(problem != nil || isBusy)
    }

    private func problem(_ pipeline: Pipeline) -> String? {
        if let blocker = pipeline.blocker(project: store.project, extensions: store.extensions) { return blocker }
        return pipeline.wrongNumber(in: changes, extensions: store.extensions).map { "\"\($0)\" needs a number." }
    }
}

private struct StepSettings: View {
    let number: Int
    let step: Pipeline.Step
    let found: StudioExtension?
    let title: String
    @Binding var changes: [String: FieldValue]

    private var fields: [ExtensionField] { (found?.fields ?? []).filter { !step.filledIn.contains($0.name) } }

    var body: some View {
        Section {
            if let summary = found?.summary, !summary.isEmpty {
                Text(summary).font(.subheadline).foregroundStyle(.secondary)
            }
            if !fields.isEmpty {
                DisclosureGroup(changes.isEmpty ? "Settings" : "Settings, Changed for This Run") {
                    ForEach(fields) { FieldRow(field: $0, value: value(of: $0)) }
                    if !changes.isEmpty { Button("Undo the Changes") { changes = [:] } }
                }
            }
        } header: {
            Text("\(number). \(title)").textCase(nil)
        }
    }

    private func value(of field: ExtensionField) -> Binding<FieldValue?> {
        Binding(
            get: { changes[field.name] ?? step.value(of: field) },
            set: { changes[field.name] = $0 == step.value(of: field) ? nil : $0 }
        )
    }
}

private struct FieldRow: View {
    let field: ExtensionField
    @Binding var value: FieldValue?
    @FocusState private var typing: Bool

    private var text: Binding<String> {
        Binding(get: { value?.text ?? "" }, set: { value = .text($0) })
    }

    var body: some View {
        switch field.kind {
        case .toggle:
            Toggle(field.label, isOn: Binding(
                get: { value == .flag(true) },
                set: { value = .flag($0) }
            ))
        case .choice(let choices):
            Picker(field.label, selection: text) {
                // A pipeline can hold a value the extension no longer offers.
                if !choices.contains(where: { $0.value == text.wrappedValue }) {
                    Text(text.wrappedValue.isEmpty ? "Not set" : text.wrappedValue).tag(text.wrappedValue)
                }
                ForEach(choices, id: \.self) { Text($0.title).tag($0.value) }
            }
            .pickerStyle(.navigationLink)
        case .number:
            HStack {
                Text(field.label).accessibilityHidden(true)
                Spacer()
                TextField("Number", text: text)
                    .keyboardType(.numbersAndPunctuation)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 110)
                    .focused($typing)
                    .accessibilityLabel(field.label)
            }
            .contentShape(Rectangle())
            .onTapGesture { typing = true }
        case .text, .longText:
            VStack(alignment: .leading, spacing: 4) {
                Text(field.label).font(.subheadline).foregroundStyle(.secondary)
                TextField(field.placeholder, text: text, axis: .vertical)
                    .lineLimit(field.kind == .longText ? 2...6 : 1...3)
                    .accessibilityLabel(field.label)
            }
        }
    }
}

// MARK: - During and after a run

struct PipelineRunView: View {
    @ObservedObject var store: StudioStore
    let id: String

    @State private var message = ""
    @State private var previewFile: PreviewableFile?

    private var run: PipelineRun? { store.runs.first { $0.id == id } }
    private var isBusy: Bool { store.busy.contains(.pipeline) }

    var body: some View {
        List {
            if let run {
                Section {
                    HStack(spacing: 10) {
                        if run.isActive {
                            ProgressView()
                        } else {
                            Image(systemName: run.status.icon).foregroundStyle(run.status.color)
                        }
                        Text(run.title).font(.headline)
                    }
                    if run.status == .interrupted { Text("Run the pipeline again to finish it.") }
                }
                .listRowBackground(StudioTheme.card)
                if let step = run.question { questionSection(run, step) }
                ForEach(run.steps) { step in
                    Section {
                        stepRows(step)
                    } header: {
                        Text("\(step.id + 1). \(step.title(store.extensions))").textCase(nil)
                    }
                    .listRowBackground(StudioTheme.card)
                }
            } else {
                Text("This run is no longer in Studio.")
            }
        }
        .navigationTitle(run?.name ?? "Run")
        .navigationBarTitleDisplayMode(.inline)
        .studioListStyle()
        .sheet(item: $previewFile) { file in
            FilePreviewSheet(store: store, file: file, version: run?.updated ?? "")
        }
        .refreshable { await store.loadRun(id) }
        .task(id: run?.isActive) {
            // Most steps take a second or two, so follow closely while this screen is open.
            while !Task.isCancelled, run?.isActive == true {
                try? await Task.sleep(for: .seconds(1))
                await store.loadRun(id)
            }
        }
    }

    private func questionSection(_ run: PipelineRun, _ step: PipelineRun.Step) -> some View {
        Section {
            Text(step.question)
            TextField("Add a note or an answer, optional", text: $message, axis: .vertical).lineLimit(1...5)
            HStack {
                Button("Approve") { answer(run, .approve) }.buttonStyle(.borderedProminent)
                Button("Reject", role: .destructive) { answer(run, .reject) }.buttonStyle(.bordered)
                Spacer()
                if isBusy { ProgressView() }
            }
            .disabled(isBusy)
            Button("Send Only the Answer") { answer(run, nil) }
                .disabled(isBusy || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } header: {
            Text("Your Decision")
        } footer: {
            Text("Approve goes on with the next step. Reject stops this step.")
        }
    }

    private func answer(_ run: PipelineRun, _ decision: StudioStore.Decision?) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { if await store.answer(run, decision, message: text) { message = "" } }
    }

    @ViewBuilder
    private func stepRows(_ step: PipelineRun.Step) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if step.status == .running {
                ProgressView()
            } else {
                Image(systemName: icon(step.status)).foregroundStyle(color(step.status))
            }
            Text(text(step)).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        ForEach(step.files) { file in
            let previewable = PreviewableFile(name: file.name, path: file.path)
            Button { open(file) } label: {
                HStack(spacing: 10) {
                    Image(systemName: previewable.icon).foregroundStyle(StudioTheme.cyan)
                    Text(file.name).foregroundStyle(StudioTheme.text).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    StudioBadge(text: previewable.badgeLabel, color: StudioTheme.sky)
                    Image(systemName: "eye").font(.caption).foregroundStyle(StudioTheme.muted)
                }
            }
            .accessibilityLabel("Preview \(file.name)")
        }
    }

    private func text(_ step: PipelineRun.Step) -> String {
        switch step.status {
        case .waiting: return "Waiting for the step before it"
        case .running: return "Working…"
        case .needsAnswer: return "Waiting for your decision"
        case .completed: return step.message ?? "Done"
        case .failed: return step.message ?? "This step failed."
        case .skipped: return step.message ?? "Not run"
        }
    }

    private func icon(_ status: PipelineRun.Step.Status) -> String {
        switch status {
        case .waiting: return "circle"
        case .running: return "gearshape.2"
        case .needsAnswer: return "questionmark.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .skipped: return "minus.circle"
        }
    }

    private func color(_ status: PipelineRun.Step.Status) -> Color {
        switch status {
        case .completed: return .green
        case .needsAnswer, .failed: return .orange
        case .waiting, .running, .skipped: return .secondary
        }
    }

    /// Preview inline first; downloading/sharing is an explicit action inside the preview sheet.
    private func open(_ file: PipelineRun.File) {
        previewFile = PreviewableFile(name: file.name, path: file.path)
    }
}
