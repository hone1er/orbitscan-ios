// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// Visual tokens matching OrbitScan Studio on macOS (`--bg`, `--card`, `--cyan`, `--blue`, `--indigo`, etc.).
enum StudioTheme {
    static let bg = Color(red: 0x08 / 255.0, green: 0x0C / 255.0, blue: 0x13 / 255.0)
    static let bg2 = Color(red: 0x0D / 255.0, green: 0x13 / 255.0, blue: 0x1F / 255.0)
    static let card = Color(red: 0x11 / 255.0, green: 0x18 / 255.0, blue: 0x26 / 255.0)
    static let card2 = Color(red: 0x17 / 255.0, green: 0x21 / 255.0, blue: 0x33 / 255.0)
    static let input = Color(red: 0x0A / 255.0, green: 0x10 / 255.0, blue: 0x1B / 255.0)
    static let border = Color(red: 148 / 255.0, green: 163 / 255.0, blue: 184 / 255.0).opacity(0.30)
    static let borderSubtle = Color(red: 148 / 255.0, green: 163 / 255.0, blue: 184 / 255.0).opacity(0.18)
    static let text = Color(red: 0xF1 / 255.0, green: 0xF5 / 255.0, blue: 0xF9 / 255.0)
    static let muted = Color(red: 0x9A / 255.0, green: 0xA9 / 255.0, blue: 0xC1 / 255.0)
    static let cyan = Color(red: 0x22 / 255.0, green: 0xD3 / 255.0, blue: 0xEE / 255.0)
    static let sky = Color(red: 0x38 / 255.0, green: 0xBD / 255.0, blue: 0xF8 / 255.0)
    static let blue = Color(red: 0x3B / 255.0, green: 0x82 / 255.0, blue: 0xF6 / 255.0)
    static let indigo = Color(red: 0x63 / 255.0, green: 0x66 / 255.0, blue: 0xF1 / 255.0)
    static let amber = Color(red: 0xF5 / 255.0, green: 0x9E / 255.0, blue: 0x0B / 255.0)
    static let green = Color(red: 0x10 / 255.0, green: 0xB9 / 255.0, blue: 0x81 / 255.0)
    static let red = Color(red: 0xEF / 255.0, green: 0x44 / 255.0, blue: 0x44 / 255.0)
    static let inkOnCyan = Color(red: 0x04 / 255.0, green: 0x13 / 255.0, blue: 0x1F / 255.0)

    static let brandGradient = LinearGradient(
        colors: [cyan, sky],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static var canvasBackground: some View {
        ZStack {
            LinearGradient(
                colors: [bg, bg2, bg],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [cyan.opacity(0.08), .clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 340
            )
            RadialGradient(
                colors: [indigo.opacity(0.06), .clear],
                center: .bottomLeading,
                startRadius: 20,
                endRadius: 320
            )
        }
        .ignoresSafeArea()
    }
}

/// Compact OrbitScan "OS" monogram matching the Studio web top navigation logo.
struct StudioBrandMark: View {
    var size: CGFloat = 28

    var body: some View {
        Text("OS")
            .font(.system(size: size * 0.43, weight: .black, design: .rounded))
            .foregroundStyle(StudioTheme.inkOnCyan)
            .frame(width: size, height: size)
            .background(StudioTheme.brandGradient, in: RoundedRectangle(cornerRadius: size * 0.30, style: .continuous))
            .shadow(color: StudioTheme.cyan.opacity(0.24), radius: 8, y: 3)
            .accessibilityHidden(true)
    }
}

/// Subtle uppercase label used for Studio cards and status groups.
struct StudioSectionKicker: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased())
            .font(.caption2.weight(.bold))
            .tracking(0.8)
            .foregroundStyle(StudioTheme.muted)
    }
}

/// Compact bordered pill matching Studio's status, grade, and file-type badges.
struct StudioBadge: View {
    let text: String
    var color: Color = StudioTheme.cyan

    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold).monospaced())
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(color.opacity(0.36), lineWidth: 1))
    }
}

/// High-contrast cyan-to-sky button matching Studio's primary action buttons.
struct StudioPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(isEnabled ? StudioTheme.inkOnCyan : StudioTheme.muted)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background {
                if isEnabled {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(StudioTheme.brandGradient)
                        .opacity(configuration.isPressed ? 0.85 : 1.0)
                } else {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(StudioTheme.card2)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isEnabled ? StudioTheme.cyan.opacity(0.45) : StudioTheme.borderSubtle, lineWidth: 1)
            )
            .scaleEffect(configuration.isPressed ? 0.99 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

extension View {
    func studioCanvas() -> some View {
        background { StudioTheme.canvasBackground }
    }

    func studioListStyle() -> some View {
        scrollContentBackground(.hidden)
            .background { StudioTheme.canvasBackground }
            .listRowSeparatorTint(StudioTheme.borderSubtle)
            .toolbarBackground(StudioTheme.bg2.opacity(0.95), for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
    }

    func studioCardRow() -> some View {
        listRowBackground(StudioTheme.card)
    }
}
