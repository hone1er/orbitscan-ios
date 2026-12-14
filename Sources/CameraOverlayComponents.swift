// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// Compact live roll-horizon and tilt-elevation HUD widget for repeatable photogrammetry angles.
struct LevelIndicatorOverlay: View {
    let motion: MotionTelemetry

    private var clampedRoll: Double {
        max(-45, min(45, motion.rollDeg))
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Capsule()
                    .fill(Color.white.opacity(0.18))
                    .frame(width: 58, height: 6)

                Rectangle()
                    .fill(motion.isRollLevel ? Color.green : Color.cyan)
                    .frame(width: 36, height: 3)
                    .rotationEffect(.degrees(-clampedRoll))

                Circle()
                    .stroke(motion.isRollLevel ? Color.green : Color.white.opacity(0.6), lineWidth: 1.5)
                    .frame(width: 8, height: 8)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("TILT \(motion.tiltElevationDeg)°")
                    .font(.caption2.bold().monospacedDigit())
                    .foregroundColor(.white)
                Text(String(format: "ROLL %+.1f°", motion.rollDeg))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(motion.isRollLevel ? .green : .secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// Reusable compact status pill for viewfinder HUD indicators (LiDAR, Lock, Resolution, Connection).
struct StatusBadgePill: View {
    let icon: String
    let label: String
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2.bold())
            Text(label)
                .font(.caption2.bold().monospacedDigit())
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.22))
        .overlay(
            Capsule()
                .stroke(tint.opacity(0.75), lineWidth: 1)
        )
        .foregroundColor(tint)
        .clipShape(Capsule())
    }
}

/// Explicit user-confirmation sheet for self-signed local LAN OrbitScan Studio TLS certificates (TOFU),
/// including a prominent warning when a previously trusted host presents a changed certificate fingerprint.
struct CertificateTrustSheetView: View {
    let pending: PendingCertificateTrust
    let onTrust: () -> Void
    let onReject: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if pending.isCertificateChange {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.title2)
                                .foregroundColor(.red)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Certificate Fingerprint Changed!")
                                    .font(.headline)
                                    .foregroundColor(.red)
                                Text("This previously trusted host (\(pending.host)) is now presenting a different TLS certificate. This can happen if you regenerated Studio's `.certs/` or if an attacker is intercepting local traffic. Verify the new fingerprint on your Mac before trusting.")
                                    .font(.footnote)
                                    .foregroundColor(.primary)
                            }
                        }
                        .padding(12)
                        .background(Color.red.opacity(0.16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Color.red.opacity(0.7), lineWidth: 1.5)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        HStack(spacing: 12) {
                            Image(systemName: "lock.shield")
                                .font(.system(size: 36))
                                .foregroundColor(.cyan)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Trust Local Studio Certificate?")
                                    .font(.headline)
                                Text("First connection to \(pending.host)")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                        }

                        Text("OrbitScan Studio generates a local self-signed HTTPS certificate on your Mac. Verify the SHA-256 fingerprint below matches your Studio server before trusting it.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        LabeledContent("Host", value: pending.host)
                        LabeledContent("Certificate", value: pending.commonName)

                        if let prevFormatted = pending.formattedPreviousFingerprint {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Previously Trusted SHA-256")
                                    .font(.caption.bold())
                                    .foregroundColor(.secondary)
                                Text(prevFormatted)
                                    .font(.system(.caption2, design: .monospaced))
                                    .textSelection(.enabled)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.white.opacity(0.05))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(pending.isCertificateChange ? "New SHA-256 Fingerprint" : "SHA-256 Fingerprint")
                                .font(.caption.bold())
                                .foregroundColor(pending.isCertificateChange ? .red : .secondary)
                            Text(pending.formattedFingerprint)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.white.opacity(0.06))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                    HStack(spacing: 12) {
                        Button("Reject", role: .destructive, action: onReject)
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity)

                        Button(
                            pending.isCertificateChange ? "Replace & Trust" : "Trust & Connect",
                            action: onTrust
                        )
                        .buttonStyle(.borderedProminent)
                        .tint(pending.isCertificateChange ? .red : .cyan)
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding()
            }
            .navigationTitle("TLS Verification")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }
}

/// Explicit confirmation sheet shown after scanning a QR code before switching Studio hosts or applying a TLS pin.
struct QRPairingConfirmSheetView: View {
    let payload: PairingPayload
    let currentHubURL: String
    let currentCertPin: String
    let hasActiveToken: Bool
    let onConfirm: () -> Void
    let onCancel: () -> Void

    private var isHostChange: Bool {
        let cur = currentHubURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !cur.isEmpty && cur != payload.hubBaseURL.lowercased()
    }

    private var isPinChange: Bool {
        guard let newPin = payload.certPinSHA256, !newPin.isEmpty else { return false }
        let curPin = OrbitSyncManager.normalizedPin(currentCertPin)
        return !curPin.isEmpty && curPin != newPin
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.system(size: 34))
                            .foregroundColor(.cyan)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Confirm Studio Pairing")
                                .font(.headline)
                            Text("Review the scanned local server before connecting")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Studio Hub", value: payload.hubBaseURL)
                        if let sid = payload.sessionId {
                            LabeledContent("Session ID", value: sid)
                        } else {
                            LabeledContent("Session ID", value: "Select after connecting")
                        }
                        if let pin = payload.formattedPin {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Embedded TLS SHA-256 Pin")
                                    .font(.caption.bold())
                                    .foregroundColor(.orange)
                                Text(pin)
                                    .font(.system(.caption2, design: .monospaced))
                                    .textSelection(.enabled)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                    if isHostChange {
                        Label(
                            hasActiveToken
                                ? "Switching to a different Studio host will clear your current API token for security."
                                : "This QR code switches from \(currentHubURL) to \(payload.hubBaseURL).",
                            systemImage: "exclamationmark.shield"
                        )
                        .font(.footnote)
                        .foregroundColor(.orange)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    if isPinChange {
                        Label(
                            "This QR code replaces your previously configured TLS certificate pin.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.footnote)
                        .foregroundColor(.red)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    HStack(spacing: 12) {
                        Button("Cancel", role: .cancel, action: onCancel)
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity)

                        Button("Apply & Connect", action: onConfirm)
                            .buttonStyle(.borderedProminent)
                            .tint(.cyan)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding()
            }
            .navigationTitle("Confirm QR Pairing")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
    }
}
