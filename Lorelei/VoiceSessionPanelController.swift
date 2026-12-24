//
//  VoiceSessionPanelController.swift
//  Lorelei
//
//  Keeps the voice session under the menu bar, over whatever app is in
//  front, and never makes Lorelei the app in front.
//

import AppKit
import Combine
import SwiftUI

/// Takes the keyboard only while the user types into it.
final class VoiceSessionPanel: NSPanel {
    var isTyping = false
    override var canBecomeKey: Bool { isTyping }
}

@MainActor
final class VoiceSessionPanelController {
    /// Room around the rows for their shadows.
    static let margin: CGFloat = 24
    private static let topGap: CGFloat = 8
    /// Up to four lines of text, and the padding around them.
    private static let fieldHeight: CGFloat = 96
    /// The tallest reply: a sentence and a button, or two lines of words.
    private static let replyHeight: CGFloat = 84
    private static let closingTime: TimeInterval = 0.35

    private let session: VoiceSession
    private let openMicrophoneSettings: @MainActor @Sendable () -> Void
    private var panel: VoiceSessionPanel?
    private weak var hostingView: NSView?
    private var screen: NSScreen?
    private var changes: AnyCancellable?
    private var screenChanges: AnyCancellable?
    private var fieldRequests: AnyCancellable?

    init(session: VoiceSession, openMicrophoneSettings: @escaping @MainActor @Sendable () -> Void) {
        self.session = session
        self.openMicrophoneSettings = openMicrophoneSettings
        // `objectWillChange` comes before the change, hence the main queue.
        changes = session.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.update() }
        screenChanges = NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.moveToScreenOfPointer() } }
        fieldRequests = session.fieldRequests.sink { [weak self] in self?.takeKeyboard() }
        // Made ahead, so that the first session appears like any other.
        panel = makePanel()
        session.hasKeyboard = { [weak self] in self?.panel?.isKeyWindow == true }
    }

    /// The rows are laid out from fixed heights, never measured from SwiftUI
    /// (docs/investigations/swiftui-window-sizing-crash.md). What they leave
    /// empty stays clear, so clicks there reach the app below.
    static func size(isActive: Bool, isTyping: Bool, hasReply: Bool) -> CGSize {
        var height = topGap + margin
        if isActive { height += VoiceSessionView.rowHeight }
        if isTyping { height += fieldHeight }
        if hasReply { height += replyHeight + (isActive ? VoiceSessionView.gap : 0) }
        return CGSize(width: VoiceSessionView.width + margin * 2, height: height)
    }

    /// Below the menu bar, or below the notch when the menu bar is hidden.
    static func frame(for size: CGSize, screen: CGRect, visible: CGRect, safeAreaTop: CGFloat) -> CGRect {
        let top = min(visible.maxY, screen.maxY - safeAreaTop)
        return CGRect(x: (screen.midX - size.width / 2).rounded(), y: top - size.height, width: size.width, height: size.height)
    }

    private var isShown: Bool { session.isActive || session.reply != nil }

    private func update() {
        guard isShown else { return close() }
        let panel = panel ?? makePanel()
        self.panel = panel
        if !panel.isVisible { screen = Self.screenOfPointer() }
        place(panel)
        if !panel.isVisible, !UnitTestHost.isActive { panel.orderFrontRegardless() }
        setTyping(session.isTyping, in: panel)
    }

    private var wantedSize: CGSize {
        Self.size(isActive: session.isActive, isTyping: session.isTyping, hasReply: session.reply != nil)
    }

    /// Grows at once and shrinks when the rows have gone.
    private func place(_ panel: NSPanel) {
        let size = wantedSize
        guard size.height < panel.frame.height, panel.isVisible else { return setFrame(of: panel, size: size) }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.closingTime) { [weak self] in
            guard let self, isShown else { return }
            setFrame(of: panel, size: wantedSize)
        }
    }

    private func setFrame(of panel: NSPanel, size: CGSize) {
        guard let screen = screen ?? NSScreen.main else { return }
        let frame = Self.frame(for: size, screen: screen.frame, visible: screen.visibleFrame, safeAreaTop: screen.safeAreaInsets.top)
        guard panel.frame != frame else { return }
        panel.setFrame(frame, display: true)
        hostingView?.frame = CGRect(x: 0, y: 0, width: frame.width, height: frame.height - Self.topGap)
    }

    private func close() {
        guard let panel, panel.isVisible else { return }
        setTyping(false, in: panel)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.closingTime) { [weak self] in
            guard let self, !isShown else { return }
            panel.orderOut(nil)
        }
    }

    /// The panel gets the keyboard without activating Lorelei. The app in
    /// front stays in front, because a request acts on its window.
    private func setTyping(_ isTyping: Bool, in panel: VoiceSessionPanel) {
        guard panel.isTyping != isTyping else { return }
        panel.isTyping = isTyping
        if isTyping {
            takeKeyboard()
        } else if panel.isKeyWindow {
            // A panel cannot hand the keyboard back. Leaving the screen does.
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
    }

    private func takeKeyboard() {
        if !UnitTestHost.isActive { panel?.makeKey() }
    }

    private func moveToScreenOfPointer() {
        guard let panel, isShown else { return }
        screen = Self.screenOfPointer()
        setFrame(of: panel, size: wantedSize)
    }

    private static func screenOfPointer() -> NSScreen? {
        NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
    }

    private func makePanel() -> VoiceSessionPanel {
        let size = wantedSize
        let panel = VoiceSessionPanel(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        // `ignoresMouseEvents` stays unset. Even setting it to false would
        // make the clear parts take clicks.

        let hostingView = NSHostingView(
            rootView: VoiceSessionView(session: session, openMicrophoneSettings: openMicrophoneSettings)
        )
        hostingView.sizingOptions = []
        let container = NSView(frame: CGRect(origin: .zero, size: size))
        hostingView.frame = CGRect(x: 0, y: 0, width: size.width, height: size.height - Self.topGap)
        container.addSubview(hostingView)
        panel.contentView = container
        self.hostingView = hostingView
        return panel
    }
}
