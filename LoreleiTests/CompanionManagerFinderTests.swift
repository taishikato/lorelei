//
//  CompanionManagerFinderTests.swift
//  LoreleiTests
//
//  How Finder requests sit in the voice flow.
//

import Foundation
import Testing
@testable import Lorelei

/// How the runner sits in the voice flow.
@MainActor
struct CompanionManagerFinderTests {
    private func makeManager(
        _ suite: String,
        window: FakeFinderWindow,
        interpreter: FakeFinderInterpreter? = nil,
        audio: BuddyAudioFeedbackRecorder? = nil,
        messages: StringRecorder = StringRecorder(),
        launches: LaunchCounter,
        transport: BlockingCodexAppServerTransport? = nil
    ) throws -> (CompanionManager, UserDefaults) {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: {
                launches.increment()
                return transport ?? BlockingCodexAppServerTransport(lines: [])
            },
            computerUseInstallationOverride: .some(nil),
            audioFeedback: audio ?? BuddyAudioFeedbackRecorder(),
            finderRunner: makeFinderRunner(window, interpreter ?? FakeFinderInterpreter()),
            presentFinderMessage: { messages.record($0) }
        )
        return (manager, defaults)
    }

    @Test func finderRequestStaysOnDeviceAndSilent() async throws {
        let suite = "CompanionManagerFinderSilent"
        let window = FakeFinderWindow()
        let audio = BuddyAudioFeedbackRecorder()
        let messages = StringRecorder()
        let launches = LaunchCounter()
        let (manager, defaults) = try makeManager(
            suite, window: window, audio: audio, messages: messages, launches: launches
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        manager.handleDebugPrompt("Show this folder as a list and sort by size.")
        #expect(manager.canStopCurrentRun)
        await manager.waitForFinderTaskForTesting()

        #expect(window.pressed == [.view(.list), .sort(.size)])
        #expect(manager.runStatus == .idle)
        #expect(!manager.canStopCurrentRun)
        #expect(audio.events.isEmpty)
        #expect(messages.values.isEmpty)
        #expect(launches.value == 0)
    }

    /// A request Lorelei cannot do on device is never passed on to Codex.
    @Test func unsupportedRequestIsNotSentToCodex() async throws {
        let suite = "CompanionManagerFinderUnsupported"
        let window = FakeFinderWindow()
        let interpreter = FakeFinderInterpreter()
        interpreter.answers["Delete the first file."] = .unsupported
        let messages = StringRecorder()
        let launches = LaunchCounter()
        let (manager, defaults) = try makeManager(
            suite, window: window, interpreter: interpreter, messages: messages, launches: launches
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        manager.handleDebugPrompt("Delete the first file.")
        await manager.waitForFinderTaskForTesting()

        #expect(messages.values == ["I can't do that in Finder yet."])
        #expect(window.pressed.isEmpty)
        #expect(launches.value == 0)
    }

    @Test func stopButtonHoldsTheRest() async throws {
        let suite = "CompanionManagerFinderStop"
        let window = FakeFinderWindow()
        let launches = LaunchCounter()
        let (manager, defaults) = try makeManager(suite, window: window, launches: launches)
        defer { defaults.removePersistentDomain(forName: suite) }
        window.afterPress = { _ in manager.stopCurrentRun() }

        manager.handleDebugPrompt("Show this folder as a list and sort by size.")
        await manager.waitForFinderTaskForTesting()

        #expect(window.pressed == [.view(.list)])
        #expect(manager.runStatus == .idle)
        #expect(!manager.canStopCurrentRun)
    }

    /// Typing to Codex takes over from a Finder run, whose end must not
    /// touch the status of the Codex turn.
    @Test func typedMessageHoldsTheFinderRun() async throws {
        let suite = "CompanionManagerFinderTyped"
        let window = FakeFinderWindow()
        let launches = LaunchCounter()
        let (manager, defaults) = try makeManager(suite, window: window, launches: launches)
        defer { defaults.removePersistentDomain(forName: suite) }
        window.afterPress = { _ in manager.submitTypedMessage("Summarize my notes") }

        manager.handleDebugPrompt("Show this folder as a list and sort by size.")
        for _ in 0..<200 where launches.value == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(window.pressed == [.view(.list)])
        #expect(launches.value == 1)
        #expect(manager.runStatus != .idle)
        manager.stop()
    }

    /// While a Codex turn is starting there is nothing to steer, so speech in
    /// Finder stays on device and leaves that turn running.
    @Test func finderRequestDuringCodexStartupStaysOnDevice() async throws {
        let suite = "CompanionManagerFinderCodexStartup"
        let window = FakeFinderWindow()
        let launches = LaunchCounter()
        let (manager, defaults) = try makeManager(suite, window: window, launches: launches)
        defer { defaults.removePersistentDomain(forName: suite) }

        manager.submitTypedMessage("Summarize my notes")
        manager.handleDebugPrompt("Sort by size.")
        await manager.waitForFinderTaskForTesting()

        #expect(window.pressed == [.sort(.size)])
        #expect(manager.isAssistantTurnActive)
        #expect(manager.runStatus != .idle)
        manager.stop()
    }

    enum CodexTurn { case starting, running, ended }

    /// Words spoken over Finder go to a Codex turn only when that turn was
    /// running at the press and still is. A turn that starts in between
    /// keeps running next to the Finder request.
    @Test(arguments: [
        (CodexTurn.running, CodexTurn.running, true),
        (.running, .ended, false),
        (.starting, .running, false),
        (.starting, .starting, false)
    ])
    func whereSpeechOverFinderGoes(atPress: CodexTurn, atTranscript: CodexTurn, steers: Bool) async throws {
        let suite = "CompanionManagerFinderRoute-\(atPress)-\(atTranscript)"
        let window = FakeFinderWindow()
        let transport = BlockingCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#
        ])
        let (manager, defaults) = try makeManager(
            suite, window: window, launches: LaunchCounter(), transport: transport
        )
        defer { defaults.removePersistentDomain(forName: suite) }
        func requests(_ method: String) async -> Int {
            await transport.sentLines.filter { $0.contains(method) }.count
        }
        func wait(until condition: () async -> Bool) async throws {
            for _ in 0..<300 {
                if await condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("timed out")
        }
        func startTurn() async throws {
            await transport.enqueue(
                #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1","items":[],"status":"inProgress"}}}"#
            )
            await transport.enqueue(#"{"method":"item/agentMessage/delta","params":{"delta":"Working"}}"#)
            try await wait { manager.streamText == "Working" }
        }

        manager.submitTypedMessage("Summarize my notes")
        try await wait { await requests("turn\\/start") + requests("turn/start") == 1 }
        if atPress == .running { try await startTurn() }

        manager.simulateShortcutTransitionForTesting(.pressed)
        manager.simulateShortcutTransitionForTesting(.released)
        if atPress == .starting, atTranscript == .running { try await startTurn() }
        if atTranscript == .ended {
            await transport.enqueue(#"{"method":"turn/completed","params":{"status":"completed"}}"#)
            try await wait { !manager.isAssistantTurnActive }
        }
        manager.handleSpokenTranscriptForTesting("Sort by size.")
        await manager.waitForFinderTaskForTesting()

        if steers {
            try await wait { await requests("turn\\/steer") + requests("turn/steer") == 1 }
            #expect(window.pressed.isEmpty)
        } else {
            #expect(window.pressed == [.sort(.size)])
            #expect(await requests("steer") == 0)
        }
        #expect(await requests("turn\\/start") + requests("turn/start") == 1)
        #expect(manager.isAssistantTurnActive == (atTranscript != .ended))
        manager.stop()
    }

    @Test func stopRightAfterTheRequestPressesNothing() async throws {
        let suite = "CompanionManagerFinderEarlyStop"
        let window = FakeFinderWindow()
        let (manager, defaults) = try makeManager(suite, window: window, launches: LaunchCounter())
        defer { defaults.removePersistentDomain(forName: suite) }

        manager.handleDebugPrompt("Show this folder as a list and sort by size.")
        manager.stopCurrentRun()
        try await Task.sleep(for: .milliseconds(50))

        #expect(window.pressed.isEmpty)
        #expect(manager.runStatus == .idle)
    }

    @Test func newSessionEndsTheFinderRun() async throws {
        let suite = "CompanionManagerFinderNewSession"
        let window = FakeFinderWindow()
        let (manager, defaults) = try makeManager(suite, window: window, launches: LaunchCounter())
        defer { defaults.removePersistentDomain(forName: suite) }

        manager.handleDebugPrompt("Show this folder as a list and sort by size.")
        manager.createFreshSelectedSession()
        try await Task.sleep(for: .milliseconds(50))

        #expect(window.pressed.isEmpty)
        #expect(!manager.canStopCurrentRun)
    }

    /// The end of a replaced run must not clear the run that replaced it.
    @Test func replacedRunLeavesTheNewOneStoppable() async throws {
        let suite = "CompanionManagerFinderReplaced"
        let window = FakeFinderWindow()
        let interpreter = FakeFinderInterpreter()
        let gate = SleepGate()
        interpreter.slow = ["alphabetize this": gate]
        interpreter.answers["alphabetize this"] = .change(FinderAsk(sort: .set(.name)))
        let (manager, defaults) = try makeManager(
            suite, window: window, interpreter: interpreter, launches: LaunchCounter()
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        manager.handleDebugPrompt("Show this folder as a list.")
        manager.handleDebugPrompt("alphabetize this")
        try await Task.sleep(for: .milliseconds(50))
        #expect(manager.canStopCurrentRun)
        #expect(manager.runStatus == .working("Finder"))

        await gate.release()
        await manager.waitForFinderTaskForTesting()
        #expect(manager.runStatus == .idle)
    }

    /// The live check never reaches Codex and never leaves its test folder.
    @Test func finderCheckRunsOnlyInItsFolder() async throws {
        let suite = "CompanionManagerFinderCheck"
        let window = FakeFinderWindow()
        let launches = LaunchCounter()
        let (manager, defaults) = try makeManager(suite, window: window, launches: launches)
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(!manager.runFinderCheck("Sort by size.", inFolderNamed: "Lorelei check"))
        window.isFinderInFront = false
        #expect(!manager.runFinderCheck("Sort by size.", inFolderNamed: "Downloads"))
        #expect(window.pressed.isEmpty)

        window.isFinderInFront = true
        #expect(manager.runFinderCheck("Sort by size.", inFolderNamed: "Downloads"))
        await manager.waitForFinderTaskForTesting()
        #expect(window.pressed == [.sort(.size)])
        #expect(launches.value == 0)
    }

    @Test func finderCheckIsRefusedWhileCodexIsBusy() throws {
        let suite = "CompanionManagerFinderCheckBusy"
        let window = FakeFinderWindow()
        let (manager, defaults) = try makeManager(suite, window: window, launches: LaunchCounter())
        defer { defaults.removePersistentDomain(forName: suite) }

        manager.submitTypedMessage("Summarize my notes")
        #expect(!manager.runFinderCheck("Sort by size.", inFolderNamed: "Downloads"))
        #expect(window.pressed.isEmpty)
        manager.stop()
    }
}
