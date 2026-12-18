// SPDX-License-Identifier: MPL-2.0
import AVFoundation
import SwiftUI
import UIKit

/// Native AVFoundation QR code scanner sheet for pairing with OrbitScan Studio's QR modal or Bench QR sticker.
struct QRScannerSheetView: View {
    /// Returns whether it was one of Studio's codes.
    let onCodeScanned: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var scannerError: String?
    @State private var showWrongCode = false

    var body: some View {
        NavigationStack {
            ZStack {
                if let err = scannerError {
                    VStack(spacing: 12) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.system(size: 48))
                            .foregroundColor(.orange)
                        Text("Camera Unavailable")
                            .font(.headline)
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                } else {
                    QRScannerCameraRepresentable(
                        onCodeScanned: onCodeScanned,
                        onWrongCode: { isShown in withAnimation { showWrongCode = isShown } },
                        onError: { errMsg in
                            scannerError = errMsg
                        }
                    )
                    .ignoresSafeArea()

                    // Targeting reticle overlay
                    GeometryReader { geo in
                        let side = min(240, min(geo.size.width, geo.size.height) * 0.56)
                        VStack(spacing: 18) {
                            RoundedRectangle(cornerRadius: 20)
                                .stroke(showWrongCode ? Color.orange : Color.cyan, lineWidth: 3)
                                .frame(width: side, height: side)
                                .shadow(color: (showWrongCode ? Color.orange : Color.cyan).opacity(0.45), radius: 12)

                            if showWrongCode {
                                Label("That is not an OrbitScan Studio code", systemImage: "exclamationmark.triangle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(Color.orange)
                                    .clipShape(Capsule())
                            } else {
                                Text("Point at OrbitScan Studio's QR Code")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(.ultraThinMaterial)
                                    .clipShape(Capsule())
                            }
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                    }
                    .allowsHitTesting(false)
                }
            }
            .navigationTitle("Scan Studio QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

private struct QRScannerCameraRepresentable: UIViewControllerRepresentable {
    let onCodeScanned: (String) -> Bool
    let onWrongCode: (Bool) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onCodeScanned = onCodeScanned
        vc.onWrongCode = onWrongCode
        vc.onError = onError
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCodeScanned: ((String) -> Bool)?
    /// True when another code was read, false once the next one may be read.
    var onWrongCode: ((Bool) -> Void)?
    var onError: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "org.orbitscan.ios.qrscanner", qos: .userInitiated)
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didScan = false
    // Main queue only.
    private var device: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationWatcher: NSKeyValueObservation?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview

        sessionQueue.async { [weak self] in
            self?.configureAndStart()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        followRotation()
    }

    /// Keeps the picture upright. Works only with the camera known and the layer on screen, whichever comes last.
    private func followRotation() {
        guard let device, let previewLayer, view.window != nil else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = coordinator
        rotationWatcher = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]
        ) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview
            guard let connection = self?.previewLayer?.connection, connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [weak self] in
            if self?.session.isRunning == true {
                self?.session.stopRunning()
            }
        }
    }

    private func configureAndStart() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else {
            DispatchQueue.main.async {
                self.onError?("Could not access rear camera for QR pairing.")
            }
            return
        }

        session.beginConfiguration()
        if session.canAddInput(input) {
            session.addInput(input)
        } else {
            session.commitConfiguration()
            DispatchQueue.main.async {
                self.onError?("Camera input unavailable.")
            }
            return
        }

        let metadataOutput = AVCaptureMetadataOutput()
        if session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            if metadataOutput.availableMetadataObjectTypes.contains(.qr) {
                metadataOutput.metadataObjectTypes = [.qr]
            }
        }
        session.commitConfiguration()
        session.startRunning()
        DispatchQueue.main.async {
            self.device = device
            self.followRotation()
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didScan,
              let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = readable.stringValue,
              !value.isEmpty else {
            return
        }
        didScan = true
        let feedback = UINotificationFeedbackGenerator()
        guard onCodeScanned?(value) == true else {
            feedback.notificationOccurred(.warning)
            onWrongCode?(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                self?.didScan = false
                self?.onWrongCode?(false)
            }
            return
        }
        feedback.notificationOccurred(.success)
        sessionQueue.async { [weak self] in
            self?.session.stopRunning()
        }
    }
}
