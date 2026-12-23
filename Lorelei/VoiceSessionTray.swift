//
//  VoiceSessionTray.swift
//  Lorelei
//
//  Hangs under the island while a voice session is on: whether it hears you,
//  what it is doing, and in which folder.
//

import SwiftUI

extension VoiceSession {
    /// It also shows why a session ended, for a moment.
    static func isShown(microphone: Microphone, message: String?) -> Bool {
        microphone != .off || message != nil
    }

    var title: String {
        if let message { return message }
        switch work {
        case .understanding: return "Working on it…"
        case .changing(let step): return Self.label(for: step)
        case .none: break
        }
        switch microphone {
        case .off: return "Not listening"
        case .starting: return "Starting…"
        case .listening: return "Listening"
        case .muted: return "Muted"
        }
    }

    var place: String { target ?? "No Finder window in front" }

    static func label(for step: FinderStep) -> String {
        switch step {
        case .view(let view): return "\(view.label) view".capitalizedFirst
        case .sort(let sort): return "Sorted by \(sort.label)"
        }
    }
}

struct VoiceSessionTray: View {
    static let size = CGSize(width: 340, height: 54)

    @ObservedObject var session: VoiceSession

    var body: some View {
        HStack(spacing: 11) {
            VoiceSessionWave(session: session)
                .frame(width: 26, height: 26)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(session.title).contentTransition(.opacity)
                    if session.isDone { Image(systemName: "checkmark") }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(DS.Colors.textPrimary)
                if let detail = session.detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(DS.Colors.textSecondary)
                        // The misheard word may be the one in the middle.
                        .lineLimit(2)
                } else if session.isActive {
                    Label(session.place, systemImage: session.target == nil ? "macwindow" : "folder")
                        .labelStyle(VoiceSessionPlaceStyle())
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .minimumScaleFactor(0.85)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            if session.isActive { controls }
        }
        .padding(.horizontal, 14)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(shape.fill(DS.Colors.islandSurface))
        .overlay(shape.stroke(DS.Colors.islandHairline, lineWidth: 0.8))
        .animation(.easeOut(duration: 0.12), value: session.title)
    }

    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            bottomLeadingRadius: IslandGeometry.trayCornerRadius,
            bottomTrailingRadius: IslandGeometry.trayCornerRadius,
            style: .continuous
        )
    }

    /// Always in the same places, so nothing moves under the pointer.
    private var controls: some View {
        HStack(spacing: 6) {
            control(
                "Stop", symbol: "stop.fill", hint: "Stop what it is doing and keep listening (Esc twice)"
            ) { session.stopWork() }
            control(
                isMuted ? "Unmute" : "Mute", symbol: isMuted ? "mic.slash.fill" : "mic.fill",
                hint: isMuted ? "Turn the microphone on" : "Turn the microphone off", isOn: isMuted,
                isEnabled: session.microphone != .starting
            ) { session.toggleMute() }
            control("Stop listening", symbol: "xmark", hint: "Stop listening (⌃⌥)") { session.end() }
        }
    }

    private var isMuted: Bool { session.microphone == .muted }

    private func control(
        _ name: String, symbol: String, hint: String, isOn: Bool = false, isEnabled: Bool = true,
        action: @escaping @MainActor @Sendable () -> Void
    ) -> some View {
        Button(action: { deferredAction { action() } }) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isOn ? DS.Colors.islandSurface : DS.Colors.textPrimary)
                .frame(width: 28, height: 28)
                .background(Circle().fill(isOn ? DS.Colors.textPrimary : Color.white.opacity(0.12)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.35)
        .pointerCursor(isEnabled: isEnabled)
        .help(hint)
        .accessibilityLabel(name)
    }
}

private struct VoiceSessionPlaceStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 9, weight: .medium))
            configuration.title.font(.system(size: 11))
        }
        .foregroundStyle(DS.Colors.textSecondary)
    }
}

/// Moves with any sound, so it shows that the microphone works. Whether a
/// sound was a voice is decided elsewhere.
private struct VoiceSessionWave: View {
    @ObservedObject var session: VoiceSession
    private static let heights: [CGFloat] = [0.45, 0.75, 1, 0.75, 0.45]

    var body: some View {
        let isListening = session.microphone == .listening
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !isListening)) { _ in
            let loudness = min(CGFloat(session.level) * 6, 1).squareRoot()
            HStack(spacing: 2.5) {
                ForEach(Self.heights.indices, id: \.self) { index in
                    Capsule()
                        .fill(DS.Colors.textPrimary.opacity(isListening ? 0.95 : 0.35))
                        .frame(width: 3, height: 3 + 19 * loudness * Self.heights[index])
                }
            }
            .animation(.linear(duration: 0.05), value: loudness)
        }
        .accessibilityHidden(true)
    }
}
