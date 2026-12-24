//
//  VoiceSessionView.swift
//  Lorelei
//
//  Two rows under the menu bar. The upper one is about the session: whether
//  it hears you, and in which folder it would act. The lower one is about the
//  request of now, and is there only while it has something to say.
//

import SwiftUI

extension VoiceSession {
    /// What the lower row says.
    enum Reply: Equatable {
        case working(String)
        case done(String)
        case said(String, detail: String?)
        case question(String, detail: String?)
        case needsMicrophone(String)
        case overheard(String)
    }

    /// Never tells about the work: one can talk while it goes on. Nil for the
    /// blink in which the microphone starts.
    var status: String? {
        switch microphone {
        case .off: nil
        case .starting: isSlowToStart ? "Starting…" : nil
        case .listening: "Listening"
        case .muted: "Muted"
        case .paused: "Paused"
        }
    }

    /// Nil while the lower row says that Finder is missing.
    var place: String? { target ?? (message == nil ? "No Finder window" : nil) }

    var reply: Reply? {
        if let message {
            if isDone { return .done([message, detail?.lowercasedFirst].compactMap { $0 }.joined(separator: ", ")) }
            if message == Self.needsMicrophone { return .needsMicrophone(message) }
            return isAsking ? .question(message, detail: detail) : .said(message, detail: detail)
        }
        if let overheard { return .overheard(overheard) }
        guard isSlow else { return nil }
        switch work {
        case .none: return nil
        // Until it is understood there is nothing to tell but the words.
        case .understanding: return request.map { .working("'\($0)'") }
        case .changing(.view(let view)): return .working("Switching to \(view.label) view")
        case .changing(.sort(let sort)): return .working("Sorting by \(sort.label)")
        }
    }

    static func label(for step: FinderStep) -> String {
        switch step {
        case .view(let view): return "\(view.label) view".capitalizedFirst
        case .sort(let sort): return "Sorted by \(sort.label)"
        }
    }
}

private extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}

struct VoiceSessionView: View {
    static let width: CGFloat = 352
    static let rowHeight: CGFloat = 42
    static let gap: CGFloat = 8

    @ObservedObject var session: VoiceSession
    let openMicrophoneSettings: @MainActor @Sendable () -> Void

    @State private var draft = ""
    @State private var hovered: String?
    @FocusState private var isFieldFocused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var isStill

    var body: some View {
        let reply = session.reply
        VStack(spacing: Self.gap) {
            if session.isActive { upperRow.transition(.blurReplace) }
            if let reply { lowerRow(reply).transition(.blurReplace) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(motion, value: reply)
        .animation(motion, value: session.isActive)
        .animation(motion, value: session.isTyping)
        .onChange(of: session.isTyping) { _, isTyping in
            if !isTyping { draft = "" }
            isFieldFocused = isTyping
        }
    }

    private var motion: Animation { isStill ? .easeOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 1) }
    private var ink: Color { scheme == .dark ? .white : .black }

    // MARK: The session

    /// Nothing in it moves while a request is carried out.
    private var upperRow: some View {
        let shape = RoundedRectangle(cornerRadius: Self.rowHeight / 2, style: .continuous)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: { deferredAction { session.beginTyping() } }) { state }
                    .buttonStyle(.plain)
                    .help("Click to type")
                    .accessibilityHint("Type a request instead")
                controls
            }
            .padding(.leading, 11)
            .padding(.trailing, 7)
            .frame(height: Self.rowHeight)
            if session.isTyping { field.transition(.blurReplace) }
        }
        .frame(width: Self.width)
        .clipShape(shape)
        .glassEffect(.regular, in: shape)
    }

    private var state: some View {
        HStack(spacing: 8) {
            VoiceSessionWave(session: session).frame(width: 28, height: 28)
            Text(session.status ?? " ")
                .font(.system(size: 13, weight: .semibold))
                .contentTransition(.opacity)
                // The longest one. The folder beside it stays where it is.
                .frame(width: 62, alignment: .leading)
            HStack(spacing: 5) {
                if session.target != nil { Image(systemName: "folder").font(.system(size: 11)) }
                Text(session.place ?? "").font(.system(size: 12)).truncationMode(.middle)
            }
            .foregroundStyle(.primary.opacity(0.7))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .lineLimit(1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// Always there and always in the same places. An open microphone must
    /// never be hard to close.
    private var controls: some View {
        let isMuted = session.microphone == .muted
        return HStack(spacing: 2) {
            control(
                isMuted ? "Unmute" : "Mute", symbol: isMuted ? "mic.slash.fill" : "mic.fill",
                hint: isMuted ? "Turn the microphone on" : "Turn the microphone off", isOn: isMuted
            ) { session.toggleMute() }
            control(
                session.isTyping ? "Close the text field" : "Type", symbol: "keyboard",
                hint: session.isTyping ? "Close the text field (Esc)" : "Type a request", isOn: session.isTyping
            ) { if session.isTyping { session.endTyping() } else { session.beginTyping() } }
            control("Stop listening", symbol: "xmark", hint: "Stop listening (\(BuddyPushToTalkShortcut.currentShortcutOption.keySymbols))") { session.end() }
        }
    }

    /// A bare symbol. Its shape shows while it is on or under the pointer.
    private func control(
        _ name: String, symbol: String, hint: String, isOn: Bool = false, action: @escaping @MainActor @Sendable () -> Void
    ) -> some View {
        Button(action: { deferredAction { action() } }) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isOn ? (scheme == .dark ? .black : .white) : ink.opacity(0.8))
                .frame(width: 28, height: 28)
                .background(ink.opacity(isOn ? 0.85 : hovered == symbol ? 0.12 : 0), in: .circle)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? symbol : nil }
        .help(hint)
        .accessibilityLabel(name)
    }

    private var field: some View {
        let isEmpty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 8) {
            TextField("Type a request", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .lineLimit(1...4)
                .focused($isFieldFocused)
                .onSubmit { deferredAction { send() } }
                .onExitCommand { deferredAction { session.endTyping() } }
                .onAppear { isFieldFocused = true }
                .padding(.vertical, 4)
            Button(action: { deferredAction { send() } }) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(isEmpty ? ink.opacity(0.4) : .white)
                    .frame(width: 28, height: 28)
                    .background(isEmpty ? ink.opacity(0.1) : Color.accentColor, in: .circle)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isEmpty)
            .help("Send")
            .accessibilityLabel("Send")
        }
        .padding(.leading, 16)
        .padding(.trailing, 7)
        .padding(.top, 2)
        .padding(.bottom, 8)
    }

    private func send() {
        let words = draft
        draft = ""
        session.submit(words)
    }

    // MARK: The request

    /// Plain, so that it reads well over anything.
    private func lowerRow(_ reply: VoiceSession.Reply) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return HStack(spacing: 9) {
            switch reply {
            case .working(let text):
                ProgressView().controlSize(.small)
                Text(text).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Button(action: { deferredAction { session.stopWork() } }) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9))
                        .frame(width: 24, height: 24)
                        .background(ink.opacity(hovered == "stop" ? 0.18 : 0.09), in: .circle)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? "stop" : nil }
                .help("Stop this and keep listening (Esc twice)")
                .accessibilityLabel("Stop")
            case .done(let text):
                Text(text).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).accessibilityHidden(true)
            case .said(let text, let detail):
                VStack(spacing: 2) {
                    Text(text).font(.system(size: 13, weight: .medium))
                    heard(detail)
                }
            case .question(let text, let detail):
                VStack(spacing: 2) {
                    Text(text).font(.system(size: 15, weight: .semibold))
                    heard(detail)
                }
            case .overheard(let words):
                heard(words)
            case .needsMicrophone(let text):
                VStack(spacing: 8) {
                    Text(text).font(.system(size: 13, weight: .medium))
                    Button(action: { deferredAction { openMicrophoneSettings() } }) {
                        Text("Open System Settings…")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 12)
                            .frame(height: 26)
                            .background(ink.opacity(0.09), in: .capsule)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .multilineTextAlignment(.center)
        .padding(.leading, reply.isWork ? 12 : 16)
        .padding(.trailing, reply.isWork ? 6 : 16)
        .padding(.vertical, reply.isWork ? 6 : 9)
        .frame(minHeight: 36)
        .background((scheme == .dark ? Color(white: 0.17) : Color(white: 0.985)).opacity(0.96), in: shape)
        .overlay { shape.strokeBorder(ink.opacity(0.1), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.16), radius: 9, y: 3)
        .frame(maxWidth: Self.width)
    }

    /// The misheard word may be the one in the middle, so it is not cut.
    @ViewBuilder private func heard(_ words: String?) -> some View {
        if let words {
            Text(words).font(.system(size: 12)).foregroundStyle(.primary.opacity(0.68)).lineLimit(2)
        }
    }
}

private extension VoiceSession.Reply {
    var isWork: Bool { if case .working = self { true } else { false } }
}

/// Moves with any sound, so it shows that the microphone works. Whether a
/// sound was a voice is decided elsewhere. Dots mean that it does not hear.
private struct VoiceSessionWave: View {
    @ObservedObject var session: VoiceSession
    @Environment(\.accessibilityReduceMotion) private var isStill
    private static let quiet: [CGFloat] = [4, 8, 12, 7, 4]
    private static let loud: [CGFloat] = [13, 19, 22, 19, 13]

    var body: some View {
        let hears = session.microphone == .listening
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !hears)) { context in
            let loudness = min(CGFloat(session.level) * 6, 1).squareRoot()
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.3) {
                ForEach(Self.quiet.indices, id: \.self) { index in
                    // One level moves all bars, and each a little differently.
                    let sway = isStill ? 1 : 0.75 + 0.25 * sin(time * 9 + Double(index) * 1.9)
                    let height = Self.quiet[index] + (Self.loud[index] - Self.quiet[index]) * loudness * sway
                    Capsule()
                        .fill(Color.primary.opacity(hears ? 1 : 0.45))
                        .frame(width: 2.6, height: hears ? height : 2.6)
                }
            }
            .animation(.linear(duration: 0.05), value: loudness)
            .animation(.easeOut(duration: 0.2), value: hears)
        }
        .accessibilityHidden(true)
    }
}
