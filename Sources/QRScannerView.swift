// SPDX-License-Identifier: MPL-2.0
import AVFoundation
import SwiftUI
import UIKit

/// Native AVFoundation QR code scanner sheet for pairing with OrbitScan Studio's QR modal or Bench QR sticker.
struct QRScannerSheetView: View {
    /// Says whether it was one of Studio's codes, and if not, why.
    let onCodeScanned: (String) -> PairingParseResult
    @Environment(\.dismiss) private var dismiss
    @State private var scannerError: ScannerProblem?
    /// Why the last code was refused.
    @State private var refusal: String?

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
                        Text(err.text)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                        if err.canFixInSettings, let settings = URL(string: UIApplication.openSettingsURLString) {
                            Button("Open Settings") { UIApplication.shared.open(settings) }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                } else {
                    QRScannerCameraRepresentable(
                        onCodeScanned: onCodeScanned,
                        onRefusal: { reason in withAnimation { refusal = reason } },
                        onError: { problem in
                            scannerError = problem
                        }
                    )
                    .ignoresSafeArea()

                    // Targeting reticle overlay
                    GeometryReader { geo in
                        let side = min(240, min(geo.size.width, geo.size.height) * 0.56)
                        VStack(spacing: 18) {
                            RoundedRectangle(cornerRadius: 20)
                                .stroke(refusal != nil ? Color.orange : Color.cyan, lineWidth: 3)
                                .frame(width: side, height: side)
                                .shadow(color: (refusal != nil ? Color.orange : Color.cyan).opacity(0.45), radius: 12)

                            if let refusal {
                                Label(refusal, systemImage: "exclamationmark.triangle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(2)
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

private struct ScannerProblem {
    let text: String
    var canFixInSettings = false
}

private struct QRScannerCameraRepresentable: UIViewControllerRepresentable {
    let onCodeScanned: (String) -> PairingParseResult
    let onRefusal: (String?) -> Void
    let onError: (ScannerProblem) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onCodeScanned = onCodeScanned
        vc.onRefusal = onRefusal
        vc.onError = onError
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCodeScanned: ((String) -> PairingParseResult)?
    /// Why a code was refused, then nil once the next one may be read.
    var onRefusal: ((String?) -> Void)?
    var onError: ((ScannerProblem) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "org.orbitscan.ios.qrscanner", qos: .userInitiated)
    private var isConfigured = false // sessionQueue

    // Main queue only.
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didScan = false
    private var isOnScreen = false
    private var device: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationWatcher: NSKeyValueObservation?
    private var sessionWatchers: [NSObjectProtocol] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview
    }

    deinit { stopWatching() }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isOnScreen = true
        watchSession()
        startIfAllowed()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        didScan = false
        followRotation()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isOnScreen = false
        stopWatching()
        stop()
    }

    // MARK: - Permission

    private func startIfAllowed() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            start()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                // Asks again, so a refusal is explained in one place.
                DispatchQueue.main.async {
                    guard let self, self.isOnScreen else { return }
                    self.startIfAllowed()
                }
            }
        case .restricted:
            fail("Camera use is restricted on this iPhone, for example by Screen Time.", canFixInSettings: true)
        default:
            fail("OrbitScan may not use the camera. Allow it in Settings to scan Studio's QR code.", canFixInSettings: true)
        }
    }

    // MARK: - Camera

    private func start() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.isConfigured, !self.configure() { return }
            Self.setUpLens(of: self.session, forCodes: true)
            if !self.session.isRunning { self.session.startRunning() }
        }
    }

    /// sessionQueue.
    private func configure() -> Bool {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else {
            return fail("Could not access rear camera for QR pairing.")
        }

        session.beginConfiguration()
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            return fail("Camera input unavailable.")
        }
        session.addInput(input)

        let metadataOutput = AVCaptureMetadataOutput()
        if session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            if metadataOutput.availableMetadataObjectTypes.contains(.qr) {
                metadataOutput.metadataObjectTypes = [.qr]
            }
        }
        session.commitConfiguration()
        isConfigured = true
        DispatchQueue.main.async {
            self.device = device
            self.followRotation()
        }
        return true
    }

    @discardableResult
    private func fail(_ text: String, canFixInSettings: Bool = false) -> Bool {
        DispatchQueue.main.async { self.onError?(ScannerProblem(text: text, canFixInSettings: canFixInSettings)) }
        return false
    }

    private func stop() {
        sessionQueue.async { [session] in
            // First the lens, before the app's own camera wants it.
            Self.setUpLens(of: session, forCodes: false)
            if session.isRunning { session.stopRunning() }
        }
    }

    /// sessionQueue. The code is on a screen or a sticker in front of the user. These settings belong to the lens,
    /// not to this session: left behind, they would put scan photos out of focus.
    private static func setUpLens(of session: AVCaptureSession, forCodes: Bool) {
        guard let device = (session.inputs.first as? AVCaptureDeviceInput)?.device,
              (try? device.lockForConfiguration()) != nil else { return }
        if device.isAutoFocusRangeRestrictionSupported { device.autoFocusRangeRestriction = forCodes ? .near : .none }
        if forCodes, device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        let zoom = forCodes ? zoomForSmallCode(device) : 1
        device.videoZoomFactor = min(max(zoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        device.unlockForConfiguration()
    }

    /// Newer iPhones cannot focus closer than about 20 cm. Without zoom a small code tempts the user to move in
    /// until it is blurred. Zoomed, it is large enough from a distance where it is sharp.
    private static func zoomForSmallCode(_ device: AVCaptureDevice) -> CGFloat {
        let nearestMm = Double(device.minimumFocusDistance)
        let fieldOfView = Double(device.activeFormat.videoFieldOfView) * .pi / 180
        guard nearestMm > 0, fieldOfView > 0 else { return 1 }
        let codeMm = 30.0, shareOfPicture = 0.3
        let wantedMm = codeMm / shareOfPicture / 2 / tan(fieldOfView / 2)
        return CGFloat(min(max(nearestMm / wantedMm, 1), 2))
    }

    /// A phone call, or the app's own camera still letting go of the lens, stops the scanner. Carry on afterwards.
    private func watchSession() {
        guard sessionWatchers.isEmpty else { return }
        let center = NotificationCenter.default
        sessionWatchers = [
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { [weak self] _ in
                self?.didScan = false
            },
            center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main) { [weak self] _ in
                guard let self, self.isOnScreen else { return }
                self.start()
            },
        ]
    }

    private func stopWatching() {
        sessionWatchers.forEach(NotificationCenter.default.removeObserver)
        sessionWatchers = []
        rotationWatcher = nil
        rotationCoordinator = nil
    }

    /// Keeps the picture upright. Works only with the camera known and the layer on screen, whichever comes last.
    private func followRotation() {
        guard isOnScreen, let device, let previewLayer, view.window != nil else { return }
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

    // MARK: - Reading codes

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didScan, isOnScreen,
              let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = readable.stringValue,
              !value.isEmpty,
              let result = onCodeScanned?(value) else {
            return
        }
        didScan = true
        let feedback = UINotificationFeedbackGenerator()
        if let refusal = Self.refusal(for: result) {
            feedback.notificationOccurred(.warning)
            onRefusal?(refusal)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                self?.didScan = false
                self?.onRefusal?(nil)
            }
            return
        }
        feedback.notificationOccurred(.success)
        stop()
    }

    private static func refusal(for result: PairingParseResult) -> String? {
        switch result {
        case .valid: return nil
        case .needsHTTPS: return "QR code uses HTTP — OrbitScan requires HTTPS"
        case .unsupportedHost(let host): return "Host \(host) is not on your local network"
        case .notOrbitScan: return "That is not an OrbitScan Studio code"
        }
    }
}
