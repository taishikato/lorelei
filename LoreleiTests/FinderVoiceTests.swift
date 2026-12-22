//
//  FinderVoiceTests.swift
//  LoreleiTests
//
//  Finder requests from the shortcut to the window, with a scripted
//  recognizer in place of the microphone.
//

import AVFoundation
import Foundation
import Testing
@testable import Lorelei

@MainActor
private final class SilentAudioCapture: BuddyAudioCapturing {
    let needsMicrophoneAccess = false
    private(set) var isRunning = false
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws { isRunning = true }
    func stop() { isRunning = false }
}

/// Says what a test tells it to, when it tells it to.
@MainActor
private final class ScriptedSpeech: BuddyTranscriptionProvider, BuddyStreamingTranscriptionSession {
    let displayName = "Scripted"
    let requiresSpeechRecognitionPermission = false
    let isConfigured = true
    let unavailableExplanation: String? = nil
    var finalTranscriptFallbackDelaySeconds: TimeInterval = 30
    private(set) var hasFinalTranscript = false
    private(set) var isOpen = false
    private var onUpdate: ((String) -> Void)?
    private var onFinal: ((String) -> Void)?

    func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws -> any BuddyStreamingTranscriptionSession {
        hasFinalTranscript = false
        isOpen = true
        onUpdate = onTranscriptUpdate
        onFinal = onFinalTranscriptReady
        return self
    }

    func appendAudioBuffer(_ audioBuffer: AVAudioPCMBuffer) {}
    func requestFinalTranscript() {}
    func cancel() { isOpen = false }

    func hearSoFar(_ text: String) { onUpdate?(text) }

    func finish(_ text: String) {
        hasFinalTranscript = true
        onFinal?(text)
    }
}

@MainActor
struct FinderVoiceTests {
    private static let both = "Show this folder as a list and sort by size"
    private static let name = "Actually sort by name"
    private let window = FakeFinderWindow(sort: .kind)
    private let interpreter = FakeFinderInterpreter()
    private let speech = ScriptedSpeech()
    private let audio = SilentAudioCapture()
    private let launches = LaunchCounter()
    private let messages = StringRecorder()
    private let manager: CompanionManager

    init() throws {
        let suite = "FinderVoice-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        window.move(to: "file:///Users/test/Example/")
        manager = CompanionManager(
            buddyDictationManager: BuddyDictationManager(
                audioInputDeviceStore: AudioInputDeviceStore(defaults: defaults),
                transcriptionProvider: speech,
                audioCapture: audio
            ),
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { [launches] in
                launches.increment()
                return BlockingCodexAppServerTransport(lines: [])
            },
            computerUseInstallationOverride: .some(nil),
            overlayWindowManager: OverlayWindowManagerRecorder(),
            audioFeedback: BuddyAudioFeedbackRecorder(),
            finderRunner: makeFinderRunner(window, interpreter),
            presentFinderMessage: { [messages] in messages.record($0) }
        )
        defaults.removePersistentDomain(forName: suite)
    }

    private func wait(_ what: Comment, until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for: \(what)")
    }

    private func press() async throws {
        manager.handleShortcutTransitionForTesting(.pressed)
        try await wait("the recognizer") { speech.isOpen && manager.buddyDictationManager.isRecordingFromKeyboardShortcut && !manager.buddyDictationManager.isPreparingToRecord }
    }

    private func release() { manager.handleShortcutTransitionForTesting(.released) }

    private func say(_ text: String) async throws {
        try await press()
        release()
        speech.finish(text)
        try await wait("the transcript") { !manager.buddyDictationManager.isDictationInProgress }
        await manager.waitForFinderTaskForTesting()
    }

    /// 'Actually, sort by name.' after everything is done is a new request
    /// that leaves the view alone.
    @Test func correctsARequestThatIsAlreadyDone() async throws {
        try await say(Self.both)
        #expect(window.pressed == [.view(.list), .sort(.size)])
        try await say(Self.name)
        #expect(window.pressed == [.view(.list), .sort(.size), .sort(.name)])
        #expect(window.state?.view == .list)
        #expect(launches.value == 0)
    }

    @Test func correctsWithinOneBreath() async throws {
        try await say("Show this folder as a list and sort by size actually sort by name")
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    @Test func correctsWhileTheFirstRequestIsWorkedOut() async throws {
        let gate = SleepGate()
        interpreter.slow = [Self.both: gate]
        try await press()
        release()
        speech.finish(Self.both)
        try await wait("the first request") { interpreter.asked.contains(Self.both) }
        try await press()
        release()
        speech.finish(Self.name)
        try await wait("the correction") { interpreter.asked.contains(Self.name) }
        await gate.release()
        await manager.waitForFinderTaskForTesting()
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    /// The end is where people take things back, so half a sentence is not
    /// a request.
    @Test func changesNothingWhenTheRecognizerIsCutShort() async throws {
        speech.finalTranscriptFallbackDelaySeconds = 0.02
        try await press()
        speech.hearSoFar(Self.both)
        release()
        try await wait("the message") { !messages.values.isEmpty }
        #expect(messages.values == ["I didn't get that. Try again."])
        #expect(window.pressed.isEmpty)
        #expect(manager.runStatus == .idle)
        #expect(launches.value == 0)
    }
}
