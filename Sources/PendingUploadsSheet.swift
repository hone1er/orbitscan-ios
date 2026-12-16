// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// Photos still on this iPhone: what is waiting, why, and what the user can do about it.
struct PendingUploadsSheet: View {
    @ObservedObject var sync: OrbitSyncManager
    @ObservedObject var uploads: UploadQueue

    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false

    private var summary: String {
        if uploads.items.isEmpty { return "Every photo is on your Mac." }
        if !sync.isConnected { return "These photos are safe on this iPhone. They send by themselves when Studio is back." }
        return uploads.holdReason ?? "Sending to your Mac…"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("On your Mac", value: "\(sync.sessionFrameCount)")
                    LabeledContent("Waiting on this iPhone", value: "\(uploads.items.count)")
                } footer: {
                    Text(summary)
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
                                if let reason = item.blockedReason {
                                    Text(reason).font(.caption).foregroundColor(.red)
                                }
                            }
                        }
                    }
                }

                if !uploads.blockedItems.isEmpty {
                    Section {
                        Button("Try again") { uploads.retryBlocked() }
                        Button("Send to the scan that is open now") { sync.sendBlockedToCurrentScan() }
                            .disabled(!sync.isConnected)
                        Button("Delete from this iPhone", role: .destructive) { confirmDelete = true }
                    } header: {
                        Text("Studio did not accept \(uploads.blockedItems.count)")
                    } footer: {
                        Text("Nothing is deleted unless you choose to.")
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
                Button("Delete \(uploads.blockedItems.count)", role: .destructive) {
                    uploads.delete(ids: Set(uploads.blockedItems.map(\.id)))
                }
            } message: {
                Text("They are not on your Mac. This cannot be undone.")
            }
        }
    }
}
