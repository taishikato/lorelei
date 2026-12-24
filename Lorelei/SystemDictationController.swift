//
//  SystemDictationController.swift
//  Lorelei
//
//  Owns the Ctrl+Shift system-dictation flow: record, format, insert.
//  Never writes to the conversation log or command turn pipeline.
//  Listening UI (face / waveform) is driven by CompanionManager callbacks.
//

import AppKit
import Foundation

enum SystemDictationAnalyticsEvent: Equatable, Sendable {
    case started
    case inserted(
        usedFallbackText: Bool,
        appCategory: String,
        formatMs: Int,
        totalMs: Int,
        rawVisibleMs: Int,
        replacement: String
    )
    case copiedToClipboard(formatMs: Int, totalMs: Int, replacement: String)
    case edited(
        appCategory: String,
        formatMs: Int,
        totalMs: Int,
        outcome: String,
        selectedCharacters: Int,
        instructionCharacters: Int
    )
}

@MainActor
protocol SystemDictationListening: AnyObject {
    var isDictationInProgress: Bool { get }
    func startListening(
        updateDraftText: @escaping (String) -> Void,
        submitDraftText: @escaping (String) -> Void
    ) async
    func stopListening()
}

@MainActor
final class BuddyDictationManagerSystemDictationListeningAdapter: SystemDictationListening {
    private let manager: BuddyDictationManager

    init(manager: BuddyDictationManager) {
        self.manager = manager
    }

    var isDictationInProgress: Bool {
        manager.isDictationInProgress
    }

    func startListening(
        updateDraftText: @escaping (String) -> Void,
        submitDraftText: @escaping (String) -> Void
    ) async {
        await manager.startPushToTalkFromKeyboardShortcut(
            currentDraftText: "",
            updateDraftText: updateDraftText,
            submitDraftText: submitDraftText
        )
    }

    func stopListening() {
        manager.stopPushToTalkFromKeyboardShortcut()
    }
}

@MainActor
final class SystemDictationController {
    private let listener: any SystemDictationListening
    private let formatter: any DictationTextFormatting
    private let inserter: any DictationTextInserting
    private let replacer: any DictationTextReplacing
    private let selectionEditor: any DictationSelectionEditing
    private let swapClipboard: @MainActor (String, String) -> Bool
    private let copyToClipboard: (String) -> Void
    private let rawInsertFirstEnabled: () -> Bool
    private let editModeEnabled: () -> Bool
    private let presentHUD: (String) -> Void
    private let trackAnalytics: (SystemDictationAnalyticsEvent) -> Void
    private let showOverlay: () -> Void
    private let hideOverlay: () -> Void
    private let markSessionFinished: () -> Void
    private let frontmostProcessID: () -> pid_t?
    private let frontmostAppContext: () -> DictationAppContext?
    /// False while a command turn or approval owns the toolbar - dictation
    /// must not start and clobber that runStatus.
    private let canStartSession: () -> Bool
    private let now: () -> ContinuousClock.Instant

    private var pendingKeyboardShortcutStartTask: Task<Void, Never>?
    private var awaitingFinalTranscriptTask: Task<Void, Never>?
    private var didBeginFinalTranscriptHandling = false
    /// True from a successful press until format/insert (or silence) finishes.
    /// Mic dictation clears earlier on release; this blocks a second press from
    /// overlapping an in-flight cleanup/paste.
    private(set) var isPipelineBusy = false
    private var targetProcessID: pid_t?
    private var targetAppContext: DictationAppContext?
    private var targetSelection: DictationSelectionSnapshot?

    init(
        listener: any SystemDictationListening,
        formatter: any DictationTextFormatting,
        inserter: any DictationTextInserting,
        replacer: any DictationTextReplacing = AXDictationTextReplacer(),
        selectionEditor: any DictationSelectionEditing = AXDictationSelectionEditor(),
        swapClipboard: @escaping @MainActor (String, String) -> Bool = { raw, cleaned in
            DictationPasteboardSwap.swapIfStillRaw(rawText: raw, cleanedText: cleaned)
        },
        copyToClipboard: @escaping (String) -> Void = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        },
        rawInsertFirstEnabled: @escaping () -> Bool = {
            !UserDefaults.standard.bool(forKey: "LoreleiDictationRawInsertFirstDisabled")
        },
        editModeEnabled: @escaping () -> Bool = {
            !UserDefaults.standard.bool(forKey: "LoreleiEditModeDisabled")
        },
        presentHUD: @escaping (String) -> Void,
        trackAnalytics: @escaping (SystemDictationAnalyticsEvent) -> Void = { _ in },
        showOverlay: @escaping () -> Void,
        hideOverlay: @escaping () -> Void,
        markSessionFinished: @escaping () -> Void = {},
        frontmostProcessID: @escaping () -> pid_t? = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        frontmostAppContext: @escaping () -> DictationAppContext? = {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return DictationAppContext(
                bundleIdentifier: app.bundleIdentifier,
                localizedName: app.localizedName
            )
        },
        canStartSession: @escaping () -> Bool = { true },
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.listener = listener
        self.formatter = formatter
        self.inserter = inserter
        self.replacer = replacer
        self.selectionEditor = selectionEditor
        self.swapClipboard = swapClipboard
        self.copyToClipboard = copyToClipboard
        self.rawInsertFirstEnabled = rawInsertFirstEnabled
        self.editModeEnabled = editModeEnabled
        self.presentHUD = presentHUD
        self.trackAnalytics = trackAnalytics
        self.showOverlay = showOverlay
        self.hideOverlay = hideOverlay
        self.markSessionFinished = markSessionFinished
        self.frontmostProcessID = frontmostProcessID
        self.frontmostAppContext = frontmostAppContext
        self.canStartSession = canStartSession
        self.now = now
    }

    func handleShortcutTransition(_ transition: BuddyPushToTalkShortcut.ShortcutTransition) {
        switch transition {
        case .pressed:
            handlePressed()
        case .released:
            handleReleased()
        case .none:
            break
        }
    }

    private func handlePressed() {
        guard !listener.isDictationInProgress else { return }
        guard !isPipelineBusy else { return }
        guard canStartSession() else { return }

        awaitingFinalTranscriptTask?.cancel()
        awaitingFinalTranscriptTask = nil
        didBeginFinalTranscriptHandling = false
        isPipelineBusy = true
        // Capture before overlay / prewarm can change frontmost focus.
        targetProcessID = frontmostProcessID()
        targetAppContext = frontmostAppContext()
        targetSelection = editModeEnabled()
            ? DictationEditSplicePlanner.usableSnapshot(
                selectionEditor.readSelection(targetProcessID: targetProcessID)
            )
            : nil

        showOverlay()
        formatter.prewarm()
        trackAnalytics(.started)

        pendingKeyboardShortcutStartTask?.cancel()
        pendingKeyboardShortcutStartTask = Task {
            await listener.startListening(
                updateDraftText: { _ in
                    // Partial transcripts stay hidden (waveform-only UI).
                },
                submitDraftText: { [weak self] finalTranscript in
                    Task { @MainActor in
                        await self?.handleFinalTranscript(finalTranscript)
                    }
                }
            )
        }
    }

    private func handleReleased() {
        // Cancel the pending start task in case the user released before
        // startListening began recording - same race fix as command PTT.
        pendingKeyboardShortcutStartTask?.cancel()
        pendingKeyboardShortcutStartTask = nil

        let wasListening = listener.isDictationInProgress
        listener.stopListening()
        hideOverlay()

        if !wasListening {
            // Never started recording (quick tap). Clear processing UI now.
            finishPipeline()
            return
        }

        // Real STT skips submitDraftText on empty/silence, so finish the UI
        // if no final transcript arrives within the finalize window.
        armAwaitingFinalTranscriptFallback()
    }

    private func armAwaitingFinalTranscriptFallback() {
        awaitingFinalTranscriptTask?.cancel()
        awaitingFinalTranscriptTask = Task { @MainActor [weak self] in
            // SpeechAnalyzer finalize window is ~1.8s; leave margin.
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled else { return }
            guard !self.didBeginFinalTranscriptHandling else { return }
            LoreleiDiagLog.log("systemDictation: no final transcript → end session UI")
            self.finishPipeline()
        }
    }

    private func handleFinalTranscript(_ rawTranscript: String) async {
        let totalStart = now()
        didBeginFinalTranscriptHandling = true
        awaitingFinalTranscriptTask?.cancel()
        awaitingFinalTranscriptTask = nil

        defer {
            LoreleiDiagLog.log("systemDictation: session finished")
            finishPipeline()
        }

        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        LoreleiDiagLog.log(
            "systemDictation: final transcript chars=\(trimmed.count) frontmost=\(Self.frontmostAppName())"
        )
        guard !trimmed.isEmpty else { return }

        if let selection = targetSelection {
            await runEditFlow(
                instruction: trimmed,
                selection: selection,
                totalStart: totalStart
            )
            return
        }

        guard rawInsertFirstEnabled() else {
            await runLegacyFormatThenInsert(rawTranscript, totalStart: totalStart)
            return
        }

        LoreleiDiagLog.log(
            "systemDictation: raw insert begin chars=\(rawTranscript.count) targetPID=\(targetProcessID.map(String.init) ?? "nil")"
        )
        let insertOutcome = await inserter.insert(
            rawTranscript,
            targetProcessID: targetProcessID
        )
        let rawVisibleMs = Self.milliseconds(from: totalStart, to: now())
        if case .leftOnClipboard = insertOutcome {
            presentHUD("Copied to clipboard")
        }

        LoreleiDiagLog.log("systemDictation: format begin")
        let formatStart = now()
        let formatterResult = await formatter.format(
            rawTranscript,
            appContext: targetAppContext
        )
        let formatMs = Self.milliseconds(from: formatStart, to: now())
        var usedFallbackText = false
        let replacement: String
        switch (formatterResult, insertOutcome) {
        case (.formatted(let cleaned), .inserted) where cleaned == rawTranscript:
            replacement = DictationReplacementOutcome.keptIdentical.rawValue
        case (.formatted(let cleaned), .inserted):
            if await replacer.prepareRawForPaste(
                rawText: rawTranscript,
                cleanedText: cleaned,
                targetProcessID: targetProcessID
            ) == .ready {
                switch await inserter.insert(cleaned, targetProcessID: targetProcessID) {
                case .inserted:
                    replacement = DictationReplacementOutcome.replaced.rawValue
                case .leftOnClipboard:
                    replacement = DictationReplacementOutcome.keptCheckFailed.rawValue
                }
            } else {
                replacement = DictationReplacementOutcome.keptCheckFailed.rawValue
            }
        case (.formatted(let cleaned), .leftOnClipboard) where cleaned == rawTranscript:
            replacement = DictationReplacementOutcome.keptIdentical.rawValue
        case (.formatted(let cleaned), .leftOnClipboard):
            replacement = swapClipboard(rawTranscript, cleaned)
                ? DictationReplacementOutcome.replaced.rawValue
                : DictationReplacementOutcome.keptCheckFailed.rawValue
        case (.fallbackToRaw(let reason), _):
            LoreleiDiagLog.log("systemDictation: format fallback reason=\(reason)")
            usedFallbackText = true
            replacement = "kept_format_fallback"
        }

        let totalMs = Self.milliseconds(from: totalStart, to: now())
        switch insertOutcome {
        case .inserted:
            LoreleiDiagLog.log(
                "systemDictation: raw-first done replacement=\(replacement) formatMs=\(formatMs) totalMs=\(totalMs) rawVisibleMs=\(rawVisibleMs)"
            )
            trackAnalytics(.inserted(
                usedFallbackText: usedFallbackText,
                appCategory: (targetAppContext?.category ?? .unknown).rawValue,
                formatMs: formatMs,
                totalMs: totalMs,
                rawVisibleMs: rawVisibleMs,
                replacement: replacement
            ))
        case .leftOnClipboard:
            trackAnalytics(.copiedToClipboard(
                formatMs: formatMs,
                totalMs: totalMs,
                replacement: replacement
            ))
        }
    }

    private func runEditFlow(
        instruction: String,
        selection: DictationSelectionSnapshot,
        totalStart: ContinuousClock.Instant
    ) async {
        presentHUD("Editing…")
        LoreleiDiagLog.log(
            "systemDictation: edit begin instructionChars=\(instruction.count) selectedChars=\(selection.text.count) targetPID=\(targetProcessID.map(String.init) ?? "nil")"
        )

        let formatStart = now()
        let formatterResult = await formatter.formatEdit(
            instruction: instruction,
            selectedText: selection.text,
            appContext: targetAppContext
        )
        let formatMs = Self.milliseconds(from: formatStart, to: now())

        let outcome: String
        switch formatterResult {
        case .fallbackToRaw(let reason):
            LoreleiDiagLog.log("systemDictation: edit format fallback reason=\(reason)")
            presentHUD("Edit failed")
            outcome = "format_fallback"
        case .formatted(let edited) where edited == selection.text:
            presentHUD("No changes")
            outcome = "no_change"
        case .formatted(let edited):
            switch await selectionEditor.prepareSelectionForPaste(
                snapshot: selection,
                editedText: edited,
                targetProcessID: targetProcessID
            ) {
            case .ready:
                switch await inserter.insert(edited, targetProcessID: targetProcessID) {
                case .inserted:
                    outcome = "applied"
                case .leftOnClipboard:
                    presentHUD("Copied to clipboard")
                    outcome = "copied_to_clipboard"
                }
            case .checkFailed:
                copyToClipboard(edited)
                presentHUD("Copied to clipboard")
                outcome = "copied_to_clipboard"
            }
        }

        let totalMs = Self.milliseconds(from: totalStart, to: now())
        LoreleiDiagLog.log(
            "systemDictation: edit done outcome=\(outcome) formatMs=\(formatMs) totalMs=\(totalMs)"
        )
        trackAnalytics(.edited(
            appCategory: (targetAppContext?.category ?? .unknown).rawValue,
            formatMs: formatMs,
            totalMs: totalMs,
            outcome: outcome,
            selectedCharacters: selection.text.count,
            instructionCharacters: instruction.count
        ))
    }

    private func runLegacyFormatThenInsert(
        _ rawTranscript: String,
        totalStart: ContinuousClock.Instant
    ) async {
        LoreleiDiagLog.log("systemDictation: format begin")
        let formatStart = now()
        let formatterResult = await formatter.format(
            rawTranscript,
            appContext: targetAppContext
        )
        let formatMs = Self.milliseconds(from: formatStart, to: now())
        switch formatterResult {
        case .formatted(let cleaned):
            LoreleiDiagLog.log("systemDictation: format ok chars=\(cleaned.count)")
        case .fallbackToRaw(let reason):
            LoreleiDiagLog.log("systemDictation: format fallback reason=\(reason)")
        }

        let textToInsert: String
        let usedFallbackText: Bool
        switch formatterResult {
        case .formatted(let cleaned):
            textToInsert = cleaned
            usedFallbackText = false
        case .fallbackToRaw:
            textToInsert = rawTranscript
            usedFallbackText = true
        }

        LoreleiDiagLog.log(
            "systemDictation: insert begin chars=\(textToInsert.count) targetPID=\(targetProcessID.map(String.init) ?? "nil")"
        )
        let outcome = await inserter.insert(textToInsert, targetProcessID: targetProcessID)
        let totalMs = Self.milliseconds(from: totalStart, to: now())
        switch outcome {
        case .inserted:
            LoreleiDiagLog.log(
                "systemDictation: insert ok formatMs=\(formatMs) totalMs=\(totalMs)"
            )
            trackAnalytics(.inserted(
                usedFallbackText: usedFallbackText,
                appCategory: (targetAppContext?.category ?? .unknown).rawValue,
                formatMs: formatMs,
                totalMs: totalMs,
                rawVisibleMs: 0,
                replacement: "legacy_disabled"
            ))
        case .leftOnClipboard:
            LoreleiDiagLog.log(
                "systemDictation: paste failed → clipboard HUD formatMs=\(formatMs) totalMs=\(totalMs)"
            )
            presentHUD("Copied to clipboard")
            trackAnalytics(.copiedToClipboard(
                formatMs: formatMs,
                totalMs: totalMs,
                replacement: "legacy_disabled"
            ))
        }
    }

    private func finishPipeline() {
        isPipelineBusy = false
        targetProcessID = nil
        targetAppContext = nil
        targetSelection = nil
        markSessionFinished()
    }

    private static func frontmostAppName() -> String {
        NSWorkspace.shared.frontmostApplication?.localizedName ?? "nil"
    }

    private static func milliseconds(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant
    ) -> Int {
        let duration = end - start
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
    }
}
