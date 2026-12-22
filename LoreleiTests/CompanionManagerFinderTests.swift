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
        launches: LaunchCounter
    ) throws -> (CompanionManager, UserDefaults) {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: {
                launches.increment()
                return BlockingCodexAppServerTransport(lines: [])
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
}
