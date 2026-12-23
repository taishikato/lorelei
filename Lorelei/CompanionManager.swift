//
//  CompanionManager.swift
//  Lorelei
//
//  Central state manager for the companion voice mode. Owns the push-to-talk
//  pipeline (dictation manager + global shortcut monitor + overlay) and
//  exposes observable voice state for the panel UI.
//

import AppKit
import Combine
import Foundation
import AVFoundation
import NaturalLanguage
import ScreenCaptureKit
import SwiftUI

@MainActor
protocol SpeechOutputing: AnyObject {
    func speak(_ text: String)
    func stopSpeaking()
}

typealias CodexAppServerDesktopActionRunner = @MainActor (
    _ prompt: String,
    _ cwd: String
) async -> WorkspaceCommandResult

typealias CodexAppServerTransportFactory = @Sendable () async throws -> CodexAppServerTransporting

@MainActor
final class SpeechOutputClient: SpeechOutputing {
    private let synthesizer: AVSpeechSynthesizer

    init(synthesizer: AVSpeechSynthesizer = AVSpeechSynthesizer()) {
        self.synthesizer = synthesizer
    }

    func speak(_ text: String) {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        // The default voice follows the system language and SILENTLY skips
        // text in other scripts (Japanese summaries were never spoken on an
        // English system). Pick a voice matching the text's dominant language.
        if let voice = Self.voice(forText: text) {
            utterance.voice = voice
        }
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    static func voice(forText text: String) -> AVSpeechSynthesisVoice? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let language = recognizer.dominantLanguage else { return nil }

        let code = language.rawValue // e.g. "ja", "en"
        if let exact = AVSpeechSynthesisVoice(language: code) {
            return exact
        }
        return AVSpeechSynthesisVoice.speechVoices().first { voice in
            voice.language.hasPrefix("\(code)-") || voice.language == code
        }
    }
}

enum CompanionVoiceState {
    case idle
    case listening
    case processing
    case responding
}

struct CompanionResponseTaskTracker {
    private(set) var currentTaskID: UUID?
    /// The current task once the user pressed Stop on it. Its run still
    /// ends and reports as stopped, but it may no longer act.
    private var stoppedTaskID: UUID?

    mutating func begin() -> UUID {
        let taskID = UUID()
        currentTaskID = taskID
        stoppedTaskID = nil
        return taskID
    }

    mutating func markCurrentStopped() {
        stoppedTaskID = currentTaskID
    }

    func isStopped(_ taskID: UUID) -> Bool {
        stoppedTaskID == taskID
    }

    mutating func finishIfCurrent(_ taskID: UUID) -> Bool {
        guard currentTaskID == taskID else { return false }
        currentTaskID = nil
        stoppedTaskID = nil
        return true
    }
}

enum CompanionSessionSelectionError: Equatable {
    case projectDirectoryUnavailable(path: String)
    case conversationUnavailable
    case selectionUnavailable
}

@MainActor
final class CompanionManager: ObservableObject {
    @Published private(set) var voiceState: CompanionVoiceState = .idle
    @Published private(set) var lastTranscript: String?
    @Published private(set) var currentAudioPowerLevel: CGFloat = 0
    @Published private(set) var hasAccessibilityPermission = false
    @Published private(set) var hasScreenRecordingPermission = false
    @Published private(set) var hasMicrophonePermission = false
    @Published private(set) var hasScreenContentPermission = false
    @Published private(set) var latestResultSummary: String?
    @Published private(set) var pendingApprovalTitle: String?
    @Published private(set) var debugLog = CompanionDebugLog()
    @Published private(set) var runStatus: LoreleiRunStatus = .idle
    @Published private(set) var streamText: String = ""
    @Published private(set) var conversation = ConversationLog()
    var conversationLog: [ConversationEntry] { conversation.entries }
    @Published private(set) var currentActivity: String?
    @Published private(set) var isSelectionLoading = false
    @Published private(set) var selectionError: CompanionSessionSelectionError?

    let buddyDictationManager: BuddyDictationManager
    let globalPushToTalkShortcutMonitor = GlobalPushToTalkShortcutMonitor()
    let overlayWindowManager: any OverlayWindowManaging
    let agentProjectStore: AgentProjectStore
    private let agentProjectSessionController: AgentProjectSessionController
    private let commandRouter = LoreleiCommandRouter()
    private let workspaceCommandExecutor = WorkspaceCommandExecutor()
    private let codexAppServerDesktopActionRunner: CodexAppServerDesktopActionRunner?
    private let codexAppServerTransportFactory: CodexAppServerTransportFactory?
    private let computerUseInstallationOverride: ComputerUsePluginInstallation??
    private let askSelectionEditor: any DictationSelectionEditing = AXDictationSelectionEditor()
    private let askSelectionProvider: (() -> (snapshot: DictationSelectionSnapshot?, appName: String?))?
    private let codexScreenRequestOverride: ((String) async -> WorkspaceCommandResult)?
    private let speechOutput: SpeechOutputing
    private let audioFeedback: BuddyAudioFeedbacking
    private let historyRecorder: (String, String) -> Void
    private let historyEnabled: () -> Bool
    private let isChatGPTRunning: @Sendable () -> Bool
    private let runStatusIdleReturnDelay: Duration
    private let transcribingWatchdogDelay: Duration
    private let stopEscalationWait: @Sendable () async throws -> Void
    /// Tests inject a fake so no real accessibility action ever runs.
    private let desktopActionExecutorOverride: (any DesktopActionExecuting)?
    /// Handles requests made in Finder with Apple's on-device model alone.
    /// Nil, and Finder requests go to Codex, unless the prototype is on.
    private let finderRunner: FinderCommandRunner?
    /// Finder was in front when the shortcut was pressed.
    private var isFinderTurn = false
    /// The Codex turn that was running at that press, which speech steers.
    private var steeredTurnID: String?
    private var finderRun: (id: UUID, task: Task<Void, Never>)?
    /// Takes over the shortcut: one press starts it and the next ends it.
    let voiceSession: VoiceSession?
    private var escapeCancellable: AnyCancellable?
    private var lastEscape: ContinuousClock.Instant?
#if DEBUG
    private var finderCheckInterruption: Task<Void, Never>?
    private var finderCheckReport: Task<FinderCheckReport, Never>?
    private var finderCheck: (report: FinderCheckReport, start: ContinuousClock.Instant, runs: Set<UUID>)?
    private var finderCheckWatch: Task<Void, Never>?
    /// The one window that checks may touch until Lorelei quits.
    private var finderCheckPlace: FinderWindowState.Place?
    /// Once set, every later check is refused until Lorelei starts again.
    private var finderCheckAbort: String?
    /// Lorelei was started for a trial, so speech never works anywhere else,
    /// also before the trial starts and when it is refused.
    private var isForFinderTrial = false
    private var finderVoice: FinderVoiceTrial?
#endif
    private let presentFinderMessage: ((String) -> Void)?
    private var axDesktopActionExecutor: AXDesktopActionExecutor?
    private var loreleiCursorOrbManager: LoreleiCursorOrbManager?
    private var codexAppServerExecutor: CodexAppServerExecutor?
    private var pendingCodexAppServerApproval: CheckedContinuation<CodexAppServerApprovalDecision, Never>?
    private var liveCodexAppServerTransport: CodexAppServerTransporting?
    private var activeTurn: (threadID: String, turnID: String)?
    /// The turn the user stopped, until it ends. Kept apart from
    /// `activeTurn`: a stopping turn can no longer be steered.
    private var stoppingTurn: StoppingTurn?
    private var outstandingSteerTranscripts: [Int: String] = [:]
    private var responseTaskTracker = CompanionResponseTaskTracker()
    /// The currently running AI response task, if any. Cancelled when the user
    /// speaks again so a new response can begin immediately - unless the user
    /// stopped it: a stopped turn winds down on its own, and the new turn
    /// waits for it.
    private var currentResponseTask: Task<Void, Never>?
    private var currentSelectionToken = UUID()
    private var activeTurnSelectionToken: UUID?
    /// Settles the previous selection's work and restores the selected
    /// session's conversation. New turns wait for it, so the conversation
    /// read always happens before (never interleaved with) the first turn of
    /// a selection, and restored history is always older than anything the
    /// user adds meanwhile.
    private var selectionRestoreTask: Task<Void, Never>?
    /// The restore that owns `isSelectionLoading` and may apply history:
    /// set when a restore starts, cleared when it ends or the selection
    /// changes. A restore that outlives its selection (its read cannot be
    /// interrupted) then neither applies history nor clears another
    /// restore's loading state.
    private var currentRestoreID: UUID?
    /// Set when the selection's restore ended because Lorelei itself cut
    /// its connection (Stop), not because the conversation is unavailable.
    /// The next turn restores again before it runs.
    private var isRestoreOwed = false

    private var shortcutTransitionCancellable: AnyCancellable?
    private var voiceStateCancellable: AnyCancellable?
    private var audioPowerCancellable: AnyCancellable?
    private var accessibilityCheckTimer: Timer?
    private var pendingKeyboardShortcutStartTask: Task<Void, Never>?
    /// The press being held was taken. The release of one that was not must
    /// leave whatever is going on alone.
    private var isCommandPressTaken = false
    private var runStatusIdleReturnTask: Task<Void, Never>?
    private var transcribingWatchdogTask: Task<Void, Never>?
    private var systemDictationController: SystemDictationController?
    private let dictationHUD = DictationHUD()
    /// True while system dictation owns the toolbar runStatus (listening or
    /// post-release processing). Cleared by `endSystemDictationRunStatus`.
    private var ownsSystemDictationRunStatus = false

    /// True when all required permissions are granted. Used by the panel to show
    /// a single "all good" state.
    var allPermissionsGranted: Bool {
        hasAccessibilityPermission && hasScreenRecordingPermission && hasMicrophonePermission && hasScreenContentPermission
    }

    var missingPermissionNames: [String] {
        [
            (hasMicrophonePermission, "Microphone"),
            (hasAccessibilityPermission, "Accessibility"),
            (hasScreenRecordingPermission, "Screen Recording"),
            (hasScreenContentPermission, "Screen Content")
        ]
            .compactMap { isGranted, name in isGranted ? nil : name }
    }

    /// Whether the blue cursor overlay is currently visible on screen.
    /// Used by the panel to show accurate status text ("Active" vs "Ready").
    @Published private(set) var isOverlayVisible: Bool = false

    /// True while a command turn owns the run status. System dictation reports
    /// `.working("Dictating…")` for its own progress UI, so anything that must
    /// not react to dictation gates on this rather than the raw run status.
    var isAssistantTurnActive: Bool {
        currentResponseTask != nil || pendingCodexAppServerApproval != nil
    }

    /// Stop is only meaningful for an in-flight command turn.
    var canStopCurrentRun: Bool {
        isAssistantTurnActive || finderRun != nil
    }

    /// Identity of the in-flight command turn, or nil between turns.
    ///
    /// UI that should react once per turn keys off this rather than off the
    /// run status: a steer or another tool keeps the same token, while a new
    /// turn always gets a fresh one - even when it starts before the run
    /// status has had a chance to pass through `.idle`.
    var currentTurnToken: UUID? {
        responseTaskTracker.currentTaskID
    }

    var selectedAgent: AgentRecord? {
        agentProjectStore.snapshot.agents.first { agent in
            agent.id == agentProjectStore.selectedAgentID
        }
    }

    var selectedProject: ProjectRecord? {
        guard let projectID = agentProjectStore.selectedProjectID else {
            return nil
        }
        return agentProjectStore.snapshot.projects.first { project in
            project.id == projectID
        }
    }

    var selectedSession: ProjectSessionRecord? {
        agentProjectStore.selectedSession
    }

    init(
        buddyDictationManager: BuddyDictationManager? = nil,
        speechOutput: SpeechOutputing? = nil,
        workspaceSettingsStore: WorkspaceSettingsStore? = nil,
        agentProjectStore: AgentProjectStore? = nil,
        agentProjectSessionController: AgentProjectSessionController? = nil,
        codexAppServerDesktopActionRunner: CodexAppServerDesktopActionRunner? = nil,
        codexAppServerTransportFactory: CodexAppServerTransportFactory? = nil,
        computerUseInstallationOverride: ComputerUsePluginInstallation?? = nil,
        askSelectionProvider: (() -> (snapshot: DictationSelectionSnapshot?, appName: String?))? = nil,
        codexScreenRequestOverride: ((String) async -> WorkspaceCommandResult)? = nil,
        historyRecorder: ((String, String) -> Void)? = nil,
        historyEnabled: (() -> Bool)? = nil,
        isChatGPTRunning: (@Sendable () -> Bool)? = nil,
        runStatusIdleReturnDelay: Duration = .seconds(4),
        transcribingWatchdogDelay: Duration = .seconds(6),
        stopEscalationWait: (@Sendable () async throws -> Void)? = nil,
        overlayWindowManager: (any OverlayWindowManaging)? = nil,
        audioFeedback: BuddyAudioFeedbacking? = nil,
        desktopActionExecutor: (any DesktopActionExecuting)? = nil,
        finderRunner: FinderCommandRunner? = nil,
        voiceSession: VoiceSession? = nil,
        presentFinderMessage: ((String) -> Void)? = nil
    ) {
        self.buddyDictationManager = buddyDictationManager ?? BuddyDictationManager()
        let resolvedSpeechOutput = speechOutput ?? SpeechOutputClient()
        self.speechOutput = resolvedSpeechOutput
        self.audioFeedback = audioFeedback ?? BuddyAudioFeedback(speechOutput: resolvedSpeechOutput)
        // The legacy workspace setting is only a migration source: it seeds
        // a Project the first time agents.json is created.
        let resolvedAgentProjectStore = agentProjectStore ?? AgentProjectStore.makeLive(
            workspaceSettingsStore: workspaceSettingsStore ?? WorkspaceSettingsStore()
        )
        self.agentProjectStore = resolvedAgentProjectStore
        self.agentProjectSessionController = agentProjectSessionController ?? AgentProjectSessionController(
            store: resolvedAgentProjectStore,
            generalWorkingDirectory: { Self.generalSessionWorkingDirectory }
        )
        self.codexAppServerDesktopActionRunner = codexAppServerDesktopActionRunner
        self.codexAppServerTransportFactory = codexAppServerTransportFactory
        self.computerUseInstallationOverride = computerUseInstallationOverride
        self.askSelectionProvider = askSelectionProvider
        self.codexScreenRequestOverride = codexScreenRequestOverride
        if let historyRecorder {
            self.historyRecorder = historyRecorder
        } else {
            let storeBox = ConversationHistoryStoreBox()
            self.historyRecorder = { role, text in
                do {
                    try storeBox.store.append(role: role, text: text)
                } catch {
                    LoreleiDiagLog.log("history: append failed \(error)")
                }
            }
        }
        self.historyEnabled = historyEnabled ?? {
            UserDefaults.standard.bool(forKey: "LoreleiPersistentHistoryEnabled")
        }
        self.isChatGPTRunning = isChatGPTRunning ?? {
            // The Computer Use helper ships with OpenAI's desktop apps; the
            // owner's install hosts it under the Codex app (com.openai.codex),
            // older installs under ChatGPT (com.openai.chat). Either counts.
            ["com.openai.codex", "com.openai.chat"].contains { bundleID in
                !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
            }
        }
        self.runStatusIdleReturnDelay = runStatusIdleReturnDelay
        self.transcribingWatchdogDelay = transcribingWatchdogDelay
        self.stopEscalationWait = stopEscalationWait ?? {
            try await Task.sleep(for: CompanionManager.stopEscalationDelay)
        }
        self.overlayWindowManager = overlayWindowManager ?? OverlayWindowManager()
        self.desktopActionExecutorOverride = desktopActionExecutor
        self.finderRunner = finderRunner
        self.voiceSession = voiceSession
        self.presentFinderMessage = presentFinderMessage
        // Ctrl+Shift dictation has the microphone until it is done.
        voiceSession?.canListen = { [weak self] in
            guard let self else { return false }
#if DEBUG
            guard finderCheckAbort == nil else { return false }
            if isForFinderTrial {
                guard let finderVoice, finderRunner?.standing(of: finderVoice.place) == .same else { return false }
            }
#endif
            return !self.buddyDictationManager.isDictationInProgress
        }
    }

    func start() {
        refreshAllPermissions()
        print("🔑 Lorelei start - accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission)")
        startPermissionPolling()
        bindVoiceStateObservation()
        bindAudioPowerLevel()
        bindShortcutTransitions()
        restoreSelectedConversation()
    }

    func updateLatestResultSummary(_ summary: String?) {
        latestResultSummary = summary
        guard let summary,
              !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        recordDebugEvent("Result: \(Self.conciseDebugLine(summary))")
    }

    func acceptPendingApproval() {
        _ = resolvePendingCodexAppServerApproval(.accept)
    }

    func cancelPendingApproval() {
        guard resolvePendingCodexAppServerApproval(.cancel) else { return }
        updateLatestResultSummary("Cancelled.")
    }

    var debugLogText: String {
        debugLog.text
    }

    func stop() {
        globalPushToTalkShortcutMonitor.stop()
        buddyDictationManager.cancelCurrentDictation()
        overlayWindowManager.hideOverlay()

        currentResponseTask?.cancel()
        currentResponseTask = nil
        dropFinderRun()
#if DEBUG
        finderCheckWatch?.cancel()
#endif
        _ = resolvePendingCodexAppServerApproval(.cancel)
        activeTurn = nil
        stoppingTurn?.escalation?.cancel()
        stoppingTurn = nil
        outstandingSteerTranscripts.removeAll()
        runStatusIdleReturnTask?.cancel()
        runStatusIdleReturnTask = nil
        transcribingWatchdogTask?.cancel()
        transcribingWatchdogTask = nil
        voiceSession?.end()
        escapeCancellable?.cancel()
        shortcutTransitionCancellable?.cancel()
        voiceStateCancellable?.cancel()
        audioPowerCancellable?.cancel()
        accessibilityCheckTimer?.invalidate()
        accessibilityCheckTimer = nil
    }

    func refreshAllPermissions() {
        let previouslyHadAccessibility = hasAccessibilityPermission
        let previouslyHadScreenRecording = hasScreenRecordingPermission
        let previouslyHadMicrophone = hasMicrophonePermission
        let currentlyHasAccessibility = WindowPositionManager.hasAccessibilityPermission()
        hasAccessibilityPermission = currentlyHasAccessibility

        if currentlyHasAccessibility {
            globalPushToTalkShortcutMonitor.start()
        } else {
            globalPushToTalkShortcutMonitor.stop()
        }

        hasScreenRecordingPermission = WindowPositionManager.hasScreenRecordingPermission()

        let micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        hasMicrophonePermission = micAuthStatus == .authorized

        // Debug: log permission state on changes
        if previouslyHadAccessibility != hasAccessibilityPermission
            || previouslyHadScreenRecording != hasScreenRecordingPermission
            || previouslyHadMicrophone != hasMicrophonePermission {
            print("🔑 Permissions - accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission)")
        }

        // Screen content permission is persisted - once the user has approved the
        // SCShareableContent picker, we don't need to re-check it.
        if !hasScreenContentPermission {
            hasScreenContentPermission = UserDefaults.standard.bool(forKey: "hasScreenContentPermission")
        }
    }

    /// Triggers the macOS screen content picker by performing a dummy
    /// screenshot capture. Once the user approves, we persist the grant
    /// so they're never asked again during onboarding.
    @Published private(set) var isRequestingScreenContent = false

    func requestScreenContentPermission() {
        guard !isRequestingScreenContent else { return }
        isRequestingScreenContent = true
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first else {
                    await MainActor.run { isRequestingScreenContent = false }
                    return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.width = 320
                config.height = 240
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                // Verify the capture actually returned real content - a 0x0 or
                // fully-empty image means the user denied the prompt.
                let didCapture = image.width > 0 && image.height > 0
                print("🔑 Screen content capture result - width: \(image.width), height: \(image.height), didCapture: \(didCapture)")
                await MainActor.run {
                    isRequestingScreenContent = false
                    guard didCapture else { return }
                    hasScreenContentPermission = true
                    UserDefaults.standard.set(true, forKey: "hasScreenContentPermission")
                }
            } catch {
                print("⚠️ Screen content permission request failed: \(error)")
                await MainActor.run { isRequestingScreenContent = false }
            }
        }
    }

    // MARK: - Private

    /// Triggers the system microphone prompt if the user has never been asked.
    /// Once granted/denied the status sticks and polling picks it up.
    private func promptForMicrophoneIfNotDetermined() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor [weak self] in
                self?.hasMicrophonePermission = granted
            }
        }
    }

    /// Polls all permissions frequently so the UI updates live after the
    /// user grants them in System Settings. Screen Recording is the exception -
    /// macOS requires an app restart for that one to take effect.
    private func startPermissionPolling() {
        accessibilityCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAllPermissions()
            }
        }
    }

    private func bindAudioPowerLevel() {
        audioPowerCancellable = buddyDictationManager.$currentAudioPowerLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] powerLevel in
                self?.currentAudioPowerLevel = powerLevel
            }
    }

    private func bindVoiceStateObservation() {
        voiceStateCancellable = buddyDictationManager.$isRecordingFromKeyboardShortcut
            .combineLatest(
                buddyDictationManager.$isFinalizingTranscript,
                buddyDictationManager.$isPreparingToRecord
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRecording, isFinalizing, isPreparing in
                guard let self else { return }
                // Don't override .responding - the AI response pipeline
                // manages that state directly until streaming finishes.
                guard self.voiceState != .responding else { return }

                if isFinalizing {
                    self.voiceState = .processing
                } else if isRecording {
                    self.voiceState = .listening
                } else if isPreparing {
                    self.voiceState = .processing
                } else {
                    self.voiceState = .idle
                    if self.currentResponseTask == nil && self.isOverlayVisible {
                        self.overlayWindowManager.hideOverlay()
                        self.isOverlayVisible = false
                    }
                }
            }
    }

    private func bindShortcutTransitions() {
        shortcutTransitionCancellable = globalPushToTalkShortcutMonitor
            .taggedShortcutTransitionPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tagged in
                self?.handleShortcutTransition(tagged)
            }
        escapeCancellable = globalPushToTalkShortcutMonitor.escapePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.handleEscape() }
    }

    /// Twice within a second stops the work. Once belongs to the app in front.
    func handleEscape() {
        guard let voiceSession, voiceSession.isActive else { return }
        let now = ContinuousClock.now
        if let lastEscape, lastEscape.duration(to: now) < .seconds(1) {
            self.lastEscape = nil
            voiceSession.stopWork()
        } else {
            lastEscape = now
        }
    }

    private func handleShortcutTransition(
        _ tagged: BuddyPushToTalkShortcut.TaggedShortcutTransition
    ) {
#if DEBUG
        if isForFinderTrial {
            if let finderVoice { handleShortcutTransition(tagged, in: finderVoice) }
            return
        }
#endif
        let kind: BuddyPushToTalkShortcut.ShortcutKind = tagged.kind
        switch kind {
        case .command:
            if let voiceSession {
                if tagged.transition == .pressed { voiceSession.toggle() }
                return
            }
            handleCommandShortcutTransition(tagged.transition)
        case .dictation:
            sharedSystemDictationController().handleShortcutTransition(tagged.transition)
        }
    }

    private func handleCommandShortcutTransition(
        _ transition: BuddyPushToTalkShortcut.ShortcutTransition
    ) {
        switch transition {
        case .pressed:
            isCommandPressTaken = !buddyDictationManager.isDictationInProgress
            guard isCommandPressTaken else { return }
            beginFinderTurnIfNeeded()
            let hearPartialTranscript: ((String) -> Void)? = isFinderTurn
                ? { [weak self] in self?.finderRunner?.hearPartial($0) }
                : nil
            setRunStatusListening()

            if !isOverlayVisible {
                overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
                isOverlayVisible = true
            }

            // Do NOT cancel currentResponseTask here: pressing the shortcut
            // mid-turn is exactly how steering starts. Cancelling used to
            // kill the running turn, which invalidated the app-server
            // session, so every steer silently landed on a brand-new thread
            // with no memory of the conversation. Any needed cancellation
            // happens in routeFinalTranscriptAsNewTurn once we know the
            // transcript is NOT a steer.

            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = Task {
                await buddyDictationManager.startPushToTalkFromKeyboardShortcut(
                    currentDraftText: "",
                    updateDraftText: { _ in
                        // Partial transcripts are hidden (waveform-only UI)
                    },
                    submitDraftText: { [weak self] finalTranscript in
                        guard let self else { return }
                        lastTranscript = finalTranscript
                        handleSpokenTranscript(finalTranscript, isFinal: buddyDictationManager.wasLastTranscriptFinal)
                    },
                    hearPartialTranscript: hearPartialTranscript
                )
            }
        case .released:
            guard isCommandPressTaken else { return }
            isCommandPressTaken = false
            setRunStatusTranscribing()
            // Cancel the pending start task in case the user released the shortcut
            // before the async startPushToTalk had a chance to begin recording.
            // Without this, a quick press-and-release drops the release event and
            // leaves the waveform overlay stuck on screen indefinitely.
            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = nil
            buddyDictationManager.stopPushToTalkFromKeyboardShortcut()
            overlayWindowManager.hideOverlay()
            isOverlayVisible = false
        case .none:
            break
        }
    }

    private func sharedSystemDictationController() -> SystemDictationController {
        if let systemDictationController {
            return systemDictationController
        }

        let controller = SystemDictationController(
            listener: BuddyDictationManagerSystemDictationListeningAdapter(
                manager: buddyDictationManager
            ),
            formatter: DictationTextFormatter(),
            inserter: DictationPasteInserter(),
            presentHUD: { [weak self] message in
                self?.dictationHUD.show(message)
            },
            trackAnalytics: { event in
                switch event {
                case .started:
                    LoreleiAnalytics.capture(.systemDictationStarted)
                case .inserted(
                    let usedFallbackText,
                    let appCategory,
                    let formatMs,
                    let totalMs,
                    let rawVisibleMs,
                    let replacement
                ):
                    LoreleiAnalytics.capture(
                        .systemDictationInserted(
                            usedFallbackText: usedFallbackText,
                            appCategory: appCategory,
                            formatMs: formatMs,
                            totalMs: totalMs,
                            rawVisibleMs: rawVisibleMs,
                            replacement: replacement
                        )
                    )
                case .copiedToClipboard(let formatMs, let totalMs, let replacement):
                    LoreleiAnalytics.capture(
                        .systemDictationCopiedToClipboard(
                            formatMs: formatMs,
                            totalMs: totalMs,
                            replacement: replacement
                        )
                    )
                case .edited(
                    let appCategory,
                    let formatMs,
                    let totalMs,
                    let outcome,
                    let selectedCharacters,
                    let instructionCharacters
                ):
                    LoreleiAnalytics.capture(
                        .systemDictationEdited(
                            appCategory: appCategory,
                            formatMs: formatMs,
                            totalMs: totalMs,
                            outcome: outcome,
                            selectedCharacters: selectedCharacters,
                            instructionCharacters: instructionCharacters
                        )
                    )
                }
            },
            showOverlay: { [weak self] in
                guard let self else { return }
                // Mirror command PTT: waveform opacity and the face expression
                // both key off runStatus == .listening.
                self.beginSystemDictationListening()
                if !self.isOverlayVisible {
                    self.overlayWindowManager.showOverlay(
                        onScreens: NSScreen.screens,
                        companionManager: self
                    )
                    self.isOverlayVisible = true
                }
            },
            hideOverlay: { [weak self] in
                guard let self else { return }
                // Keep a busy working face through STT finalize + Codex cleanup
                // + insert. `.transcribing`/`.thinking` looked like failure.
                self.beginSystemDictationProcessing()
                self.overlayWindowManager.hideOverlay()
                self.isOverlayVisible = false
            },
            markSessionFinished: { [weak self] in
                self?.endSystemDictationRunStatus()
            },
            canStartSession: { [weak self] in
                guard let self else { return false }
                // Keep command-turn UI (.working / .needsApproval) intact.
                return self.currentResponseTask == nil
                    && self.finderRun == nil
                    // One of them would take the other's words.
                    && ![.starting, .listening].contains(self.voiceSession?.microphone)
                    && self.pendingCodexAppServerApproval == nil
            }
        )
        systemDictationController = controller
        return controller
    }

    // MARK: - Local Command Routing Pipeline

#if DEBUG
    func handleFinalTranscriptForTesting(_ transcript: String) {
        handleFinalTranscriptLocally(transcript)
    }

    func handleSpokenTranscriptForTesting(_ transcript: String) {
        handleSpokenTranscript(transcript)
    }

    func handleDebugPrompt(_ prompt: String) {
        beginFinderTurnIfNeeded()
        handleSpokenTranscript(prompt)
    }

    /// Runs a request in one test folder and nowhere else. It has no way to
    /// Codex. A refused check changes nothing, not even a run in progress.
    @discardableResult
    func runFinderCheck(
        _ check: FinderCheckRequest,
        sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) -> Bool {
        guard let finderRunner, !isAssistantTurnActive, runStatus != .listening, runStatus != .transcribing else {
            LoreleiDiagLog.log("finder-check: refused, the prototype is off or Lorelei is busy")
            return false
        }
        guard finderCheckAbort == nil else {
            LoreleiDiagLog.log("finder-check: refused, the check has ended")
            return false
        }
        guard let state = finderRunner.frontState(atPath: check.folder) else {
            LoreleiDiagLog.log("finder-check: refused, the test folder is not in front")
            return false
        }
        let place = state.place
        guard finderCheckPlace == nil || finderCheckPlace == place else {
            endFinderCheck("another window is in front")
            return false
        }
        watchFinderCheck(in: place, with: finderRunner)

        finderCheck = (FinderCheckReport(expected: check.expected, start: state), .now, [])
        finderRunner.onCheckEvent = { [weak self] in self?.addToFinderCheck($0) }
        finderRunner.beginListening(at: place)
        let id = startFinderCheckRun(check.prompt, with: finderRunner)
        let first = finderRun?.task
        var second: Task<Void, Never>?
        let interruption = check.interruption.map { interruption in
            Task {
                await sleep(interruption.delay)
                guard finderCheckAbort == nil else { return }
                // Stop, New Session, another request and the end of the run
                // all leave nothing to interrupt.
                guard finderRun?.id == id, !isAssistantTurnActive else {
                    addToFinderCheck(.tooLate)
                    return
                }
                guard let prompt = interruption.prompt else {
                    addToFinderCheck(.stopped)
                    stopCurrentRun()
                    return
                }
                addToFinderCheck(.corrected)
                // Holds the old steps, whatever comes of the new ones.
                finderRunner.beginListening(at: place)
                guard await isInFinderCheckPlace(place, with: finderRunner) else { return }
                // The user may have taken over meanwhile.
                guard !isAssistantTurnActive, runStatus != .listening, runStatus != .transcribing else {
                    endFinderCheck("Lorelei is busy")
                    return
                }
                startFinderCheckRun(prompt, with: finderRunner)
                second = finderRun?.task
            }
        }
        finderCheckInterruption = interruption
        finderCheckReport = Task {
            await first?.value
            await interruption?.value
            await second?.value
            finderCheck?.report.end = finderRunner.frontState()
            let report = finderCheck?.report ?? FinderCheckReport(expected: check.expected, start: state)
            LoreleiDiagLog.log("finder-check: result \(report.summary)")
            if report.place == .lost { endFinderCheck("the test window was lost") }
            return report
        }
        return true
    }

    private func addToFinderCheck(_ event: FinderCheckReport.Event) {
        guard let start = finderCheck?.start else { return }
        finderCheck?.report.add(event, at: start.duration(to: .now))
        // At once, whoever noticed: the next step or a correction may
        // already be waiting its turn.
        if event == .lost { endFinderCheck("the test window was lost") }
        if finderCheck?.report.unwantedAfter.isEmpty == false { endFinderCheck("something taken back was still sent") }
    }

    /// Finder may be rebuilding its path bar, so an unknown folder gets a
    /// second to come back. Ends the whole check otherwise.
    private func isInFinderCheckPlace(
        _ place: FinderWindowState.Place, with finderRunner: FinderCommandRunner
    ) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while finderCheckAbort == nil {
            switch FinderCheckPlace(finderRunner.frontState()?.place, comparedWith: place) {
            case .same: return true
            case .lost: addToFinderCheck(.lost)
            case .unknown where ContinuousClock.now >= deadline: endFinderCheck("the test window could not be read")
            case .unknown: try? await Task.sleep(for: .milliseconds(5))
            }
        }
        return false
    }

    @discardableResult
    private func startFinderCheckRun(_ prompt: String, with finderRunner: FinderCommandRunner) -> UUID {
        let id = startFinderRun(prompt, with: finderRunner)
        finderCheck?.runs.insert(id)
        return id
    }

    /// Looks all the time, between requests too: a window that was left and
    /// came back is no longer one nobody touched.
    private func watchFinderCheck(in place: FinderWindowState.Place, with finderRunner: FinderCommandRunner) {
        guard finderCheckPlace == nil else { return }
        finderCheckPlace = place
        finderCheckWatch = Task { [weak self] in
            var unreadableSince: ContinuousClock.Instant?
            while !Task.isCancelled, let self, finderCheckAbort == nil {
                switch finderRunner.standing(of: place) {
                case .same:
                    unreadableSince = nil
                case .lost:
                    addToFinderCheck(.lost)
                    endFinderCheck("the test window was lost")
                // The path bar is gone for a moment while the view changes.
                case .unknown where finderVoice != nil:
                    let since = unreadableSince ?? .now
                    unreadableSince = since
                    if since.duration(to: .now) >= .seconds(1) { endFinderCheck("the test window could not be read") }
                case .unknown:
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
    }

    private func endFinderCheck(_ reason: String) {
        guard finderCheckAbort == nil else { return }
        finderCheckAbort = reason
        LoreleiDiagLog.log("finder-check: ENDED, \(reason)")
        if let id = finderRun?.id, finderVoice != nil || finderCheck?.runs.contains(id) == true { dropFinderRun() }
        if let finderVoice {
            dropSpeech()
            if voiceSession?.isActive == true { finderVoice.note("session ended, \(reason)") }
            voiceSession?.end()
        }
    }

    // MARK: Finder by voice

    /// From here until Lorelei quits, speech works in a trial or not at all.
    func keepSpeechForFinderTrial() {
        guard !isForFinderTrial else { return }
        isForFinderTrial = true
        voiceSession?.end()
        dropSpeech()
    }

    /// Speech then works in this one window only and never reaches Codex. A
    /// refused trial can be asked for again.
    @discardableResult
    func startFinderVoiceTrial(
        _ request: FinderVoiceTrialRequest,
        log: @escaping (String) -> Void = { LoreleiDiagLog.log($0) }
    ) -> Bool {
        keepSpeechForFinderTrial()
        guard let finderRunner, finderVoice == nil, finderCheckAbort == nil, !isAssistantTurnActive,
              // Asking would open a dialog over Finder.
              !buddyDictationManager.needsInitialPermissionPrompt,
              let place = finderRunner.frontState(atPath: request.folder)?.place,
              finderCheckPlace == nil || finderCheckPlace == place else {
            log("finder-voice: refused")
            return false
        }
        let trial = FinderVoiceTrial(place: place, sentences: request.sentences, log: log)
        finderVoice = trial
        finderRunner.confine(to: place) { [weak self] in self?.endFinderCheck("the test window was lost") }
        buddyDictationManager.onNoTranscript = { trial.note("no transcript, \($0)") }
        voiceSession?.onSpeech = { trial.hear($0) }
        voiceSession?.onEvent = { [weak self] in
            trial.noteSession($0) { self?.windowNow(comparedWith: place) ?? "-" }
        }
        watchFinderCheck(in: place, with: finderRunner)
        trial.note("ready")
        return true
    }

    private func handleShortcutTransition(
        _ tagged: BuddyPushToTalkShortcut.TaggedShortcutTransition, in trial: FinderVoiceTrial
    ) {
        // The other shortcut has its text tidied up by Codex.
        guard tagged.kind == .command, let finderRunner else { return }
        let keys = globalPushToTalkShortcutMonitor.commandKeyTimes
        switch tagged.transition {
        case .pressed:
            guard finderCheckAbort == nil else { return }
            guard !isAssistantTurnActive else { return endFinderCheck("Codex is busy") }
            let standing = finderRunner.standing(of: trial.place)
            guard standing != .lost else { return endFinderCheck("the test window was lost") }
            guard standing == .same || voiceSession?.isActive == true else {
                isCommandPressTaken = false
                return trial.note("press ignored, the window cannot be read")
            }
            if let voiceSession {
                trial.note("press \(voiceSession.isActive ? "ends" : "starts") the session")
                finderRunner.onCheckEvent = { trial.note($0) }
                return voiceSession.toggle()
            }
            let moment = finderVoiceMoment
            let isTaken = !buddyDictationManager.isDictationInProgress
            if isTaken {
                trial.beginUtterance()
                finderRunner.onCheckEvent = { trial.note($0) }
            }
            trial.note("key down", at: keys.down)
            trial.note("press \(isTaken ? "taken" : "ignored") while=\(moment)")
            handleCommandShortcutTransition(.pressed)
            // It looked at Finder once more before it began to record.
            if finderCheckAbort != nil { dropSpeech() }
        case .released:
            guard voiceSession == nil else { return }
            guard isCommandPressTaken else { return trial.note("ignored press released") }
            trial.note("key up", at: keys.up)
            // Before the microphone is stopped, which takes a while.
            trial.note("released")
            handleCommandShortcutTransition(.released)
            if let sound = buddyDictationManager.voiceMeter.reading {
                trial.note("voice end noise=\(Int(sound.noiseDecibels))", at: sound.voiceEnd)
                trial.note("audio end", at: sound.audioEnd)
            }
        case .none:
            break
        }
    }

    /// What a press finds going on.
    private var finderVoiceMoment: String {
        if buddyDictationManager.isFinalizingTranscript { return "transcribing" }
        if buddyDictationManager.isDictationInProgress { return "speaking" }
        guard finderRun != nil else { return "idle" }
        return finderVoice?.isUnderstood == true ? "changing" : "interpreting"
    }

    private func noteEndOfVoiceRun(_ id: UUID, utterance: Int?, outcome: FinderOutcome) {
        guard let finderVoice, finderCheck?.runs.contains(id) != true else { return }
        finderVoice.note("ended \(outcome.debugLabel) \(windowNow(comparedWith: finderVoice.place))", utterance: utterance)
    }

    private func windowNow(comparedWith start: FinderWindowState.Place) -> String {
        let state = finderRunner?.frontState()
        let place = FinderCheckPlace(state?.place, comparedWith: start)
        return "place=\(place.rawValue) now=\(state?.view?.rawValue ?? "-"),\(state?.sort?.rawValue ?? "-")"
    }

    private func dropSpeech() {
        isCommandPressTaken = false
        pendingKeyboardShortcutStartTask?.cancel()
        pendingKeyboardShortcutStartTask = nil
        buddyDictationManager.cancelCurrentDictation()
        overlayWindowManager.hideOverlay()
        isOverlayVisible = false
        cancelTranscribingWatchdog()
        if !isAssistantTurnActive { runStatus = .idle }
    }

    func handleShortcutTransitionForTesting(_ transition: BuddyPushToTalkShortcut.ShortcutTransition) {
        handleShortcutTransition(.init(kind: .command, transition: transition))
    }

    var finderCheckAbortForTesting: String? { finderCheckAbort }

    func finderCheckReportForTesting() async -> FinderCheckReport? {
        await finderCheckReport?.value
    }

    func waitForFinderCheckForTesting() async {
        await finderCheckInterruption?.value
    }

    func waitForFinderTaskForTesting() async {
        await finderRun?.task.value
    }
#endif

    // MARK: - Finder on Apple's on-device model

    /// Decides at the press, while the window the user means is in front.
    private func beginFinderTurnIfNeeded() {
        isFinderTurn = finderRunner?.beginListening() == true
        steeredTurnID = activeTurn?.turnID
        // A run that new speech holds never resumes, even if nothing is said.
        finderRun = nil
    }

    private func handleSpokenTranscript(_ transcript: String, isFinal: Bool = true) {
        defer { isFinderTurn = false }
        // Only a Codex turn the user already saw running at the press takes
        // words spoken over Finder. One that began or ended since does not.
        let isSteering = steeredTurnID != nil && steeredTurnID == activeTurn?.turnID
#if DEBUG
        if let finderVoice {
            finderVoice.note("transcript final=\(isFinal ? "yes" : "no") sentence=\(finderVoice.number(of: transcript))")
            guard isFinderTurn, !isSteering else { return endFinderCheck("the words were not for Finder") }
        }
#endif
        guard isFinderTurn, !isSteering, let finderRunner else {
            handleFinalTranscriptLocally(transcript)
            return
        }
        guard isFinal else {
            // Its end may be missing, and that is where people correct
            // themselves.
            dropFinderRun()
            cancelTranscribingWatchdog()
            if !isAssistantTurnActive { runStatus = .idle }
            showFinderMessage("I didn't get that. Try again.")
#if DEBUG
            finderVoice?.note("no transcript, cut short")
#endif
            return
        }
        startFinderRun(transcript, with: finderRunner)
    }

    @discardableResult
    private func startFinderRun(_ transcript: String, with finderRunner: FinderCommandRunner) -> UUID {
        cancelTranscribingWatchdog()
        // A Codex turn that is starting or winding down keeps its status.
        if !isAssistantTurnActive { runStatus = .working("Finder") }
        let id = UUID()
        let start = ContinuousClock.now
        let run = finderRunner.start(transcript)
#if DEBUG
        let utterance = finderVoice?.utterance
#endif
        finderRun = (id, Task { @MainActor in
            let outcome = await run.value
#if DEBUG
            noteEndOfVoiceRun(id, utterance: utterance, outcome: outcome)
#endif
            LoreleiDiagLog.log("finder: \(outcome.debugLabel) after \(start.duration(to: .now))")
            // Whatever replaced this run owns the UI now.
            guard finderRun?.id == id else { return }
            finderRun = nil
            if !isAssistantTurnActive { runStatus = .idle }
            if let message = outcome.message { showFinderMessage(message) }
        })
        return id
    }

    private func dropFinderRun() {
        finderRunner?.stop()
        guard finderRun != nil else { return }
        finderRun = nil
        if !isAssistantTurnActive { runStatus = .idle }
    }

    private func showFinderMessage(_ message: String) {
        if let presentFinderMessage {
            presentFinderMessage(message)
        } else {
            dictationHUD.show(message, durationSeconds: 3)
        }
    }

    func stopCurrentRun() {
        speechOutput.stopSpeaking()
        dropFinderRun()
        voiceSession?.stopWork()

        guard currentResponseTask != nil
            || pendingCodexAppServerApproval != nil
        else {
            return
        }

        LoreleiAnalytics.capture(.runStopped)

        // codex may already have written a tool call or an approval request
        // that it sends before it handles the interrupt. From this moment
        // the turn's binding answers not-current, so those are refused; the
        // run itself still ends, and shows as stopped, on turn/completed.
        responseTaskTracker.markCurrentStopped()
        cancelPendingCodexAppServerApprovalForStop()

        // Already stopping: Stop again, or Stop of a turn spoken meanwhile
        // that waits for the stopped one. Ask codex again; never restart it
        // for that. The first Stop's deadline still bounds the wait.
        if let stoppingTurn {
            showStoppingStatus()
            sendInterrupt(for: stoppingTurn)
            return
        }

        if let activeTurn,
           let liveCodexAppServerTransport,
           let codexAppServerExecutor,
           let task = currentResponseTask,
           let taskID = responseTaskTracker.currentTaskID,
           let selectionToken = activeTurnSelectionToken {
            // Speech after Stop starts a new turn instead of steering the
            // stopped one; that turn waits for this one to end.
            self.activeTurn = nil
            outstandingSteerTranscripts.removeAll()
            var stopping = StoppingTurn(
                taskID: taskID,
                selectionToken: selectionToken,
                task: task,
                threadID: activeTurn.threadID,
                turnID: activeTurn.turnID,
                transport: liveCodexAppServerTransport,
                executor: codexAppServerExecutor
            )
            stopping.escalation = Task { @MainActor [weak self, stopEscalationWait] in
                do {
                    try await stopEscalationWait()
                } catch {
                    return
                }
                await self?.escalateStop(taskID: taskID)
            }
            stoppingTurn = stopping
            showStoppingStatus()
            sendInterrupt(for: stopping)
            return
        }

        Task { @MainActor in
            await stopCurrentRunByInvalidatingSession()
        }
    }

    /// How long a stopped turn may take to end after Stop before Lorelei
    /// restarts codex to end it. codex answers turn/interrupt by aborting
    /// the model stream and the running tool, normally well under a second;
    /// five seconds also covers a slow tool teardown (a computer-use action
    /// finishing) without leaving the user on 'Stopping…' long enough to
    /// look hung. It matches the executor's own wait after its timeout's
    /// interrupt (`timeoutInterruptGraceSeconds`).
    static let stopEscalationDelay: Duration = .seconds(5)
    static let stoppingActivity = "Stopping…"

    /// A turn the user stopped that has not ended yet. codex was asked to
    /// interrupt it, and Lorelei waits for its turn/completed on the same
    /// connection instead of killing codex.
    private struct StoppingTurn {
        let taskID: UUID
        let selectionToken: UUID
        let task: Task<Void, Never>
        let threadID: String
        let turnID: String
        let transport: CodexAppServerTransporting
        let executor: CodexAppServerExecutor
        /// Restarts codex if the turn has not ended by the deadline.
        var escalation: Task<Void, Never>?
        var isEscalated = false

        /// Returns once the stopped turn ended and anything the deadline
        /// started has finished, so the next user of the connection never
        /// overlaps either.
        func drained() async {
            await task.value
            await escalation?.value
        }
    }

    private func showStoppingStatus() {
        runStatusIdleReturnTask?.cancel()
        runStatusIdleReturnTask = nil
        cancelTranscribingWatchdog()
        currentActivity = Self.stoppingActivity
        runStatus = .working(Self.stoppingActivity)
    }

    private func sendInterrupt(for stopping: StoppingTurn) {
        Task { @MainActor in
            do {
                let requestID = await stopping.executor.reserveInterruptRequestID()
                try await stopping.executor.sendInterruptRequest(
                    id: requestID,
                    threadID: stopping.threadID,
                    turnID: stopping.turnID,
                    transport: stopping.transport
                )
            } catch {
                await escalateStop(taskID: stopping.taskID)
            }
        }
    }

    /// The stopped turn did not end in time, or its interrupt could not be
    /// sent: restart codex, which ends the turn for certain.
    private func escalateStop(taskID: UUID) async {
        guard var stopping = stoppingTurn,
              stopping.taskID == taskID,
              !stopping.isEscalated
        else {
            return
        }
        stopping.isEscalated = true
        stoppingTurn = stopping
        LoreleiDiagLog.log("stop: stopped turn did not end; restarting codex")
        recordDebugEvent("Stopped turn did not end - restarting Codex")
        await stopping.executor.invalidateSession()
        stopping.task.cancel()
        finishRun(with: Self.stoppedResult, taskID: taskID, selectionToken: stopping.selectionToken)
    }

    /// Called when a response task ends: if it was the stopping turn, it no
    /// longer needs its deadline.
    private func endStoppingTurn(ifOwnedBy taskID: UUID) {
        guard let stoppingTurn, stoppingTurn.taskID == taskID else { return }
        stoppingTurn.escalation?.cancel()
        self.stoppingTurn = nil
    }

    func startNewChatSession() {
        createFreshSelectedSession()
    }

    func selectSession(agentID: UUID, projectID: UUID?) {
        do {
            _ = try agentProjectStore.select(agentID: agentID, projectID: projectID)
        } catch {
            selectionError = .selectionUnavailable
            recordDebugEvent("Session selection failed")
            return
        }
        beginSelectionEpoch()
        let abandonedWork = abandonCurrentWorkForSelectionChange()
        clearVisibleConversation()
        selectionError = nil
        startSelectionRestore(settling: abandonedWork)
    }

    func restoreSelectedConversation() {
        // A restore already running for this selection finishes the job.
        // A second one would read and prepend the same history again, and
        // turns spoken meanwhile already wait for the running one.
        guard currentRestoreID == nil else { return }
        startSelectionRestore(settling: nil)
    }

    private func startSelectionRestore(settling abandonedWork: AbandonedSessionWork?) {
        let restoreID = UUID()
        currentRestoreID = restoreID
        isRestoreOwed = false
        selectionRestoreTask = Task { @MainActor in
            if let abandonedWork {
                await settleAbandonedWork(abandonedWork)
            }
            await restoreSelectedConversationNow(restoreID: restoreID)
        }
    }

    func createFreshSelectedSession() {
        beginSelectionEpoch()
        let abandonedWork = abandonCurrentWorkForSelectionChange()
        clearVisibleConversation()
        selectionError = nil
        do {
            try agentProjectStore.clearSelectedSessionThreadID()
        } catch {
            selectionError = .selectionUnavailable
            recordDebugEvent("New session failed to clear the selected thread")
        }
        LoreleiAnalytics.capture(.newChatStarted)
        recordDebugEvent("New session started")
        Task { @MainActor in
            await settleAbandonedWork(abandonedWork)
        }
    }

    /// Submits text the user typed into the panel. Typed input is the same
    /// kind of user turn as a released push-to-talk transcript, so it takes
    /// the identical path: a new turn when idle, a steer while a turn runs.
    func submitTypedMessage(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        LoreleiAnalytics.capture(.typedMessageSent(
            characters: trimmed.count,
            wasEdited: false
        ))
        handleFinalTranscriptLocally(trimmed)
    }

    /// The entry the panel offers an edit affordance on: the most recent user
    /// message.
    var editableUserEntryID: UUID? {
        conversation.latestUserEntryID
    }

    /// Resends a corrected version of the latest user message.
    ///
    /// The Codex session cannot rewind, so this is always a fresh submission.
    /// What editing buys is panel hygiene: when nothing has answered the
    /// message yet, the visible entry is rewritten instead of leaving a
    /// near-duplicate pair behind. History still records both texts.
    func resubmitEditedUserEntry(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        LoreleiAnalytics.capture(.typedMessageSent(
            characters: trimmed.count,
            wasEdited: true
        ))
        if activeTurn == nil, conversation.replaceLatestUserEntryTextIfUnanswered(trimmed) {
            recordHistory(role: "user", text: trimmed)
            handleFinalTranscriptLocally(trimmed, appendUserEntry: false)
            return
        }
        handleFinalTranscriptLocally(trimmed)
    }

    static let stoppedResult = WorkspaceCommandResult(summary: "Stopped.", status: .failed)

    private func stopCurrentRunByInvalidatingSession() async {
        await invalidateLiveCodexAppServerSessionWhenReady()
        currentResponseTask?.cancel()
        activeTurn = nil
        outstandingSteerTranscripts.removeAll()
        cancelPendingCodexAppServerApprovalForStop()
        if let taskID = responseTaskTracker.currentTaskID {
            finishRun(
                with: Self.stoppedResult,
                taskID: taskID,
                selectionToken: currentSelectionToken
            )
        }
    }

#if DEBUG
    func simulateShortcutTransitionForTesting(_ transition: BuddyPushToTalkShortcut.ShortcutTransition) {
        switch transition {
        case .pressed:
            beginFinderTurnIfNeeded()
            setRunStatusListening()
            if !isOverlayVisible {
                overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
                isOverlayVisible = true
            }
        case .released:
            setRunStatusTranscribing()
            overlayWindowManager.hideOverlay()
            isOverlayVisible = false
        case .none:
            break
        }
    }

    func seedConversationEntryForTesting(role: ConversationEntry.Role, text: String) {
        conversation.append(role: role, text: text)
    }

    /// True from Stop until the stopped turn has ended.
    var hasStoppingTurnForTesting: Bool {
        stoppingTurn != nil
    }
#endif

    /// Routes final transcripts to Lorelei's current local workspace and Codex actions.
    private func handleFinalTranscriptLocally(_ transcript: String, appendUserEntry: Bool = true) {
        if let activeTurn,
           let liveCodexAppServerTransport,
           let codexAppServerExecutor {
            // The words belong to the session selected now. Taken inside the
            // task, a switch landing before it runs would hand them to the
            // new session as a turn there.
            let selectionToken = currentSelectionToken
            Task { @MainActor in
                let requestID = await codexAppServerExecutor.reserveSteerRequestID()
                // Stop (or the turn's end) can land while the ID is
                // reserved. The stopped turn will not act on the words, so
                // they start a new turn, which waits for the stopped one.
                guard isStillActiveTurn(activeTurn) else {
                    await codexAppServerExecutor.forgetSteerRequestID(requestID)
                    guard isCurrentSelection(selectionToken) else { return }
                    recordDebugEvent("Turn ended before the steer - starting a new turn")
                    routeFinalTranscriptAsNewTurn(transcript, appendUserEntry: appendUserEntry)
                    return
                }
                outstandingSteerTranscripts[requestID] = transcript
                do {
                    try await codexAppServerExecutor.sendSteerRequest(
                        id: requestID,
                        threadID: activeTurn.threadID,
                        expectedTurnID: activeTurn.turnID,
                        prompt: transcript,
                        transport: liveCodexAppServerTransport
                    )
                    guard isCurrentSelection(selectionToken) else { return }
                    // Stopped while the steer was on its way: the stopped
                    // turn will not act on it. Run the words as a new turn;
                    // an error answering the steer then finds no entry.
                    guard isStillActiveTurn(activeTurn) else {
                        outstandingSteerTranscripts.removeValue(forKey: requestID)
                        recordDebugEvent("Turn stopped while steering - starting a new turn")
                        routeFinalTranscriptAsNewTurn(transcript, appendUserEntry: appendUserEntry)
                        return
                    }
                    conversation.append(role: .user, text: "↪ \(transcript)")
                    recordHistory(role: "user", text: transcript)
                    LoreleiAnalytics.capture(.steerSent)
                    LoreleiAnalytics.capture(.dictationCompleted(
                        transcriptCharacters: transcript.count,
                        viaSteer: true
                    ))
                    // Close the streaming assistant entry so the reply to
                    // the steer opens a NEW entry below it - otherwise all
                    // deltas keep appending to the pre-steer bubble and the
                    // steered line visually sinks to the bottom of the log.
                    conversation.closeAssistantEntry()
                    recordDebugEvent("Steered: \(Self.conciseDebugLine(transcript))")
                    if pendingCodexAppServerApproval != nil {
                        runStatus = .needsApproval(pendingApprovalTitle ?? "Approval")
                    } else {
                        runStatus = .working(currentActivity ?? "Thinking…")
                    }
                } catch {
                    outstandingSteerTranscripts.removeValue(forKey: requestID)
                    guard isCurrentSelection(selectionToken) else { return }
                    LoreleiAnalytics.capture(.steerFailed)
                    recordDebugEvent("Steer failed - starting a new turn")
                    routeFinalTranscriptAsNewTurn(transcript, appendUserEntry: appendUserEntry)
                }
            }
            return
        }

        routeFinalTranscriptAsNewTurn(transcript, appendUserEntry: appendUserEntry)
    }

    /// Whether `turn` is still the turn speech steers: not stopped, not
    /// ended, and not replaced.
    private func isStillActiveTurn(_ turn: (threadID: String, turnID: String)) -> Bool {
        activeTurn?.threadID == turn.threadID && activeTurn?.turnID == turn.turnID
    }

    private func routeFinalTranscriptAsNewTurn(_ transcript: String, appendUserEntry: Bool = true) {
        // A stopped turn is left to end on its own (cancelling it would cut
        // the connection, and the new turn would pay a codex restart); the
        // new turn waits for it instead.
        let drainingTurn = stoppingTurn
        if drainingTurn?.taskID != responseTaskTracker.currentTaskID {
            currentResponseTask?.cancel()
        }
        dropFinderRun()
        _ = resolvePendingCodexAppServerApproval(.cancel)
        lastTranscript = transcript
        if appendUserEntry {
            conversation.append(role: .user, text: transcript)
            recordHistory(role: "user", text: transcript)
        }
        conversation.closeAssistantEntry()
        LoreleiAnalytics.capture(.dictationCompleted(
            transcriptCharacters: transcript.count,
            viaSteer: false
        ))
        recordDebugEvent("Transcript: \(Self.conciseDebugLine(transcript))")
        let action = commandRouter.route(transcript)
        recordDebugEvent("Route: \(action.debugLabel)")
        let taskID = responseTaskTracker.begin()
        let selectionToken = currentSelectionToken
        activeTurnSelectionToken = selectionToken
        // The selection's history read was cut short (Stop); read it again
        // first, so it lands above this turn instead of being lost.
        if isRestoreOwed {
            restoreSelectedConversation()
        }

        currentResponseTask = Task { @MainActor in
            defer {
                finishResponseTaskIfCurrent(taskID, selectionToken: selectionToken)
                endStoppingTurn(ifOwnedBy: taskID)
            }
            voiceState = .processing

            if case let .unsupported(message) = action {
                finishRun(
                    with: WorkspaceCommandResult(summary: message, status: .failed),
                    taskID: taskID,
                    selectionToken: selectionToken
                )
                return
            }

            // The stopped turn still owns the connection until it ends;
            // this turn runs on the same connection after it.
            if let drainingTurn {
                if isCurrentTurn(taskID: taskID, selectionToken: selectionToken) {
                    showStoppingStatus()
                }
                await drainingTurn.drained()
                guard !Task.isCancelled, mayTurnAct(taskID: taskID, selectionToken: selectionToken) else {
                    // Stopped while it waited: it never ran.
                    finishRun(with: Self.stoppedResult, taskID: taskID, selectionToken: selectionToken)
                    return
                }
            }

            beginRunStatus(taskID: taskID, selectionToken: selectionToken)

            // The selection's conversation restore runs first (see
            // selectionRestoreTask); the run already shows as working. A
            // restore started while this turn waits is waited for too.
            var awaitedRestore: Task<Void, Never>?
            while let pendingRestore = selectionRestoreTask, pendingRestore != awaitedRestore {
                await pendingRestore.value
                awaitedRestore = pendingRestore
                // Cancelled: replaced, or Stop already reported the run.
                guard !Task.isCancelled else { return }
                guard mayTurnAct(taskID: taskID, selectionToken: selectionToken) else {
                    // Stopped while it waited: it never runs.
                    finishRun(with: Self.stoppedResult, taskID: taskID, selectionToken: selectionToken)
                    return
                }
            }

            switch action {
            case .codexReadOnly(let prompt):
                let result = await runCodexAppServerTurn(
                    prompt: CodexTurnPrompt(userText: prompt),
                    sandboxPolicy: "readOnly",
                    taskID: taskID,
                    selectionToken: selectionToken
                )
                guard !Task.isCancelled else { return }

                finishRun(with: result, taskID: taskID, selectionToken: selectionToken)
                return
            case .codexWorkspaceWrite(let prompt):
                // Edits belong to a Project. General has no folder of its
                // own, and its Codex thread runs in the home folder, which
                // must never become writable through a voice command.
                guard selectedProject != nil else {
                    finishRun(
                        with: WorkspaceCommandResult(
                            summary: WorkspaceCommandExecutor.projectRequiredSummary,
                            status: .missingWorkspace
                        ),
                        taskID: taskID,
                        selectionToken: selectionToken
                    )
                    return
                }
                let result = await runCodexAppServerTurn(
                    prompt: CodexPromptBuilder.workspaceWritePrompt(for: prompt),
                    sandboxPolicy: "workspaceWrite",
                    taskID: taskID,
                    selectionToken: selectionToken
                )
                guard !Task.isCancelled else { return }

                finishRun(with: result, taskID: taskID, selectionToken: selectionToken)
                return
            case .codexDesktopAction(let prompt):
                let result = await runCodexAppServerDesktopAction(
                    prompt: prompt,
                    taskID: taskID,
                    selectionToken: selectionToken
                )
                guard !Task.isCancelled else { return }

                finishRun(with: result, taskID: taskID, selectionToken: selectionToken)
                return
            case .codexScreen(let prompt):
                let ask = currentAskSelection()
                let result: WorkspaceCommandResult
                if let selection = DictationEditSplicePlanner.usableSnapshot(ask.snapshot) {
                    recordDebugEvent("Selection question (\(selection.text.count) chars)")
                    result = await runCodexSelectionQuestion(
                        question: prompt,
                        selection: selection,
                        appName: ask.appName,
                        taskID: taskID,
                        selectionToken: selectionToken
                    )
                } else if let codexScreenRequestOverride {
                    result = await codexScreenRequestOverride(prompt)
                } else {
                    result = await runCodexScreenRequest(
                        prompt,
                        taskID: taskID,
                        selectionToken: selectionToken
                    )
                }
                guard !Task.isCancelled else { return }

                finishRun(with: result, taskID: taskID, selectionToken: selectionToken)
                return
            case .gitStatus, .gitDiff, .runTests, .unsupported:
                break
            }

            // Workspace commands run in the selected session's Project
            // folder; General has none, and the executor says so.
            let result = await workspaceCommandExecutor.run(
                action,
                workspacePath: selectedProject?.directoryPath
            )
            guard !Task.isCancelled else { return }

            finishRun(with: result, taskID: taskID, selectionToken: selectionToken)
        }
    }

    private func requestCodexAppServerApproval(
        _ request: CodexAppServerApprovalRequest
    ) async -> CodexAppServerApprovalDecision {
        guard let selectionToken = activeTurnSelectionToken,
              selectionToken == currentSelectionToken,
              let taskID = responseTaskTracker.currentTaskID,
              !responseTaskTracker.isStopped(taskID)
        else {
            return .cancel
        }

        return await withCheckedContinuation { continuation in
            guard activeTurnSelectionToken == selectionToken,
                  currentSelectionToken == selectionToken
            else {
                continuation.resume(returning: .cancel)
                return
            }
            _ = resolvePendingCodexAppServerApproval(.cancel)
            pendingCodexAppServerApproval = continuation
            pendingApprovalTitle = request.title
            runStatusIdleReturnTask?.cancel()
            runStatusIdleReturnTask = nil
            runStatus = .needsApproval(request.title)
            LoreleiAnalytics.capture(.approvalRequested)
            recordDebugEvent("Waiting for App Server approval: \(request.title)")
            updateLatestResultSummary(request.detail)
            audioFeedback.play(.approvalRequested, spokenSummary: nil)
        }
    }

    private func resolvePendingCodexAppServerApproval(_ decision: CodexAppServerApprovalDecision) -> Bool {
        guard let continuation = pendingCodexAppServerApproval else { return false }
        pendingCodexAppServerApproval = nil
        pendingApprovalTitle = nil
        if let activeTurnSelectionToken, isCurrentSelection(activeTurnSelectionToken) {
            runStatus = .working(currentActivity ?? "Thinking…")
        }
        switch decision {
        case .accept:
            recordDebugEvent("App Server approval accepted")
        case .cancel:
            recordDebugEvent("App Server approval cancelled")
        }
        LoreleiAnalytics.capture(.approvalResolved(accepted: decision == .accept))
        continuation.resume(returning: decision)
        return true
    }

    private func cancelPendingCodexAppServerApprovalForStop() {
        guard let continuation = pendingCodexAppServerApproval else { return }
        pendingCodexAppServerApproval = nil
        pendingApprovalTitle = nil
        recordDebugEvent("App Server approval cancelled")
        continuation.resume(returning: .cancel)
    }

    private func terminateLiveCodexAppServerTransportWhenReady() async {
        for _ in 0..<20 {
            if let transport = liveCodexAppServerTransport {
                await transport.terminate()
                liveCodexAppServerTransport = nil
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func invalidateLiveCodexAppServerSessionWhenReady() async {
        if let codexAppServerExecutor {
            await codexAppServerExecutor.invalidateSession()
            liveCodexAppServerTransport = nil
            return
        }

        await terminateLiveCodexAppServerTransportWhenReady()
    }

    private func runCodexAppServerDesktopAction(
        prompt: String,
        taskID: UUID,
        selectionToken: UUID
    ) async -> WorkspaceCommandResult {
        let located = Self.locatedComputerUseInstallation(
            override: computerUseInstallationOverride
        )
        let installation = resolvedComputerUseInstallation()
        if located != nil, installation == nil {
            LoreleiDiagLog.log("computerUse: gated - host app not running")
            dictationHUD.show("Computer Use off - Codex app is not running")
        }
        let appServerPrompt = CodexPromptBuilder.desktopActionPrompt(
            for: prompt,
            computerUseAvailable: installation != nil
        )
        guard let prepared = prepareCodexAppServerTurn(selectionToken: selectionToken) else {
            return cancelledOrUnavailableTurnResult(selectionToken: selectionToken)
        }
        recordDebugEvent("Codex App Server desktop action started")
        recordDebugEvent("Codex App Server cwd: \(prepared.target.cwd)")
        LoreleiAnalytics.capture(.turnStarted(
            sandboxPolicy: installation != nil ? "desktopActionComputerUse" : "desktopAction"
        ))
        let turnStartedAt = Date()
        let extraInput: [CodexAppServerTurnInputItem] = installation.map {
            [.skill(name: ComputerUsePluginLocator.skillName, path: $0.skillPath)]
        } ?? []

        let result = await withDesktopActionOverlayHidden {
            if let codexAppServerDesktopActionRunner = self.codexAppServerDesktopActionRunner {
                return await codexAppServerDesktopActionRunner(appServerPrompt.text, prepared.target.cwd)
            }

            return await self.performCodexAppServerTurn(
                prompt: appServerPrompt,
                capture: prepared.capture,
                target: prepared.target,
                sandboxPolicy: "readOnly",
                extraInput: extraInput,
                removeLocalImageInputsAfterRun: false,
                taskID: taskID,
                selectionToken: selectionToken
            )
        }

        LoreleiAnalytics.capture(.turnCompleted(
            success: result.status == .succeeded,
            durationSeconds: Date().timeIntervalSince(turnStartedAt)
        ))
        return result
    }

    private func runCodexAppServerTurn(
        prompt: CodexTurnPrompt,
        sandboxPolicy: String,
        extraInput: [CodexAppServerTurnInputItem] = [],
        removeLocalImageInputsAfterRun: Bool = false,
        taskID: UUID,
        selectionToken: UUID
    ) async -> WorkspaceCommandResult {
        guard let prepared = prepareCodexAppServerTurn(selectionToken: selectionToken) else {
            return cancelledOrUnavailableTurnResult(selectionToken: selectionToken)
        }
        recordDebugEvent("Codex App Server turn started")
        recordDebugEvent("Codex App Server cwd: \(prepared.target.cwd)")
        LoreleiAnalytics.capture(.turnStarted(sandboxPolicy: sandboxPolicy))
        let turnStartedAt = Date()

        let result = await withDesktopActionOverlayHidden {
            await self.performCodexAppServerTurn(
                prompt: prompt,
                capture: prepared.capture,
                target: prepared.target,
                sandboxPolicy: sandboxPolicy,
                extraInput: extraInput,
                removeLocalImageInputsAfterRun: removeLocalImageInputsAfterRun,
                taskID: taskID,
                selectionToken: selectionToken
            )
        }

        LoreleiAnalytics.capture(.turnCompleted(
            success: result.status == .succeeded,
            durationSeconds: Date().timeIntervalSince(turnStartedAt)
        ))
        return result
    }

    private func sharedCodexAppServerExecutor() -> CodexAppServerExecutor {
        if let codexAppServerExecutor {
            return codexAppServerExecutor
        }

        let foregroundTool = CodexAppServerDesktopForegroundTool()
        let dynamicToolSpecsResolver = {
            [CodexAppServerDesktopForegroundTool.spec]
                + CodexAppServerDesktopToolSuite.toolSpecs()
        }
        let installationOverride = computerUseInstallationOverride
        let isChatGPTRunning = self.isChatGPTRunning
        // Known limit: codex runs the computer-use MCP server itself and
        // calls it directly, so those calls never pass through the turn
        // binding that gates Lorelei's own dynamic tools and approvals. A
        // stopped or abandoned turn can keep using it until codex handles
        // the interrupt (or Lorelei restarts codex). Only the approvals
        // codex asks Lorelei for are gated.
        let configOverridesResolver: @Sendable () -> [String: Any] = {
            guard let computerUseInstallation = Self.resolveComputerUseInstallation(
                override: installationOverride,
                isChatGPTRunning: isChatGPTRunning
            ) else {
                return [:]
            }
            return [
                "mcp_servers": [
                    "computer-use": [
                        "command": computerUseInstallation.mcpBinaryPath,
                        "args": ["mcp"],
                        "cwd": computerUseInstallation.pluginRootPath,
                        "enabled": true
                    ]
                ]
            ]
        }
        let dynamicToolHandler: CodexAppServerDynamicToolHandler = { [weak self] request, isTurnCurrent in
            if request.namespace == CodexAppServerDesktopForegroundTool.spec.namespace,
               request.tool == CodexAppServerDesktopForegroundTool.spec.name {
                return await foregroundTool.handle(request, isTurnCurrent: isTurnCurrent)
            }
            guard let self else {
                return CodexAppServerDynamicToolCallResult(
                    success: false,
                    contentText: "CompanionManager is no longer available for desktop tool handling."
                )
            }
            return await CodexAppServerDesktopToolSuite.handle(
                request,
                executor: self.sharedDesktopActionExecutor(),
                isTurnCurrent: isTurnCurrent
            )
        }
        let traceHandler: CodexAppServerTraceHandler = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.recordDebugEvent("App Server: \(event.logLine)")
            }
        }
        let transportReadyHandler: @Sendable (CodexAppServerTransporting) -> Void = { [weak self] transport in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let token = self.activeTurnSelectionToken,
                      self.isCurrentSelection(token)
                else { return }
                self.liveCodexAppServerTransport = transport
            }
        }
        let lifecycleHandler: CodexAppServerSessionLifecycleHandler = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.recordDebugEvent("App Server: \(event.logLine)")
            }
        }
        let approvalHandler: (CodexAppServerApprovalRequest) async -> CodexAppServerApprovalDecision = { [weak self] request in
            guard let self else { return .cancel }
            return await self.requestCodexAppServerApproval(request)
        }
        let executor: CodexAppServerExecutor
        if let codexAppServerTransportFactory {
            executor = CodexAppServerExecutor(
                makeTransport: codexAppServerTransportFactory,
                dynamicToolSpecsResolver: dynamicToolSpecsResolver,
                configOverridesResolver: configOverridesResolver,
                dynamicToolHandler: dynamicToolHandler,
                traceHandler: traceHandler,
                onTransportReady: transportReadyHandler,
                onSessionLifecycleEvent: lifecycleHandler,
                approvalHandler: approvalHandler
            )
        } else {
            executor = CodexAppServerExecutor(
                dynamicToolSpecsResolver: dynamicToolSpecsResolver,
                configOverridesResolver: configOverridesResolver,
                dynamicToolHandler: dynamicToolHandler,
                traceHandler: traceHandler,
                onTransportReady: transportReadyHandler,
                onSessionLifecycleEvent: lifecycleHandler,
                approvalHandler: approvalHandler
            )
        }
        codexAppServerExecutor = executor
        return executor
    }

    private func resolvedComputerUseInstallation() -> ComputerUsePluginInstallation? {
        Self.resolveComputerUseInstallation(
            override: computerUseInstallationOverride,
            isChatGPTRunning: isChatGPTRunning
        )
    }

    private nonisolated static func locatedComputerUseInstallation(
        override: ComputerUsePluginInstallation??
    ) -> ComputerUsePluginInstallation? {
        if let override {
            return override
        }
        guard !UserDefaults.standard.bool(forKey: "LoreleiComputerUseDisabled") else {
            return nil
        }
        return ComputerUsePluginLocator.locate(
            baseDirectory: ComputerUsePluginLocator.defaultBaseDirectory()
        )
    }

    private nonisolated static func resolveComputerUseInstallation(
        override: ComputerUsePluginInstallation??,
        isChatGPTRunning: @Sendable () -> Bool
    ) -> ComputerUsePluginInstallation? {
        guard let installation = locatedComputerUseInstallation(override: override) else {
            return nil
        }
        guard isChatGPTRunning() else { return nil }
        return installation
    }

    private func sharedDesktopActionExecutor() -> any DesktopActionExecuting {
        if let desktopActionExecutorOverride {
            return desktopActionExecutorOverride
        }
        if let axDesktopActionExecutor {
            return axDesktopActionExecutor
        }
        let executor = AXDesktopActionExecutor()
        let orbManager = loreleiCursorOrbManager ?? LoreleiCursorOrbManager()
        loreleiCursorOrbManager = orbManager
        executor.visualizer = orbManager
        axDesktopActionExecutor = executor
        return executor
    }

    private func withDesktopActionOverlayHidden(
        _ operation: @escaping @MainActor () async -> WorkspaceCommandResult
    ) async -> WorkspaceCommandResult {
        if isOverlayVisible {
            overlayWindowManager.hideOverlay()
            isOverlayVisible = false
        }

        return await operation()
    }

    private func recordDebugEvent(_ line: String) {
        debugLog.append(line)
    }

    private func setRunStatusListening() {
        runStatusIdleReturnTask?.cancel()
        runStatusIdleReturnTask = nil
        cancelTranscribingWatchdog()
        let shouldPlayCue = runStatus != .listening && !isFinderTurn
        runStatus = .listening
        if shouldPlayCue {
            audioFeedback.play(.listeningStarted, spokenSummary: nil)
        }
    }

    private func setRunStatusTranscribing() {
        runStatusIdleReturnTask?.cancel()
        runStatusIdleReturnTask = nil
        let shouldPlayCue = runStatus != .transcribing && !isFinderTurn
        runStatus = .transcribing
        if shouldPlayCue {
            audioFeedback.play(.listeningEnded, spokenSummary: nil)
        }
        armTranscribingWatchdog()
    }

    private func beginSystemDictationListening() {
        // Defense in depth: never steal an in-flight command turn's status.
        guard currentResponseTask == nil, pendingCodexAppServerApproval == nil else { return }
        ownsSystemDictationRunStatus = true
        isFinderTurn = false
        setRunStatusListening()
    }

    /// Post-release dictation progress: STT finalize, Codex cleanup, insert.
    /// Uses `.working` so the face stays clearly busy (not sad-looking).
    private func beginSystemDictationProcessing() {
        guard ownsSystemDictationRunStatus else { return }
        runStatusIdleReturnTask?.cancel()
        runStatusIdleReturnTask = nil
        cancelTranscribingWatchdog()
        let shouldPlayCue = runStatus == .listening
        currentActivity = "Dictating…"
        runStatus = .working("Dictating…")
        if shouldPlayCue {
            audioFeedback.play(.listeningEnded, spokenSummary: nil)
        }
    }

    /// Clears listening/processing UI after system dictation finishes
    /// (insert, clipboard fallback, silence, or cancelled start). Does not
    /// clear an unrelated command-turn `.working` status.
    private func endSystemDictationRunStatus() {
        guard ownsSystemDictationRunStatus else { return }
        ownsSystemDictationRunStatus = false
        runStatusIdleReturnTask?.cancel()
        runStatusIdleReturnTask = nil
        cancelTranscribingWatchdog()
        currentActivity = nil
        switch runStatus {
        case .listening, .transcribing:
            runStatus = .idle
        case .working(let activity) where activity == "Dictating…":
            runStatus = .idle
        case .working:
            // Another activity string means a command turn took over mid-flight.
            break
        default:
            break
        }
    }

    /// Returns the toolbar to idle when a transcribe never produces a turn -
    /// e.g. a silent hold, or an input device that delivers no audio - so the
    /// status does not stay stuck on "Transcribing...". A real transcript
    /// starts a turn (moving runStatus to .working) well before this fires,
    /// and the guard keeps it from disturbing a running or steered turn.
    private func armTranscribingWatchdog() {
        transcribingWatchdogTask?.cancel()
        transcribingWatchdogTask = Task { @MainActor [weak self, transcribingWatchdogDelay] in
            try? await Task.sleep(for: transcribingWatchdogDelay)
            guard let self, !Task.isCancelled else { return }
            guard self.currentResponseTask == nil,
                  self.activeTurn == nil,
                  self.runStatus == .transcribing else { return }
            self.runStatus = .idle
        }
    }

    private func cancelTranscribingWatchdog() {
        transcribingWatchdogTask?.cancel()
        transcribingWatchdogTask = nil
    }

    private func beginRunStatus(taskID: UUID, selectionToken: UUID) {
        guard isCurrentTurn(taskID: taskID, selectionToken: selectionToken) else { return }
        runStatusIdleReturnTask?.cancel()
        runStatusIdleReturnTask = nil
        cancelTranscribingWatchdog()
        streamText = ""
        conversation.closeAssistantEntry()
        currentActivity = nil
        runStatus = .working("Thinking…")
    }

    /// Applies progress for the current turn. The turn's binding only
    /// delivers progress while `mayTurnAct` holds for it, so a late event
    /// from an abandoned or stopped turn never reaches this point.
    private func handleCodexAppServerProgress(_ progress: CodexAppServerTurnProgress) {
        switch progress {
        case .turnStarted(let threadID, let turnID):
            activeTurn = (threadID: threadID, turnID: turnID)
        case .turnEnded:
            activeTurn = nil
            outstandingSteerTranscripts.removeAll()
        case .steerFailed(let requestID, _):
            guard let transcript = outstandingSteerTranscripts.removeValue(forKey: requestID) else {
                return
            }
            LoreleiAnalytics.capture(.steerFailed)
            recordDebugEvent("Steer failed - starting a new turn")
            routeFinalTranscriptAsNewTurn(transcript, appendUserEntry: false)
        case .agentMessageDelta(let delta):
            streamText += delta
            conversation.appendAssistantDelta(delta)
        case .toolCallStarted(let name):
            currentActivity = name
            runStatus = .working(name)
        case .toolCallCompleted(let name, _):
            if currentActivity == name {
                currentActivity = nil
            }
        }
    }

    private func finishRun(
        with result: WorkspaceCommandResult,
        taskID: UUID,
        selectionToken: UUID
    ) {
        guard isCurrentTurn(taskID: taskID, selectionToken: selectionToken) else { return }
        // However a stopped turn ends - interrupted, cancelled before its
        // prompt was sent, or cut - the user sees that it stopped.
        let result = responseTaskTracker.isStopped(taskID) ? Self.stoppedResult : result
        updateLatestResultSummary(result.summary)
        // The final summary is the whole turn's streamed text. When the log
        // was split by a steer, rewriting the (post-steer) entry with the
        // full turn text would duplicate everything above the split - if
        // the streamed deltas already cover the summary, leave the log as
        // rendered and only write summaries that add information (failures,
        // tool-only turns without deltas).
        if streamText.trimmingCharacters(in: .whitespacesAndNewlines)
            != result.summary.trimmingCharacters(in: .whitespacesAndNewlines) {
            conversation.updateAssistantEntry(text: result.summary)
        }
        recordHistory(role: "assistant", text: result.summary)
        let succeeded = result.status == .succeeded
        finishRunStatus(success: succeeded)
        audioFeedback.play(succeeded ? .runSucceeded : .runFailed, spokenSummary: result.summary)
    }

    private func recordHistory(role: String, text: String) {
        guard historyEnabled() else {
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        historyRecorder(role, trimmed)
    }

    private func finishRunStatus(success: Bool) {
        runStatusIdleReturnTask?.cancel()
        cancelTranscribingWatchdog()
        currentActivity = nil
        runStatus = .finished(success: success)
        let selectionToken = currentSelectionToken
        runStatusIdleReturnTask = Task { @MainActor [runStatusIdleReturnDelay] in
            do {
                try await Task.sleep(for: runStatusIdleReturnDelay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            guard self.isCurrentSelection(selectionToken) else { return }
            runStatus = .idle
            streamText = ""
        }
    }

    private static func conciseDebugLine(_ line: String, maxCharacters: Int = 240) -> String {
        let flattened = line
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard flattened.count > maxCharacters else { return flattened }
        let endIndex = flattened.index(flattened.startIndex, offsetBy: maxCharacters)
        return "\(flattened[..<endIndex])..."
    }

    /// The General session has no Project, so it has no workspace. Its
    /// Codex thread runs in the home folder: it always exists, it is where
    /// the codex app-server process itself runs, and General turns are
    /// desktop and question work, not repository work. Workspace-only
    /// commands (git status, diff, tests) ask for a project instead.
    nonisolated static var generalSessionWorkingDirectory: String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    private func finishResponseTaskIfCurrent(_ taskID: UUID, selectionToken: UUID) {
        guard responseTaskTracker.finishIfCurrent(taskID) else { return }
        voiceState = .idle
        currentResponseTask = nil
        if isCurrentSelection(selectionToken) {
            liveCodexAppServerTransport = nil
            activeTurn = nil
            outstandingSteerTranscripts.removeAll()
        }
    }

    private func currentAskSelection() -> (snapshot: DictationSelectionSnapshot?, appName: String?) {
        if let askSelectionProvider {
            return askSelectionProvider()
        }
        guard let app = NSWorkspace.shared.frontmostApplication else { return (nil, nil) }
        return (
            askSelectionEditor.readSelection(targetProcessID: app.processIdentifier),
            app.localizedName
        )
    }

    private func runCodexSelectionQuestion(
        question: String,
        selection: DictationSelectionSnapshot,
        appName: String?,
        taskID: UUID,
        selectionToken: UUID
    ) async -> WorkspaceCommandResult {
        LoreleiDiagLog.log(
            "askSelection: turn begin questionChars=\(question.count) selectedChars=\(selection.text.count)"
        )
        return await runCodexAppServerTurn(
            prompt: CodexPromptBuilder.selectionQuestionPrompt(
                question: question,
                selectedText: selection.text,
                appName: appName
            ),
            sandboxPolicy: "readOnly",
            taskID: taskID,
            selectionToken: selectionToken
        )
    }

    private func runCodexScreenRequest(
        _ prompt: String,
        taskID: UUID,
        selectionToken: UUID
    ) async -> WorkspaceCommandResult {
        let runner = CodexScreenContextRequestRunner()
        return await runner.run(
            prompt: prompt,
            runTurn: { [weak self] prompt, imagePath in
                guard let self else {
                    return WorkspaceCommandResult(summary: "CompanionManager is no longer available.", status: .failed)
                }
                return await self.runCodexAppServerTurn(
                    prompt: CodexTurnPrompt(userText: prompt),
                    sandboxPolicy: "readOnly",
                    extraInput: [.localImage(path: imagePath)],
                    removeLocalImageInputsAfterRun: true,
                    taskID: taskID,
                    selectionToken: selectionToken
                )
            }
        )
    }

    private func isCurrentSelection(_ token: UUID) -> Bool {
        token == currentSelectionToken
    }

    private func isCurrentTurn(taskID: UUID, selectionToken: UUID) -> Bool {
        responseTaskTracker.currentTaskID == taskID && selectionToken == currentSelectionToken
    }

    /// Whether the turn may still act: drive the desktop, ask the user for
    /// an approval, or show progress. A stopped turn is still current (its
    /// run ends and reports) but may no longer act.
    private func mayTurnAct(taskID: UUID, selectionToken: UUID) -> Bool {
        isCurrentTurn(taskID: taskID, selectionToken: selectionToken)
            && !responseTaskTracker.isStopped(taskID)
    }

    private func shouldPersistStartedThreadID(
        for capture: AgentProjectSessionController.AgentProjectSessionCapture,
        taskID: UUID,
        selectionToken: UUID
    ) -> Bool {
        if isCurrentTurn(taskID: taskID, selectionToken: selectionToken) {
            return true
        }
        guard let selectedSessionID = selectedSession?.id else {
            return false
        }
        return selectedSessionID != capture.session.id
    }

    private func beginSelectionEpoch() {
        currentSelectionToken = UUID()
        activeTurnSelectionToken = nil
        selectionRestoreTask?.cancel()
        selectionRestoreTask = nil
        currentRestoreID = nil
        isSelectionLoading = false
        isRestoreOwed = false
    }

    private func clearVisibleConversation() {
        conversation.removeAll()
        streamText = ""
        currentActivity = nil
        latestResultSummary = nil
        runStatus = .idle
    }

    private struct AbandonedSessionWork {
        let task: Task<Void, Never>?
        let turn: (threadID: String, turnID: String)?
        let transport: CodexAppServerTransporting?
        let executor: CodexAppServerExecutor?
    }

    private func abandonCurrentWorkForSelectionChange() -> AbandonedSessionWork {
        let abandonedWork = AbandonedSessionWork(
            task: currentResponseTask,
            turn: activeTurn,
            transport: liveCodexAppServerTransport,
            executor: codexAppServerExecutor
        )
        dropFinderRun()
        currentResponseTask?.cancel()
        currentResponseTask = nil
        activeTurn = nil
        liveCodexAppServerTransport = nil
        cancelPendingCodexAppServerApprovalForStop()
        runStatusIdleReturnTask?.cancel()
        runStatusIdleReturnTask = nil
        cancelTranscribingWatchdog()
        outstandingSteerTranscripts.removeAll()
        currentActivity = nil
        pendingApprovalTitle = nil
        return abandonedWork
    }

    private func settleAbandonedWork(_ abandonedWork: AbandonedSessionWork) async {
        if let turn = abandonedWork.turn,
           let transport = abandonedWork.transport,
           let executor = abandonedWork.executor {
            do {
                let requestID = await executor.reserveInterruptRequestID()
                try await executor.sendInterruptRequest(
                    id: requestID,
                    threadID: turn.threadID,
                    turnID: turn.turnID,
                    transport: transport
                )
            } catch {
                recordDebugEvent("Selection change interrupt failed")
            }
        }
        await abandonedWork.task?.value
    }

    private func restoreSelectedConversationNow(restoreID: UUID) async {
        defer {
            if currentRestoreID == restoreID {
                currentRestoreID = nil
                isSelectionLoading = false
            }
        }
        guard !Task.isCancelled, currentRestoreID == restoreID else { return }
        isSelectionLoading = true
        selectionError = nil

        let capture: AgentProjectSessionController.AgentProjectSessionCapture
        let target: CodexAppServerThreadTarget
        do {
            capture = try agentProjectSessionController.captureSelectedSession()
            target = try agentProjectSessionController.threadTarget(for: capture)
        } catch AgentProjectSessionController.Error.projectDirectoryUnavailable(let path) {
            selectionError = .projectDirectoryUnavailable(path: path)
            return
        } catch {
            selectionError = .selectionUnavailable
            return
        }

        guard let threadID = target.threadID, !threadID.isEmpty else {
            return
        }

        do {
            let entries = try await sharedCodexAppServerExecutor().loadConversation(target: target)
            guard currentRestoreID == restoreID else { return }
            applyRestoredConversation(entries)
        } catch is CancellationError {
            return
        } catch CodexAppServerConversationReadError.interrupted {
            guard currentRestoreID == restoreID else { return }
            isRestoreOwed = true
            recordDebugEvent("Conversation restore interrupted - it runs again before the next turn")
        } catch {
            guard currentRestoreID == restoreID else { return }
            selectionError = .conversationUnavailable
            recordDebugEvent("Failed to restore selected conversation")
        }
    }

    /// Puts the restored history above whatever the user added since the
    /// selection changed (the log is cleared on every selection change, and
    /// turns wait for the restore, so everything already in the log is newer).
    private func applyRestoredConversation(_ entries: [CodexPersistedConversationEntry]) {
        conversation.prependRestoredEntries(
            entries.map { entry in
                (
                    role: entry.role == .user ? ConversationEntry.Role.user : .assistant,
                    text: entry.text
                )
            }
        )
    }

    private func prepareCodexAppServerTurn(
        selectionToken: UUID
    ) -> (capture: AgentProjectSessionController.AgentProjectSessionCapture, target: CodexAppServerThreadTarget)? {
        guard isCurrentSelection(selectionToken) else {
            return nil
        }

        do {
            let capture = try agentProjectSessionController.captureSelectedSession()
            let target = try agentProjectSessionController.threadTarget(for: capture)
            guard isCurrentSelection(selectionToken) else {
                return nil
            }
            return (capture, target)
        } catch AgentProjectSessionController.Error.projectDirectoryUnavailable(let path) {
            if isCurrentSelection(selectionToken) {
                selectionError = .projectDirectoryUnavailable(path: path)
            }
            return nil
        } catch {
            if isCurrentSelection(selectionToken) {
                selectionError = .selectionUnavailable
            }
            return nil
        }
    }

    private func cancelledOrUnavailableTurnResult(selectionToken: UUID) -> WorkspaceCommandResult {
        if !isCurrentSelection(selectionToken) {
            return WorkspaceCommandResult(summary: "Codex App Server command cancelled.", status: .cancelled)
        }
        if case .projectDirectoryUnavailable(let path) = selectionError {
            return WorkspaceCommandResult(
                summary: "Project directory is unavailable: \(path)",
                status: .failed
            )
        }
        return WorkspaceCommandResult(
            summary: "Selected session is unavailable.",
            status: .failed
        )
    }

    static let unresumableConversationNotice =
        "I couldn't reopen this session's earlier conversation, so this starts a new one."

    private func performCodexAppServerTurn(
        prompt: CodexTurnPrompt,
        capture: AgentProjectSessionController.AgentProjectSessionCapture,
        target: CodexAppServerThreadTarget,
        sandboxPolicy: String,
        extraInput: [CodexAppServerTurnInputItem],
        removeLocalImageInputsAfterRun: Bool,
        taskID: UUID,
        selectionToken: UUID
    ) async -> WorkspaceCommandResult {
        // The manager owns the image files: a turn whose stored thread is
        // rejected is retried with the same input.
        defer {
            if removeLocalImageInputsAfterRun {
                for case .localImage(let path) in extraInput {
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
        }
        guard mayTurnAct(taskID: taskID, selectionToken: selectionToken) else {
            return WorkspaceCommandResult(summary: "Codex App Server command cancelled.", status: .cancelled)
        }

        // The thread the session should end up with is the one the turn ran
        // on. Each started thread replaces the one before it - the stored
        // thread (or none), a fresh thread after the stored one was
        // rejected, then the thread a dead-session retry started - but only
        // while the session still holds the thread this turn last saved.
        let savedThread = SavedThreadRecord(threadID: target.threadID)
        let persistStartedThreadID: @MainActor (String) throws -> Void = { [agentProjectSessionController] threadID in
            if try agentProjectSessionController.saveStartedThreadID(
                threadID,
                replacing: savedThread.threadID,
                for: capture
            ) {
                savedThread.threadID = threadID
            }
        }

        let outcome = await runCodexAppServerTurnOnce(
            prompt: prompt,
            target: target,
            sandboxPolicy: sandboxPolicy,
            extraInput: extraInput,
            taskID: taskID,
            selectionToken: selectionToken,
            persistStartedThreadID: persistStartedThreadID,
            capture: capture
        )
        // A turn stopped or replaced meanwhile starts no fresh thread.
        guard case .storedThreadUnavailable(let failure) = outcome,
              target.threadID != nil,
              !Task.isCancelled,
              mayTurnAct(taskID: taskID, selectionToken: selectionToken)
        else {
            return outcome.result
        }

        // The session's stored thread is gone (thread/resume rejected it).
        // Start a fresh thread for this turn, once, and say so.
        let freshCapture = agentProjectSessionController.captureForFreshThread(replacing: capture)
        let freshTarget: CodexAppServerThreadTarget
        do {
            freshTarget = try agentProjectSessionController.threadTarget(for: freshCapture)
        } catch {
            return failure
        }
        LoreleiDiagLog.log("agents: stored thread could not be resumed; starting a new thread")
        recordDebugEvent("Stored conversation could not be resumed - starting a new one")
        conversation.append(role: .assistant, text: Self.unresumableConversationNotice)
        conversation.closeAssistantEntry()
        if selectionError == .conversationUnavailable {
            selectionError = nil
        }
        return await runCodexAppServerTurnOnce(
            prompt: prompt,
            target: freshTarget,
            sandboxPolicy: sandboxPolicy,
            extraInput: extraInput,
            taskID: taskID,
            selectionToken: selectionToken,
            persistStartedThreadID: persistStartedThreadID,
            capture: capture
        ).result
    }

    private func runCodexAppServerTurnOnce(
        prompt: CodexTurnPrompt,
        target: CodexAppServerThreadTarget,
        sandboxPolicy: String,
        extraInput: [CodexAppServerTurnInputItem],
        taskID: UUID,
        selectionToken: UUID,
        persistStartedThreadID: @escaping @MainActor (String) throws -> Void,
        capture: AgentProjectSessionController.AgentProjectSessionCapture
    ) async -> CodexAppServerTurnOutcome {
        let executor = sharedCodexAppServerExecutor()
        let dynamicTools = [CodexAppServerDesktopForegroundTool.spec]
            + CodexAppServerDesktopToolSuite.toolSpecs()
        return await executor.runTurn(
            prompt: prompt,
            target: target,
            dynamicTools: dynamicTools,
            sandboxPolicy: sandboxPolicy,
            extraInput: extraInput,
            binding: CodexAppServerTurnBinding(
                isCurrent: { [weak self] in
                    self?.mayTurnAct(taskID: taskID, selectionToken: selectionToken) ?? false
                },
                onProgress: { [weak self] progress in
                    self?.handleCodexAppServerProgress(progress)
                }
            ),
            // Runs on the main actor in the order the threads start, so a
            // retry's thread is always saved after the one it replaces.
            onThreadStarted: { [weak self] threadID in
                guard let self else { return }
                guard self.shouldPersistStartedThreadID(
                    for: capture,
                    taskID: taskID,
                    selectionToken: selectionToken
                ) else { return }
                do {
                    try persistStartedThreadID(threadID)
                } catch {
                    LoreleiDiagLog.log("agents: failed to save the session's thread \(error)")
                    self.recordDebugEvent("Failed to save the session's thread")
                }
            }
        )
    }

}

/// The thread a turn last saved as its session's thread.
@MainActor
private final class SavedThreadRecord {
    var threadID: String?

    init(threadID: String?) {
        self.threadID = threadID
    }
}

/// Lazily creates the production history store so CompanionManager init stays cheap.
private final class ConversationHistoryStoreBox: @unchecked Sendable {
    lazy var store = ConversationHistoryStore()
}

@MainActor
struct CodexScreenContextRequestRunner {
    private let fileManager: FileManager
    private let captureCursorScreen: @MainActor () async throws -> CompanionScreenCapture?
    private let isCancelled: () -> Bool
    private let makeTemporaryImageURL: () -> URL

    init(
        fileManager: FileManager = .default,
        captureCursorScreen: @escaping @MainActor () async throws -> CompanionScreenCapture? = {
            try await CompanionScreenCaptureUtility.captureCursorScreenAsJPEG()
        },
        isCancelled: @escaping () -> Bool = { Task.isCancelled },
        makeTemporaryImageURL: (() -> URL)? = nil
    ) {
        self.fileManager = fileManager
        self.captureCursorScreen = captureCursorScreen
        self.isCancelled = isCancelled
        self.makeTemporaryImageURL = makeTemporaryImageURL ?? {
            fileManager.temporaryDirectory
                .appendingPathComponent("lorelei-screen-\(UUID().uuidString).jpg")
        }
    }

    /// The screen question runs in the selected session's thread like any
    /// other turn, so it needs no workspace of its own.
    func run(
        prompt: String,
        runTurn: @escaping @MainActor (String, String) async -> WorkspaceCommandResult
    ) async -> WorkspaceCommandResult {
        do {
            let cursorScreenCapture = try await captureCursorScreen()
            guard !isCancelled() else {
                return WorkspaceCommandResult(summary: "Screen capture cancelled.", status: .cancelled)
            }

            guard let cursorScreenCapture else {
                return WorkspaceCommandResult(
                    summary: "Screen capture failed: no screen image was captured.",
                    status: .failed
                )
            }

            let imageURL = makeTemporaryImageURL()
            guard !isCancelled() else {
                return WorkspaceCommandResult(summary: "Screen capture cancelled.", status: .cancelled)
            }

            try cursorScreenCapture.imageData.write(to: imageURL, options: .atomic)

            guard !isCancelled() else {
                try? fileManager.removeItem(at: imageURL)
                return WorkspaceCommandResult(summary: "Screen capture cancelled.", status: .cancelled)
            }

            return await runTurn(prompt, imageURL.path)
        } catch {
            return WorkspaceCommandResult(
                summary: "Screen capture failed: \(error.localizedDescription)",
                status: .failed
            )
        }
    }
}
