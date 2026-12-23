// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// Photos still on this iPhone: what is waiting, why, and what the user can do about it.
struct PendingUploadsSheet: View {
    @ObservedObject var sync: OrbitSyncManager
    @ObservedObject var uploads: UploadQueue
    /// Photos the camera is still saving. They are not in the queue yet.
    var inFlightCount = 0

    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false
    @State private var confirmCancelAll = false

    /// Photos that will not send until the user decides.
    private var needsDecision: Set<String> {
        Set(uploads.blockedItems.map(\.id)).union(uploads.wrongStudioIds)
    }

    private var summary: String {
        if uploads.items.isEmpty {
            return inFlightCount > 0 ? "Keep the app open until they are saved." : "Every photo is on your Mac."
        }
        if !sync.isConnected { return "These photos are safe on this iPhone. They send by themselves when Studio is back." }
        return uploads.holdReason ?? "Sending to your Mac…"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("On your Mac", value: "\(sync.sessionFrameCount)")
                    if inFlightCount > 0 {
                        LabeledContent("Saving on this iPhone", value: "\(inFlightCount)")
                    }
                    LabeledContent("Waiting on this iPhone", value: "\(uploads.items.count)")
                    if uploads.retryingCount > 0 {
                        LabeledContent("Retrying", value: "\(uploads.retryingCount)")
                            .foregroundStyle(.orange)
                    }
                    if uploads.droppedCount > 0 {
                        LabeledContent("Dropped (queue limit)", value: "\(uploads.droppedCount)")
                            .foregroundStyle(.orange)
                    }
                } footer: {
                    Text(summary)
                }

                if uploads.droppedCount > 0 {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(
                                "\(uploads.droppedCount) oldest queued photo\(uploads.droppedCount == 1 ? "" : "s") dropped to stay within the device storage limit.",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                            Button("Dismiss Notice") { uploads.clearDroppedCount() }
                                .font(.footnote.weight(.semibold))
                        }
                    }
                }

                if !uploads.items.isEmpty {
                    Section("Waiting") {
                        ForEach(uploads.items) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(item.shotId)
                                    Spacer()
                                    Text(item.createdAt, style: .time).foregroundColor(.secondary)
                                }
                                if let reason = item.blockedReason
                                    ?? (uploads.wrongStudioIds.contains(item.id) ? "Taken for a different Mac" : nil) {
                                    Text(reason).font(.caption).foregroundColor(.red)
                                }
                            }
                        }
                    }
                }

                if !uploads.items.isEmpty && needsDecision.isEmpty {
                    Section {
                        Button("Cancel & Clear Waiting Photos", role: .destructive) {
                            confirmCancelAll = true
                        }
                    } footer: {
                        Text("Cancels queued retries and frees local temporary storage on this iPhone.")
                    }
                }

                if !needsDecision.isEmpty {
                    Section {
                        Button("Try again") { uploads.retry(ids: needsDecision) }
                        Button("Send to the scan that is open now") {
                            uploads.retry(ids: needsDecision, target: sync.captureTarget())
                        }
                            .disabled(!sync.isConnected)
                        Button("Delete from this iPhone", role: .destructive) { confirmDelete = true }
                    } header: {
                        Text("\(needsDecision.count) need your decision")
                    } footer: {
                        Text("Nothing is deleted unless you choose to. Photos for another Mac send by themselves when you connect to it again.")
                    }
                }
            }
            .navigationTitle("Photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Delete these photos?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete \(needsDecision.count)", role: .destructive) {
                    uploads.delete(ids: needsDecision)
                }
            } message: {
                Text("They are not on your Mac. This cannot be undone.")
            }
            .confirmationDialog("Cancel waiting uploads?", isPresented: $confirmCancelAll, titleVisibility: .visible) {
                Button("Clear \(uploads.items.count) Waiting", role: .destructive) {
                    uploads.cancelPending()
                }
            } message: {
                Text("Photos not yet received by your Mac will be removed from this iPhone.")
            }
        }
    }
}
