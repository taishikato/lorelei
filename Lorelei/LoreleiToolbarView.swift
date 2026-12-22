//
//  LoreleiToolbarView.swift
//  Lorelei
//
//  SwiftUI content for the floating island toolbar.
//

import SwiftUI

/// Which of the panel's text fields currently holds focus. The panel takes
/// keyboard focus away from the user's frontmost app, so exactly one field may
/// be active at a time and `nil` must give focus straight back.
enum PanelField: Hashable {
    case composer
    case editor(UUID)
}

struct LoreleiToolbarView: View {
    @ObservedObject var companionManager: CompanionManager
    @ObservedObject var expansionState: LoreleiToolbarExpansionState
    let toggleExpansion: @MainActor @Sendable () -> Void
    let openSettings: @MainActor @Sendable () -> Void
    let beginTextEditing: @MainActor @Sendable () -> Void
    let endTextEditing: @MainActor @Sendable () -> Void

    @State private var isHeadHovered = false
    @State private var headSide: IslandSide = .left
    @State private var sideScheduler = IslandSideScheduler()
    @State private var composerText = ""
    @State private var editingEntryID: UUID?
    @State private var editingText = ""
    // Only the latest user bubble shows the edit affordance, so one hover
    // flag is enough.
    @State private var isEditHovered = false
    @FocusState private var focusedField: PanelField?

    private var activity: IslandActivity {
        IslandActivity.activity(
            for: companionManager.runStatus,
            pendingApprovalTitle: companionManager.pendingApprovalTitle
        )
    }

    var body: some View {
        islandView
    }

    static func statusLabel(for runStatus: LoreleiRunStatus) -> String {
        switch runStatus {
        case .idle:
            "Ready"
        case .listening:
            "Listening…"
        case .transcribing:
            "Transcribing…"
        case .working(let activity):
            activity
        case .needsApproval:
            "Needs approval"
        case .finished(let success):
            success ? "Done" : "Failed"
        }
    }

    /// The island is permanent; everything else slides out from under it -
    /// the side-peeking head while idle, the activity tray while active, and
    /// the conversation panel while expanded. One grammar, one clip, and the
    /// window itself never animates (it is transparent - AppKit frame
    /// animation plus SwiftUI transitions double-animating was the visibly
    /// broken expansion).
    private var islandView: some View {
        GeometryReader { proxy in
            let flank = IslandGeometry.headRestProtrusion + IslandGeometry.headHoverExtra
            let publishedIsland = expansionState.islandSize
            let islandWidth = publishedIsland.width > 0
                ? min(publishedIsland.width, proxy.size.width)
                : max(proxy.size.width - (flank * 2), 1)
            let islandHeight = publishedIsland.height > 0
                ? publishedIsland.height
                : max(proxy.size.height - IslandGeometry.trayHeight, 1)

            VStack(spacing: 0) {
                Button(action: { deferredAction { toggleExpansion() } }) {
                    islandBody(width: islandWidth, height: islandHeight)
                        .overlay(alignment: headSide == .left ? .bottomLeading : .bottomTrailing) {
                            if showsIdleHead {
                                islandHead(height: islandHeight)
                                    .offset(x: headProtrusionOffset, y: 0)
                                    .animation(.snappy(duration: 0.2), value: headSide)
                                    .animation(.snappy(duration: 0.18), value: isHeadHovered)
                            }
                        }
                        .frame(width: islandWidth, height: islandHeight)
                        .frame(maxWidth: .infinity)
                        .contentShape(IslandHitShape(
                            islandWidth: islandWidth,
                            showsHead: showsIdleHead,
                            headSide: headSide
                        ))
                }
                .buttonStyle(.plain)
                .help(Self.statusLabel(for: companionManager.runStatus))
                .accessibilityLabel(Self.statusLabel(for: companionManager.runStatus))
                .pointerCursor()
                .onHover { hovering in
                    isHeadHovered = hovering
                }

                ZStack(alignment: .top) {
                    if expansionState.isExpanded {
                        expandedPanel
                            .frame(
                                width: IslandGeometry.expandedPanelSize.width,
                                height: IslandGeometry.expandedPanelHeight(
                                    hasPendingApproval: companionManager.pendingApprovalTitle != nil
                                )
                            )
                            // Retract by CONVERGING into the island: scale
                            // toward the top-center anchor (where the island
                            // sits) rather than translating up, which read as
                            // fading away instead of being swallowed.
                            .transition(.asymmetric(
                                insertion: .move(edge: .top).combined(with: .opacity),
                                removal: .scale(scale: 0.02, anchor: .top)
                                    .combined(with: .opacity)
                            ))
                    } else if expansionState.showsVoiceSession, let session = companionManager.voiceSession {
                        VoiceSessionTray(session: session)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    } else if activity.showsTray {
                        // The tray is a button too: tapping the activity
                        // readout opens the panel (owner report: the tray
                        // face was dead after the tray moved out of the
                        // island button).
                        Button(action: { deferredAction { toggleExpansion() } }) {
                            islandTray
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .pointerCursor()
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .frame(height: max(proxy.size.height - islandHeight, 0), alignment: .top)
                .clipped()
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        .animation(.snappy(duration: 0.25), value: expansionState.isExpanded)
        .animation(.snappy(duration: 0.22), value: activity)
        .animation(.snappy(duration: 0.22), value: expansionState.showsVoiceSession)
        .onChange(of: companionManager.runStatus) { oldStatus, newStatus in
            let wasIdle = IslandActivity.activity(for: oldStatus) == .idlePeek
            let isIdle = IslandActivity.activity(for: newStatus) == .idlePeek
            guard isIdle, !wasIdle else { return }
            var scheduler = sideScheduler
            headSide = scheduler.sideAfterReturnToIdle(current: headSide)
            sideScheduler = scheduler
        }
        .onChange(of: companionManager.runStatus) { _, newStatus in
            // Speaking always wins over a half-typed message.
            if case .listening = newStatus {
                releaseTextEditing()
            }
        }
        .onChange(of: expansionState.isExpanded) { _, isExpanded in
            if !isExpanded {
                releaseTextEditing()
            }
        }
        .onChange(of: companionManager.editableUserEntryID) { _, newID in
            // The edited entry can be replaced or cleared out from under the
            // editor (resend, New Session, the 200-entry cap).
            if let editingEntryID, editingEntryID != newID {
                releaseTextEditing()
            }
        }
        .onChange(of: companionManager.isAssistantTurnActive) { _, isActive in
            // A turn starting takes the inline editor with it: mid-run the
            // same keystrokes would land as a steer, not as a correction.
            if isActive, editingEntryID != nil {
                releaseTextEditing()
            }
        }
        .task(id: activity == .idlePeek) {
            guard activity == .idlePeek else { return }
            while !Task.isCancelled {
                var scheduler = sideScheduler
                let delay = scheduler.nextSwitchDelay()
                sideScheduler = scheduler
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                guard IslandActivity.activity(for: companionManager.runStatus) == .idlePeek else {
                    continue
                }
                withAnimation(.snappy(duration: 0.22)) {
                    headSide = headSide == .left ? .right : .left
                }
            }
        }
    }

    private var showsIdleHead: Bool {
        !expansionState.isExpanded && !expansionState.showsVoiceSession && activity.showsHead
    }

    private func islandBody(width: CGFloat, height: CGFloat) -> some View {
        // The bottom corner goes SQUARE on the side the head is peeking
        // from: the head continues the island's bottom line past the edge,
        // and a rounded corner there lifts away from that line, exposing a
        // wallpaper wedge under the curve (owner-observed gap).
        let headOut = showsIdleHead
        return UnevenRoundedRectangle(
            bottomLeadingRadius: headOut && headSide == .left
                ? 0 : IslandGeometry.islandBottomRadius,
            bottomTrailingRadius: headOut && headSide == .right
                ? 0 : IslandGeometry.islandBottomRadius,
            style: .continuous
        )
        .fill(DS.Colors.islandSurface)
        .frame(width: width, height: height)
        .shadow(color: .black.opacity(0.35), radius: 10, x: 0, y: 4)
    }

    /// Rounded only on the side facing AWAY from the island: the junction
    /// side stays square so the head's bottom edge continues the island's
    /// bottom line with no wedge of wallpaper at the seam (owner feedback).
    private var headShape: UnevenRoundedRectangle {
        switch headSide {
        case .left:
            UnevenRoundedRectangle(
                topLeadingRadius: 10.5,
                bottomLeadingRadius: 12,
                bottomTrailingRadius: 0,
                topTrailingRadius: 0,
                style: .continuous
            )
        case .right:
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 12,
                topTrailingRadius: 10.5,
                style: .continuous
            )
        }
    }

    private func islandHead(height: CGFloat) -> some View {
        ZStack {
            // Seamless with the island: identical fill, no hairline, no
            // gradient - the head must read as the same black object
            // (owner direction), with its bottom edge flush with the island's.
            headShape
                .fill(DS.Colors.islandSurface)

            // Dedicated tiny face: the toolbar faceView has its own layout
            // size and overflowed the head capsule. Fixed geometry only.
            islandHeadFace
                // Keep the face on the protruding side so the island's edge
                // never clips an eye.
                .offset(x: headSide == .left ? -4 : 4)
        }
        .frame(width: IslandGeometry.headSize.width, height: height)
        .clipShape(headShape)
        .shadow(color: .black.opacity(0.22), radius: 4, x: 0, y: 2)
    }

    private var islandHeadFace: some View {
        let expression = LoreleiFaceExpression.expression(for: companionManager.runStatus)
        return VStack(spacing: 2.5) {
            HStack(spacing: 7) {
                Circle().fill(.white).frame(width: 4.5, height: 4.5)
                Circle().fill(.white).frame(width: 4.5, height: 4.5)
            }
            .modifier(IslandBlink())

            switch expression {
            case .happy:
                RoundedRectangle(cornerRadius: 2)
                    .stroke(.white.opacity(0.85), lineWidth: 1.4)
                    .frame(width: 9, height: 4)
                    .mask(Rectangle().frame(height: 3).offset(y: 1.5))
            case .sad:
                RoundedRectangle(cornerRadius: 2)
                    .stroke(.white.opacity(0.85), lineWidth: 1.4)
                    .frame(width: 9, height: 4)
                    .mask(Rectangle().frame(height: 3).offset(y: -1.5))
            default:
                Capsule().fill(.white.opacity(0.8))
                    .frame(width: 8, height: 1.6)
            }
        }
    }

    /// Horizontal shift from the island's edge alignment: the head is
    /// edge-anchored (bottomLeading/bottomTrailing), so a positive protrusion
    /// slides it outward past the flank while the rest stays hidden behind
    /// the island body.
    private var headProtrusionOffset: CGFloat {
        let protrusion = IslandGeometry.headRestProtrusion
            + (isHeadHovered ? IslandGeometry.headHoverExtra : 0)
        switch headSide {
        case .left:
            return -protrusion
        case .right:
            return protrusion
        }
    }

    private var islandTray: some View {
        ZStack {
            UnevenRoundedRectangle(
                bottomLeadingRadius: IslandGeometry.trayCornerRadius,
                bottomTrailingRadius: IslandGeometry.trayCornerRadius,
                style: .continuous
            )
            .fill(
                LinearGradient(
                    colors: [DS.Colors.islandRaised, DS.Colors.islandSurface],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            UnevenRoundedRectangle(
                bottomLeadingRadius: IslandGeometry.trayCornerRadius,
                bottomTrailingRadius: IslandGeometry.trayCornerRadius,
                style: .continuous
            )
            .stroke(DS.Colors.islandHairline, lineWidth: 0.8)

            trayContent
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .frame(width: IslandGeometry.trayWidth, height: IslandGeometry.trayHeight)
        .shadow(color: .black.opacity(0.3), radius: 8, x: 0, y: 3)
    }

    @ViewBuilder
    private var trayContent: some View {
        switch activity {
        case .listening:
            IslandListeningBarsView(audioPowerLevel: companionManager.currentAudioPowerLevel)
        case .transcribing:
            IslandListeningBarsView(audioPowerLevel: 0.08, calmShimmer: true)
        case .working:
            IslandScanningEyesView()
        case .needsApproval:
            IslandScanningEyesView()
                .opacity(0.55)
                .modifier(IslandApprovalPulseModifier())
        case .idlePeek, .finished:
            EmptyView()
        }
    }

    private var expandedPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                expandedHeader
                AgentProjectContextRow(companionManager: companionManager)
            }
            conversationArea

            if companionManager.pendingApprovalTitle != nil {
                approvalBlock
            }

            composerRow
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            UnevenRoundedRectangle(
                bottomLeadingRadius: IslandGeometry.trayCornerRadius,
                bottomTrailingRadius: IslandGeometry.trayCornerRadius,
                style: .continuous
            )
            .fill(DS.Colors.islandSurface)
        )
    }

    private var expandedHeader: some View {
        HStack(spacing: 9) {
            faceView
                .scaleEffect(0.92)
                .frame(width: 50, height: 26)
            Text(Self.statusLabel(for: companionManager.runStatus))
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(DS.Colors.textSecondary)

            Spacer()

            Button(action: { deferredAction { companionManager.startNewChatSession() } }) {
                Text(AgentProjectPresentation.newSessionLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DS.Colors.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(DS.Colors.islandRaised)
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .help("Start a fresh session")
            .accessibilityLabel("New session")

            Button(action: { deferredAction { openSettings() } }) {
                Image(systemName: "gearshape")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DS.Colors.textSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .help("Settings")
            .accessibilityLabel("Settings")

            Button(action: { deferredAction { toggleExpansion() } }) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DS.Colors.textSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .help("Collapse")
            .accessibilityLabel("Collapse")
        }
    }

    private var faceView: some View {
        LoreleiFaceView(
            expression: LoreleiFaceExpression.expression(for: companionManager.runStatus),
            audioLevel: companionManager.currentAudioPowerLevel
        )
    }

    /// The exchange the panel shows: everything from the most recent user
    /// message onward.
    ///
    /// One combo at a time keeps the current answer in view instead of letting
    /// a long session push it off the top, and the full transcript is still in
    /// the History window. With no user message at all there is nothing to
    /// anchor on, so the log passes through unchanged.
    static func latestExchange(in log: [ConversationEntry]) -> [ConversationEntry] {
        guard let latestUserIndex = log.lastIndex(where: { $0.role == .user }) else {
            return log
        }
        return Array(log[latestUserIndex...])
    }

    private var conversationArea: some View {
        ScrollViewReader { proxy in
            Group {
                if companionManager.conversationLog.isEmpty {
                    conversationEmptyState
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(Self.latestExchange(in: companionManager.conversationLog)) { entry in
                                conversationRow(entry)
                                    .id(entry.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 8)
                    }
                    .scrollIndicators(.never)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: companionManager.conversationLog) { _, log in
                guard let lastID = log.last?.id else { return }
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo(lastID, anchor: .bottom)
                }
            }
        }
    }

    private var conversationEmptyState: some View {
        VStack(spacing: 16) {
            if companionManager.allPermissionsGranted {
                emptyStateGuidance
            } else {
                emptyStateGuidance
                    .opacity(0.35)

                permissionNotice
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24)
    }

    private var emptyStateGuidance: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(DS.Colors.textSecondary)

            Text("Speak or type to get started.")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(DS.Colors.textPrimary)

            Text("Speak or type while Lorelei is working to steer the task.")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(DS.Colors.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var permissionNotice: some View {
        VStack(spacing: 10) {
            // firstTextBaseline keeps the icon on the first line when the
            // permission list wraps; a centered HStack floats it mid-block.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)

                Text("Lorelei needs permissions before it can listen: \(companionManager.missingPermissionNames.joined(separator: ", "))")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DS.Colors.textPrimary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .center)

            Button(action: { deferredAction { openSettings() } }) {
                Text("Open Settings")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DS.Colors.textPrimary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(DS.Colors.islandRaised)
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .help("Open Settings")
            .accessibilityLabel("Open Settings")
        }
    }

    @ViewBuilder
    private func conversationRow(_ entry: ConversationEntry) -> some View {
        switch entry.role {
        case .user:
            userBubble(entry)
        case .assistant:
            Text(entry.text)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(DS.Colors.textPrimary)
                .lineLimit(nil)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        }
    }

    /// A steered utterance is logged with a leading arrow marker; the bubble
    /// shows it as a glyph so the text itself stays clean and selectable.
    private static let steerMarker = "↪ "

    /// Shared height for a user bubble's first line and its edit button, so
    /// neither one drives the bubble taller than the other.
    private static let bubbleControlSize: CGFloat = 22

    /// Shared height for the composer's field and its trailing send/stop
    /// button, so the row never changes height as that button appears.
    private static let composerControlSize: CGFloat = 20

    private func userBubble(_ entry: ConversationEntry) -> some View {
        let isSteer = entry.text.hasPrefix(Self.steerMarker)
        let body = isSteer
            ? String(entry.text.dropFirst(Self.steerMarker.count))
            : entry.text
        let isEditing = editingEntryID == entry.id
        // Only the latest user message is editable, and only between turns:
        // resending an older turn would imply a rewind the Codex session
        // cannot perform, and mid-run a correction can only land as a steer,
        // which is what the composer is for.
        let isEditable = companionManager.editableUserEntryID == entry.id
            && !companionManager.isAssistantTurnActive

        return HStack(alignment: .top, spacing: 8) {
            if isSteer {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DS.Colors.textTertiary)
                    .padding(.top, 2)
            }

            if isEditing {
                TextField("", text: $editingText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(DS.Colors.textPrimary)
                    .lineLimit(1...6)
                    .focused($focusedField, equals: .editor(entry.id))
                    .onSubmit { deferredAction { submitEdit() } }
                    .onExitCommand { deferredAction { cancelEdit() } }
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(body)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(DS.Colors.textPrimary)
                    .lineLimit(nil)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    // Match the edit button's height so a one-line message
                    // centres against it instead of riding above it, while a
                    // taller message still keeps the button on its first line.
                    .frame(maxWidth: .infinity, minHeight: Self.bubbleControlSize, alignment: .leading)
            }

            if isEditable {
                Button(action: {
                    deferredAction {
                        if isEditing {
                            cancelEdit()
                        } else {
                            beginEdit(entry: entry, body: body)
                        }
                    }
                }) {
                    Group {
                        if isEditing {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .semibold))
                        } else {
                            // Lucide 'pencil' (ISC license), bundled as a
                            // template asset: the outlined pen SF Symbols
                            // does not have.
                            Image("EditPen")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 14, height: 14)
                        }
                    }
                    .foregroundStyle(isEditHovered ? DS.Colors.textPrimary : DS.Colors.textSecondary)
                    .frame(width: Self.bubbleControlSize, height: Self.bubbleControlSize)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(.white.opacity(isEditHovered ? 0.16 : 0.07))
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .onHover { hovering in
                    isEditHovered = hovering
                }
                .help(isEditing ? "Cancel editing" : "Edit and resend")
                .accessibilityLabel(isEditing ? "Cancel editing" : "Edit and resend")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(DS.Colors.islandUserBubble)
        )
    }

    /// Drops panel focus and hands the keyboard back. Every path that closes a
    /// field goes through here - clearing `focusedField` alone leaves Lorelei
    /// frontmost, eating keystrokes meant for the app behind it.
    private func releaseTextEditing() {
        focusedField = nil
        editingEntryID = nil
        editingText = ""
        endTextEditing()
    }

    private func beginEdit(entry: ConversationEntry, body: String) {
        editingEntryID = entry.id
        editingText = body
        beginTextEditing()
        focusedField = .editor(entry.id)
    }

    private func cancelEdit() {
        editingEntryID = nil
        editingText = ""
        focusedField = nil
        endTextEditing()
    }

    private func submitEdit() {
        let text = editingText
        editingEntryID = nil
        editingText = ""
        focusedField = nil
        endTextEditing()
        companionManager.resubmitEditedUserEntry(text)
    }

    private var approvalBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(companionManager.pendingApprovalTitle ?? "Needs approval")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(DS.Colors.textPrimary)
                .lineLimit(2)

            HStack(spacing: 8) {
                Button("Accept") {
                    deferredAction { companionManager.acceptPendingApproval() }
                }
                .buttonStyle(.borderedProminent)

                Button("Decline") {
                    deferredAction { companionManager.cancelPendingApproval() }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.orange.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(.orange.opacity(0.24), lineWidth: 0.7)
        )
    }

    private var composerRow: some View {
        HStack(spacing: 8) {
            TextField("", text: $composerText, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(DS.Colors.textPrimary)
                .lineLimit(1...4)
                .focused($focusedField, equals: .composer)
                .onSubmit { deferredAction { submitComposer() } }
                .onExitCommand { deferredAction { dismissComposer() } }
                // Until the panel holds key focus the field cannot take first
                // responder, so the first click has to go to the row's gesture
                // instead; afterwards the field owns its own clicks (caret
                // placement, selection).
                .allowsHitTesting(focusedField == .composer)
                // The trailing control comes and goes; pinning the field to the
                // same height keeps the composer from jumping when it does.
                .frame(minHeight: Self.composerControlSize)
                .overlay(alignment: .leading) {
                    if composerText.isEmpty {
                        composerPlaceholder
                            .allowsHitTesting(false)
                    }
                }

            if companionManager.canStopCurrentRun {
                Button(action: { deferredAction { companionManager.stopCurrentRun() } }) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DS.Colors.textPrimary)
                        .frame(width: Self.composerControlSize, height: Self.composerControlSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .help("Stop")
                .accessibilityLabel("Stop the current run")
            } else if !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: { deferredAction { submitComposer() } }) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(DS.Colors.textPrimary)
                        .frame(width: Self.composerControlSize, height: Self.composerControlSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .help("Send")
                .accessibilityLabel("Send message")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            Capsule()
                .fill(DS.Colors.islandUserBubble)
        )
        .overlay(
            Capsule()
                .stroke(DS.Colors.islandHairline, lineWidth: 0.7)
        )
        .contentShape(Capsule())
        .onTapGesture {
            beginTextEditing()
            focusedField = .composer
        }
    }

    private var composerPlaceholder: some View {
        HStack(spacing: 5) {
            Text("Type or hold")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(DS.Colors.textTertiary)

            ForEach(BuddyPushToTalkShortcut.currentShortcutOption.keyCapsuleLabels, id: \.self) { keyLabel in
                Text(keyLabel)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(DS.Colors.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(DS.Colors.islandRaised)
                    )
            }

            Text("to speak")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(DS.Colors.textTertiary)
        }
    }

    private func submitComposer() {
        let text = composerText
        composerText = ""
        focusedField = nil
        endTextEditing()
        companionManager.submitTypedMessage(text)
    }

    /// Escape gives focus straight back to the app the user was working in,
    /// leaving whatever they typed in place for a later send.
    private func dismissComposer() {
        focusedField = nil
        endTextEditing()
    }

}

private struct IslandListeningBarsView: View {
    let audioPowerLevel: CGFloat
    var calmShimmer: Bool = false

    private let barCount = 5
    private let listeningBarProfile: [CGFloat] = [0.4, 0.7, 1.0, 0.7, 0.4]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 36.0)) { timelineContext in
            HStack(alignment: .center, spacing: 3) {
                ForEach(0..<barCount, id: \.self) { barIndex in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(Color.white.opacity(calmShimmer ? 0.7 : 0.92))
                        .frame(
                            width: 3,
                            height: barHeight(for: barIndex, timelineDate: timelineContext.date)
                        )
                }
            }
        }
    }

    private func barHeight(for barIndex: Int, timelineDate: Date) -> CGFloat {
        let animationPhase = CGFloat(timelineDate.timeIntervalSinceReferenceDate * (calmShimmer ? 2.1 : 3.6))
            + CGFloat(barIndex) * 0.35
        if calmShimmer {
            let shimmer = (sin(animationPhase) + 1) / 2
            return 4 + shimmer * 6 * listeningBarProfile[barIndex]
        }

        let normalizedAudioPowerLevel = max(audioPowerLevel - 0.008, 0)
        let easedAudioPowerLevel = pow(min(normalizedAudioPowerLevel * 2.85, 1), 0.76)
        let reactiveHeight = easedAudioPowerLevel * 12 * listeningBarProfile[barIndex]
        let idlePulse = (sin(animationPhase) + 1) / 2 * 1.5
        return 3 + reactiveHeight + idlePulse
    }
}

private struct IslandScanningEyesView: View {
    @State private var lookOffset: CGFloat = -3

    var body: some View {
        HStack(spacing: 14) {
            Capsule()
                .fill(Color.white.opacity(0.92))
                .frame(width: 7, height: 7)
            Capsule()
                .fill(Color.white.opacity(0.92))
                .frame(width: 7, height: 7)
        }
        .offset(x: lookOffset)
        .task {
            while !Task.isCancelled {
                withAnimation(.easeInOut(duration: 0.55)) {
                    lookOffset = 3
                }
                try? await Task.sleep(for: .milliseconds(650))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.55)) {
                    lookOffset = -3
                }
                try? await Task.sleep(for: .milliseconds(650))
            }
        }
    }
}

private struct IslandApprovalPulseModifier: ViewModifier {
    @State private var pulsed = false

    func body(content: Content) -> some View {
        content
            .opacity(pulsed ? 0.45 : 1.0)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                    pulsed = true
                }
            }
    }
}

/// Runs a state-mutating button action on the next main-actor tick.
///
/// Toolbar buttons (expand/collapse, Stop, Accept/Decline) synchronously
/// mutate state that removes their own subtree from the view hierarchy.
/// Doing that inside the gesture dispatch crashes SwiftUI's button gesture
/// callbacks (EXC_BAD_ACCESS in MainActor.assumeIsolated) when stream
/// updates are re-rendering the panel at the same time - deferring one tick
/// lets the gesture finish before the hierarchy changes.
@MainActor
func deferredAction(_ action: @escaping @MainActor @Sendable () -> Void) {
    Task { @MainActor in
        action()
    }
}


/// Periodic eye blink for the island head: brief vertical squash every few
/// seconds, with a randomized pause so restarts do not sync.
private struct IslandBlink: ViewModifier {
    @State private var isBlinking = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(y: isBlinking ? 0.12 : 1, anchor: .center)
            .animation(.easeInOut(duration: 0.09), value: isBlinking)
            .task {
                while !Task.isCancelled {
                    let pause = TimeInterval.random(in: 3.2...6.0)
                    try? await Task.sleep(for: .seconds(pause))
                    guard !Task.isCancelled else { return }
                    isBlinking = true
                    try? await Task.sleep(for: .milliseconds(110))
                    isBlinking = false
                }
            }
    }
}


/// Hit-test region for the island button (the island band only - the drop
/// zone below is outside the button entirely): the island bar plus the
/// peeking head while visible. The empty flank corners of the fixed-width
/// window must NOT be clickable.
private struct IslandHitShape: Shape {
    let islandWidth: CGFloat
    let showsHead: Bool
    let headSide: IslandSide

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let flank = max((rect.width - islandWidth) / 2, 0)
        path.addRect(CGRect(x: flank, y: 0, width: islandWidth, height: rect.height))

        if showsHead {
            let protrusion = IslandGeometry.headRestProtrusion + IslandGeometry.headHoverExtra
            switch headSide {
            case .left:
                path.addRect(CGRect(
                    x: max(flank - protrusion, 0),
                    y: 0,
                    width: IslandGeometry.headSize.width,
                    height: rect.height
                ))
            case .right:
                path.addRect(CGRect(
                    x: rect.width - flank + protrusion - IslandGeometry.headSize.width,
                    y: 0,
                    width: IslandGeometry.headSize.width,
                    height: rect.height
                ))
            }
        }
        return path
    }
}
