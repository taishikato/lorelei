//
//  LoreleiToolbarController.swift
//  Lorelei
//
//  Owns the island: what a run is doing, its approvals, and the conversation
//  panel. With none of them to show, it is off the screen.
//

import AppKit
import Combine
import SwiftUI

@MainActor
final class LoreleiToolbarExpansionState: ObservableObject {
    @Published var isExpanded = false
    /// The voice session has the same place on the screen.
    @Published var isVoiceSessionShown = false
    /// The island's true size for the current screen, published by the
    /// controller so the view never has to re-derive it from window bounds
    /// (the expanded window is wider than the island).
    @Published var islandSize: CGSize = .zero

    /// An approval expands the panel, so it is never held back.
    func showsIsland(during activity: IslandActivity) -> Bool {
        isExpanded || activity.isShown && !isVoiceSessionShown
    }
}

/// The toolbar's panel. Borderless non-activating panels refuse key status
/// outright, which is right for the island band but wrong for the expanded
/// panel's text fields - so key eligibility is a flag the controller opens
/// only while the panel is expanded.
final class LoreleiToolbarPanel: NSPanel {
    var keyFocusAllowed = false

    override var canBecomeKey: Bool {
        keyFocusAllowed
    }
}

@MainActor
final class LoreleiToolbarController {
    private enum Metrics {
        static let topInset: CGFloat = 8
    }

    private let companionManager: CompanionManager
    private let expansionState = LoreleiToolbarExpansionState()
    private var runStatusCancellable: AnyCancellable?
    private var approvalCancellable: AnyCancellable?
    private var voiceSessionCancellable: AnyCancellable?
    /// The app that was frontmost when the panel took focus. Desktop actions
    /// resolve their target from the frontmost app, so typing must not leave
    /// Lorelei itself sitting there.
    private var applicationBeforeTextEditing: NSRunningApplication?
    private var autoExpansionTracker = PanelAutoExpansionTracker()
    private var panel: LoreleiToolbarPanel?
    private weak var islandHostingView: IslandClickRegionHostingView<LoreleiToolbarView>?
    var onOpenSettings: (() -> Void)?

    init(companionManager: CompanionManager) {
        self.companionManager = companionManager
        runStatusCancellable = companionManager.$runStatus
            .receive(on: DispatchQueue.main)
            .sink { [weak self] runStatus in
                guard let self else { return }
                self.islandHostingView?.trayVisible = IslandActivity.activity(for: runStatus).isShown
                self.updateVisibility()
                if case .listening = runStatus {
                    // Push-to-talk wins over a half-typed message: the field
                    // must not keep swallowing keystrokes while Lorelei listens.
                    self.endTextEditing()
                }
                if self.autoExpansionTracker.shouldExpand(
                    for: runStatus,
                    isAssistantTurnActive: self.companionManager.isAssistantTurnActive,
                    turnToken: self.companionManager.currentTurnToken
                ) {
                    self.setExpanded(true)
                } else if let panel = self.panel, !self.expansionState.isExpanded {
                    // The collapsed window only spans the island band while no
                    // tray is showing (clicks below must reach other apps);
                    // grow it for the tray, shrink it back after.
                    self.positionPanel(panel)
                }
            }

        // The panel is taller while an approval is pending, so the window has
        // to follow the approval in BOTH directions - the run status sink only
        // repositions while collapsed.
        approvalCancellable = companionManager.$pendingApprovalTitle
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.expansionState.isExpanded, let panel = self.panel else { return }
                self.positionPanel(panel)
            }

        if let session = companionManager.voiceSession {
            voiceSessionCancellable = session.$microphone.combineLatest(session.$message)
                .map { microphone, message in microphone != .off || message != nil }
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak session] isShown in
                    guard let self, let session else { return }
                    expansionState.isVoiceSessionShown = isShown
                    if isShown, companionManager.pendingApprovalTitle != nil {
                        session.end()
                        setExpanded(true)
                    } else if isShown {
                        setExpanded(false)
                    }
                    updateVisibility()
                }
        }
    }

    func show() {
        panel = panel ?? makePanel()
        updateVisibility()
    }

    private var isShown: Bool {
        expansionState.showsIsland(during: IslandActivity.activity(for: companionManager.runStatus))
    }

    private func updateVisibility() {
        guard let panel else { return }
        if isShown {
            guard !panel.isVisible else { return }
            positionPanel(panel)
            panel.orderFrontRegardless()
        } else if panel.isVisible {
            // Once it has faded.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, !self.isShown else { return }
                panel.orderOut(nil)
            }
        }
    }

    var isExpanded: Bool {
        expansionState.isExpanded
    }

    func setExpanded(_ expanded: Bool) {
        islandHostingView?.clickRegionEnabled = !expanded
        guard expansionState.isExpanded != expanded else { return }
        if expanded {
            // Grow the window first - it is transparent, so the resize is
            // invisible - then let SwiftUI slide the panel out from under
            // the island. The window frame itself never animates.
            expansionState.isExpanded = true
            panel?.keyFocusAllowed = true
            if let panel { positionPanel(panel) }
            updateVisibility()
            // Neither may cover the other.
            companionManager.voiceSession?.end()
            LoreleiAnalytics.capture(.toolbarExpanded)
        } else {
            expansionState.isExpanded = false
            endTextEditing()
            panel?.keyFocusAllowed = false
            updateVisibility()
            // Let the retract transition play inside the still-tall window,
            // then shrink the window back to the island band.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, !self.expansionState.isExpanded, let panel = self.panel else { return }
                self.positionPanel(panel)
            }
        }
    }

    /// Takes keyboard focus for the panel's text fields. The app is an
    /// accessory (`LSUIElement`), so it must activate before its key window
    /// receives keystrokes.
    func beginTextEditing() {
        guard let panel, expansionState.isExpanded else { return }
        if !panel.isKeyWindow {
            let frontmost = NSWorkspace.shared.frontmostApplication
            if frontmost?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                applicationBeforeTextEditing = frontmost
            }
        }
        panel.keyFocusAllowed = true
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKey()
    }

    /// Hands the keyboard back to the app the user came from.
    ///
    /// `resignKey()` is a notification hook, not a way to give up key status.
    /// Dropping the first responder and re-activating the remembered app is
    /// what actually returns focus - and it returns it to the right place,
    /// which matters because the next desktop action resolves its target from
    /// whatever is frontmost.
    func endTextEditing() {
        defer { applicationBeforeTextEditing = nil }
        guard let panel, panel.isKeyWindow else { return }
        panel.makeFirstResponder(nil)
        if let previous = applicationBeforeTextEditing, !previous.isTerminated {
            previous.activate()
        } else {
            NSApp.deactivate()
        }
    }

    /// Top-centered collapsed island window, flush with the screen's top edge.
    static func collapsedIslandFrame(screenFrame: CGRect, windowSize: CGSize) -> CGRect {
        CGRect(
            x: screenFrame.midX - (windowSize.width / 2),
            y: screenFrame.maxY - windowSize.height,
            width: windowSize.width,
            height: windowSize.height
        )
    }

    static func collapsedWindowSize(
        screenFrame: CGRect,
        safeAreaTop: CGFloat,
        auxiliaryTopLeftWidth: CGFloat?,
        auxiliaryTopRightWidth: CGFloat?
    ) -> CGSize {
        let notchWidth = IslandGeometry.notchWidth(
            screenFrame: screenFrame,
            auxiliaryTopLeftWidth: auxiliaryTopLeftWidth,
            auxiliaryTopRightWidth: auxiliaryTopRightWidth
        )
        let islandSize = IslandGeometry.islandSize(
            notchWidth: notchWidth,
            safeAreaTop: safeAreaTop
        )
        return IslandGeometry.windowSize(islandSize: islandSize)
    }

    /// How a run status should affect the panel.
    ///
    /// A command turn opens the panel so its answer is readable, but only
    /// once: `.working` re-emits on every tool change, and a user who
    /// collapsed the panel mid-run should not have to fight each update. An
    /// approval blocks the run, so it always wins. System dictation reports
    /// `.working` too while it finalizes text into another app, and must never
    /// cover that app's text field.
    enum PanelAutoExpansion {
        case none
        case oncePerTurn
        case always
    }

    static func autoExpansion(
        for runStatus: LoreleiRunStatus,
        isAssistantTurnActive: Bool
    ) -> PanelAutoExpansion {
        switch runStatus {
        case .needsApproval:
            return .always
        case .working:
            return isAssistantTurnActive ? .oncePerTurn : .none
        case .idle, .listening, .transcribing, .finished:
            return .none
        }
    }

    /// Remembers which turn has already opened the panel.
    ///
    /// Keyed on the turn's identity, not on the run status. Neither of the
    /// obvious alternatives survives contact: a voice steer runs inside the
    /// turn and passes through `.listening` and `.transcribing`, so resetting
    /// on a non-expanding status reopened a panel the user had collapsed;
    /// and a turn started before the previous one's status reached `.idle`
    /// never showed a gap to reset on, so it silently failed to open.
    struct PanelAutoExpansionTracker {
        private var expandedForTurn: UUID?

        mutating func shouldExpand(
            for runStatus: LoreleiRunStatus,
            isAssistantTurnActive: Bool,
            turnToken: UUID?
        ) -> Bool {
            switch LoreleiToolbarController.autoExpansion(
                for: runStatus,
                isAssistantTurnActive: isAssistantTurnActive
            ) {
            case .none:
                return false
            case .always:
                expandedForTurn = turnToken
                return true
            case .oncePerTurn:
                guard expandedForTurn != turnToken else { return false }
                expandedForTurn = turnToken
                return true
            }
        }
    }

    private func makePanel() -> LoreleiToolbarPanel {
        let screen = screenContainingMouse()
        let size = currentSize(for: screen)
        let frame = Self.collapsedIslandFrame(
            screenFrame: screen.frame,
            windowSize: size
        )
        let panel = LoreleiToolbarPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.ignoresMouseEvents = false
        // Only a view that actually needs key status (a text field) should
        // pull focus away from whatever app the user is working in.
        panel.becomesKeyOnlyIfNeeded = true

        let rootView = LoreleiToolbarView(
            companionManager: companionManager,
            expansionState: expansionState,
            toggleExpansion: { [weak self] in
                guard let self else { return }
                setExpanded(!isExpanded)
            },
            openSettings: { [weak self] in
                self?.onOpenSettings?()
            },
            beginTextEditing: { [weak self] in
                self?.beginTextEditing()
            },
            endTextEditing: { [weak self] in
                self?.endTextEditing()
            }
        )
        let hostingView = IslandClickRegionHostingView(rootView: rootView)
        // Manual window sizing: the hosting view must never drive the window
        // (docs/investigations/swiftui-window-sizing-crash.md).
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.clickRegionEnabled = !expansionState.isExpanded
        hostingView.trayVisible = IslandActivity.activity(for: companionManager.runStatus).isShown

        // The hosting view is NOT the contentView: AppKit force-resizes the
        // contentView with the window, and the collapsed window is shorter
        // than the SwiftUI layout (island band only while no tray shows, so
        // clicks under the island reach other apps). A passthrough container
        // holds the full-size hosting view top-aligned; the window edge clips
        // the rest.
        let container = PassthroughContainerView(frame: NSRect(origin: .zero, size: size))
        container.addSubview(hostingView)
        panel.contentView = container
        islandHostingView = hostingView
        panel.setContentSize(size)

        return panel
    }

    private func currentSize(for screen: NSScreen) -> CGSize {
        if expansionState.isExpanded {
            let island = islandSizeForScreen(screen)
            return CGSize(
                width: IslandGeometry.expandedPanelSize.width,
                height: island.height + IslandGeometry.expandedPanelHeight(
                    hasPendingApproval: companionManager.pendingApprovalTitle != nil
                )
            )
        }
        return Self.collapsedWindowSize(
            screenFrame: screen.frame,
            safeAreaTop: screen.safeAreaInsets.top,
            auxiliaryTopLeftWidth: Self.auxiliaryWidth(screen.auxiliaryTopLeftArea),
            auxiliaryTopRightWidth: Self.auxiliaryWidth(screen.auxiliaryTopRightArea)
        )
    }

    private func islandSizeForScreen(_ screen: NSScreen) -> CGSize {
        IslandGeometry.islandSize(
            notchWidth: IslandGeometry.notchWidth(
                screenFrame: screen.frame,
                auxiliaryTopLeftWidth: Self.auxiliaryWidth(screen.auxiliaryTopLeftArea),
                auxiliaryTopRightWidth: Self.auxiliaryWidth(screen.auxiliaryTopRightArea)
            ),
            safeAreaTop: screen.safeAreaInsets.top
        )
    }

    private static func auxiliaryWidth(_ area: NSRect?) -> CGFloat? {
        guard let area, area.width > 0 else { return nil }
        return area.width
    }

    private func positionPanel(_ panel: LoreleiToolbarPanel, animated: Bool = false) {
        let screen = screenContainingMouse()
        let size = currentSize(for: screen)

        let island = islandSizeForScreen(screen)
        if expansionState.islandSize != island {
            expansionState.islandSize = island
        }

        let frame: CGRect
        if expansionState.isExpanded {
            // Same top-flush centered placement as collapsed: the expanded
            // panel hangs from the island, it does not float below it.
            frame = Self.collapsedIslandFrame(
                screenFrame: screen.frame,
                windowSize: size
            )
        } else {
            let trayVisible = IslandActivity.activity(for: companionManager.runStatus).isShown
            islandHostingView?.trayVisible = trayVisible
            let windowHeight = trayVisible
                ? size.height
                : max(size.height - IslandGeometry.trayHeight, 1)
            frame = Self.collapsedIslandFrame(
                screenFrame: screen.frame,
                windowSize: CGSize(width: size.width, height: windowHeight)
            )
        }

        // Island shadow lives on the SwiftUI shape; a window shadow would
        // outline the notch-matching region and break the merge illusion.
        panel.hasShadow = false

        panel.setFrame(frame, display: true, animate: false)
        // Full SwiftUI layout size, top-aligned inside the (possibly shorter)
        // window; AppKit clips whatever extends past the window's bottom.
        islandHostingView?.frame = NSRect(
            x: 0,
            y: frame.height - size.height,
            width: size.width,
            height: size.height
        )
    }

    private func screenContainingMouse() -> NSScreen {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { screen in
            NSMouseInRect(mouseLocation, screen.frame, false)
        } ?? NSScreen.main ?? NSScreen.screens.first!
    }
}


/// Hosting view that refuses clicks outside the island's visual region at the
/// AppKit level: SwiftUI contentShape alone still let the transparent part of
/// the fixed-size panel swallow clicks meant for windows underneath (owner
/// report: clicks below the island opened the panel). While collapsed, only
/// the top island band and - when a tray is
/// showing - the tray strip below it are hittable; everything else passes
/// through to the desktop.
final class IslandClickRegionHostingView<Content: View>: NSHostingView<Content> {
    var clickRegionEnabled = false
    var trayVisible = false
    private let traySize = CGSize(width: IslandGeometry.trayWidth, height: IslandGeometry.trayHeight)

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard clickRegionEnabled else {
            return super.hitTest(point)
        }
        let local = convert(point, from: superview)
        let yFromTop = isFlipped ? local.y : bounds.height - local.y
        let islandHeight = max(bounds.height - traySize.height, 1)

        if yFromTop <= islandHeight {
            return super.hitTest(point)
        }
        if trayVisible,
           yFromTop <= islandHeight + traySize.height,
           abs(local.x - bounds.midX) <= traySize.width / 2 {
            return super.hitTest(point)
        }
        return nil
    }
}


/// Container that never swallows clicks itself: only results from subviews
/// (the island hosting view with its own hit gating) are returned.
final class PassthroughContainerView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let result = super.hitTest(point)
        return result === self ? nil : result
    }
}
