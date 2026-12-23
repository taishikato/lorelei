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
final class SilentAudioCapture: BuddyAudioCapturing {
    let needsMicrophoneAccess = false
    private(set) var isRunning = false
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws { isRunning = true }
    func stop() { isRunning = false }
}

/// Says what a test tells it to, when it tells it to.
@MainActor
final class ScriptedSpeech: BuddyTranscriptionProvider, BuddyStreamingTranscriptionSession {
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
    private static let folder = "/Users/test/Example"
    private static let both = "Show this folder as a list and sort by size"
    private static let name = "Actually sort by name"
    private let window = FakeFinderWindow(sort: .kind)
    private let interpreter = FakeFinderInterpreter()
    private let speech = ScriptedSpeech()
    private let audio = SilentAudioCapture()
    private let launches = LaunchCounter()
    private let messages = StringRecorder()
    private let lines = StringRecorder()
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

    /// Known limit: the press is lost while the last words are written down.
    /// Its release must not disturb the request that goes on.
    @Test func aPressWhileTranscribingIsIgnored() async throws {
        #expect(startTrial())
        try await press()
        release()
        manager.handleShortcutTransitionForTesting(.pressed)
        speech.finish(Self.both)
        try await wait("the transcript") { !manager.buddyDictationManager.isDictationInProgress }
        await manager.waitForFinderTaskForTesting()
        #expect(manager.runStatus == .idle)
        release()
        #expect(manager.runStatus == .idle)
        #expect(!audio.isRunning)
        #expect(window.pressed == [.view(.list), .sort(.size)])
        #expect(events.contains("#1 press ignored while=transcribing"))
        #expect(events.last == "#1 ignored press released")
    }

    // MARK: The trial

    private func startTrial(in folder: String = folder) -> Bool {
        manager.startFinderVoiceTrial(
            .init(folder: folder, sentences: [Self.both, "Actually, sort by name."]),
            log: { [lines] in lines.record($0) }
        )
    }

    /// Without the times.
    private var events: [String] {
        lines.values.map { $0.replacing(try! Regex("^finder-voice: -?[0-9.]+ "), with: "") }
    }

    @Test func writesDownWhatHappenedButNoWords() async throws {
        #expect(startTrial())
        try await say(Self.both)
        try await say(Self.name)
        #expect(events.filter { !$0.contains("key") } == [
            "#0 ready",
            "#1 press taken while=idle", "#1 released",
            "#1 transcript final=yes sentence=1", "#1 reading phrase", "#1 understood change",
            "#1 pressed list", "#1 shown list", "#1 pressed size", "#1 shown size",
            "#1 ended done place=same now=list,size",
            "#2 press taken while=idle", "#2 released",
            "#2 transcript final=yes sentence=2", "#2 reading phrase", "#2 understood change",
            "#2 pressed name", "#2 shown name",
            "#2 ended done place=same now=list,name"
        ])
        for word in ["folder", "Actually", "Example"] {
            #expect(!lines.values.contains { $0.contains(word) })
        }
    }

    @Test func tellsAMisheardSentence() async throws {
        #expect(startTrial())
        interpreter.answers["Actually sword by name"] = .change(FinderAsk(sort: .set(.name)))
        try await say("Actually sword by name")
        #expect(events.contains("#1 transcript final=yes sentence=0"))
        #expect(events.contains("#1 reading model"))
    }

    @Test func tellsWhetherTheEarlyGuessWasUsed() async throws {
        #expect(startTrial())
        for (heard, said, reading) in [
            ("rows by type", "rows by type", "guess"), ("rows by", "rows by type", "wrongGuess")
        ] {
            interpreter.answers[said] = .change(FinderAsk(sort: .set(.kind)))
            try await press()
            speech.hearSoFar(heard)
            try await wait("the guess") { interpreter.asked.last == heard }
            release()
            speech.finish(said)
            try await wait("the transcript") { !manager.buddyDictationManager.isDictationInProgress }
            await manager.waitForFinderTaskForTesting()
            #expect(events.last { $0.contains("reading") }?.hasSuffix("reading \(reading)") == true)
        }
    }

    @Test func writesDownSpeechThatCameToNothing() async throws {
        #expect(startTrial())
        try await press()
        release()
        speech.finish("")
        try await wait("the end") { events.contains("#1 no transcript, nothing heard") }
    }

    @Test func writesDownSpeechThatWasCutShort() async throws {
        speech.finalTranscriptFallbackDelaySeconds = 0.02
        #expect(startTrial())
        try await press()
        speech.hearSoFar(Self.both)
        release()
        try await wait("the end") { events.contains("#1 no transcript, cut short") }
        #expect(events.contains("#1 transcript final=no sentence=1"))
        #expect(window.pressed.isEmpty)
    }

    /// Nothing said in a trial goes anywhere else, whatever is in front.
    @Test(arguments: [
        { $0.isFinderInFront = false }, { $0.move(to: "file:///Users/test/Other/") },
        { $0.switchWindow(view: .icons, sort: .kind) }
    ] as [@MainActor @Sendable (FakeFinderWindow) -> Void])
    func endsAtAPressSomewhereElse(_ leave: @MainActor @Sendable (FakeFinderWindow) -> Void) async throws {
        #expect(startTrial())
        leave(window)
        manager.handleShortcutTransitionForTesting(.pressed)
        #expect(!audio.isRunning)
        #expect(manager.finderCheckAbortForTesting != nil)

        window.isFinderInFront = true
        window.move(to: "file:///Users/test/Example/")
        manager.handleShortcutTransitionForTesting(.pressed)
        release()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!audio.isRunning)
        #expect(!speech.isOpen)
        #expect(window.pressed.isEmpty)
        #expect(launches.value == 0)
    }

    @Test func dropsTheWordsWhenTheWindowIsLeftWhileSpeaking() async throws {
        #expect(startTrial())
        try await press()
        window.isFinderInFront = false
        try await wait("the end of the trial") { manager.finderCheckAbortForTesting != nil }
        #expect(!audio.isRunning)
        window.isFinderInFront = true
        release()
        speech.finish(Self.both)
        try await Task.sleep(for: .milliseconds(50))
        #expect(window.pressed.isEmpty)
        #expect(manager.runStatus == .idle)
        #expect(launches.value == 0)
    }

    /// The press looks twice, and only the second look finds it gone.
    @Test func doesNotRecordWhenThePressItselfLosesTheWindow() async throws {
        #expect(startTrial())
        window.glimpse = "file:///Users/test/Other/"
        manager.handleShortcutTransitionForTesting(.pressed)
        #expect(manager.finderCheckAbortForTesting != nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!audio.isRunning)
        #expect(!speech.isOpen)
    }

    @Test func refusesATrialInAnotherFolder() async throws {
        #expect(!startTrial(in: "/Users/test/Other"))
        #expect(lines.values == ["finder-voice: refused"])
        manager.handleShortcutTransitionForTesting(.pressed)
        release()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!audio.isRunning)
        #expect(launches.value == 0)
    }

    @Test func parsesTheTrialURL() throws {
        let url = try #require(URL(string: "lorelei://finder-voice?folder=/tmp/Example&say=One%20two&say=Three"))
        #expect(LoreleiDebugURLHandler.finderVoiceTrialRequest(url: url)
            == FinderVoiceTrialRequest(folder: "/tmp/Example", sentences: ["One two", "Three"]))
        let other = try #require(URL(string: "lorelei://finder-voice?say=One"))
        #expect(LoreleiDebugURLHandler.finderVoiceTrialRequest(url: other) == nil)
    }

    @Test func onlyTheLaunchCanAskForWordsToBeKept() throws {
        let link = try #require(URL(string: "lorelei://finder-voice?folder=/tmp/Example&words=/tmp/words&LoreleiFinderTrialWords=/tmp/words"))
        #expect(try #require(LoreleiDebugURLHandler.finderVoiceTrialRequest(url: link)).wordsFile == nil)
        #expect(LoreleiDebugURLHandler.trialWordsFile(launchedWith: ["LoreleiFinderTrialWords": "/tmp/words"]) == "/tmp/words")
    }
}

struct BuddyVoiceMeterTests {
    /// 300 ms of tone, then 200 ms of near silence.
    @Test func findsWhereTheVoiceEnds() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        for index in 0..<8_000 {
            buffer.floatChannelData![0][index] = (index < 4_800 ? 0.5 : 0.001) * sin(Float(index) * 0.3)
        }
        let meter = BuddyVoiceMeter()
        let now = ContinuousClock.now
        meter.add(buffer, at: now)
        let reading = try #require(meter.reading)
        #expect(reading.audioEnd == now)
        #expect(abs((reading.voiceEnd.duration(to: now) - .milliseconds(200)) / .milliseconds(1)) < 1)
        #expect(reading.noiseDecibels < -40)
        meter.reset()
        #expect(meter.reading == nil)
    }
}
