// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import UIKit

/// A picture from Studio that can be pinched to look at details, for example whether a photo is really sharp.
struct ZoomablePicture: View {
    let store: StudioStore
    let path: String
    var version = ""

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                ZoomView(image: image)
            } else if failed {
                ContentUnavailableView("The picture could not be loaded", systemImage: "photo")
            } else {
                ProgressView()
            }
        }
        .task(id: path + version) {
            image = await store.picture(path, version: version)
            failed = image == nil
        }
    }
}

struct ZoomedPicture: Identifiable {
    let path: String
    let version: String
    var id: String { path + version }
}

struct PictureSheet: View {
    let store: StudioStore
    let picture: ZoomedPicture
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZoomablePicture(store: store, path: picture.path, version: picture.version)
                .background(StudioTheme.bg)
                .navigationTitle("CAD and Scan")
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(StudioTheme.bg2.opacity(0.95), for: .navigationBar)
                .toolbarColorScheme(.dark, for: .navigationBar)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct ZoomView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> PictureScrollView { PictureScrollView() }
    func updateUIView(_ view: PictureScrollView, context: Context) { view.picture.image = image }
}

private final class PictureScrollView: UIScrollView, UIScrollViewDelegate {
    let picture = UIImageView()
    private var lastBoundsSize = CGSize.zero

    init() {
        super.init(frame: .zero)
        delegate = self
        maximumZoomScale = 8
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        picture.contentMode = .scaleAspectFit
        addSubview(picture)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Also when zoomed in: after turning the phone, the old size would leave the picture off to one side.
        guard lastBoundsSize != bounds.size else { return }
        lastBoundsSize = bounds.size
        zoomScale = 1
        contentOffset = .zero
        picture.frame = CGRect(origin: .zero, size: bounds.size)
        contentSize = bounds.size
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        guard zoomScale == 1 else { return setZoomScale(1, animated: true) }
        let point = tap.location(in: picture)
        zoom(to: CGRect(x: point.x - bounds.width / 6, y: point.y - bounds.height / 6, width: bounds.width / 3, height: bounds.height / 3), animated: true)
    }
}
