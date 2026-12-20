// SPDX-License-Identifier: MPL-2.0
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Every photo of the open project. Blurry ones are marked, because Studio leaves them out of the model.
struct PhotosView: View {
    @ObservedObject var store: StudioStore
    @State private var shown: StudioPhoto?

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 4)]
    private var photos: [StudioPhoto] { store.project?.photos ?? [] }
    private var rejected: Int { photos.filter(\.isRejected).count }

    var body: some View {
        ScrollView {
            if rejected > 0 {
                Label(
                    "\(rejected) blurry photo\(rejected == 1 ? " is" : "s are") not used for the model.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.subheadline).foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
            }
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(photos.reversed()) { photo in
                    Button { shown = photo } label: {
                        StudioPicture(store: store, path: photo.thumbnailPath)
                            .aspectRatio(1, contentMode: .fit)
                            .opacity(photo.isRejected ? 0.45 : 1)
                            .overlay(alignment: .bottomTrailing) {
                                if photo.isRejected {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange).padding(6)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(photo.isRejected ? "Blurry photo" : "Photo")
                }
            }
            .padding(4)
        }
        .overlay {
            if photos.isEmpty { ContentUnavailableView("No photos yet", systemImage: "camera") }
        }
        .navigationTitle("\(photos.count) Photo\(photos.count == 1 ? "" : "s")")
        .navigationBarTitleDisplayMode(.inline)
        .studioCanvas()
        .toolbarBackground(StudioTheme.bg2.opacity(0.95), for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .sheet(item: $shown) { PhotoSheet(store: store, photo: $0) }
    }
}

private struct PhotoSheet: View {
    @ObservedObject var store: StudioStore
    let photo: StudioPhoto

    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        NavigationStack {
            // On its side, the phone has room next to the picture but not under it.
            let isFlat = verticalSizeClass == .compact
            let layout = isFlat
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            layout {
                ZoomablePicture(store: store, path: photo.imagePath ?? photo.thumbnailPath ?? "")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if photo.isRejected || !photo.warnings.isEmpty {
                    if isFlat {
                        ScrollView { remarks }.frame(width: 200)
                    } else {
                        remarks
                    }
                }
            }
            .padding()
            .navigationTitle("Photo")
            .navigationBarTitleDisplayMode(.inline)
            .studioCanvas()
            .toolbarBackground(StudioTheme.bg2.opacity(0.95), for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .bottomBar) {
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                        .disabled(store.busy.contains(.deletePhoto))
                }
            }
            .confirmationDialog("Delete this photo?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete Photo", role: .destructive) {
                    Task {
                        await store.deletePhoto(photo)
                        dismiss()
                    }
                }
            } message: {
                Text("It is deleted from your Mac too.")
            }
        }
    }

    private var remarks: some View {
        VStack(alignment: .leading, spacing: 8) {
            if photo.isRejected {
                Label("Not used for the model", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            ForEach(photo.warnings, id: \.self) { Text($0).font(.subheadline).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Reads a picked photo as it is when Studio can use it, so its lens information stays. Anything else becomes a JPEG.
enum ImportedPhoto {
    static func read(_ item: PhotosPickerItem) async -> (data: Data, fileExtension: String, mimeType: String)? {
        guard let data = try? await item.loadTransferable(type: Data.self) else { return nil }
        return await Task.detached { prepare(data) }.value
    }

    static func prepare(_ data: Data) -> (data: Data, fileExtension: String, mimeType: String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String? else { return nil }
        switch UTType(type) {
        case .some(.heic): return (data, "heic", "image/heic")
        case .some(.jpeg): return (data, "jpg", "image/jpeg")
        case .some(.png): return (data, "png", "image/png")
        case .some(.tiff): return (data, "tiff", "image/tiff")
        default:
            let output = NSMutableData()
            guard let target = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImageFromSource(target, source, 0, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
            return CGImageDestinationFinalize(target) ? (output as Data, "jpg", "image/jpeg") : nil
        }
    }
}
