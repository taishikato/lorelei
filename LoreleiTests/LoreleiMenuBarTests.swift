//
//  LoreleiMenuBarTests.swift
//  LoreleiTests
//
//  What the menu bar item offers.
//

import AppKit
import Foundation
import Testing
@testable import Lorelei

@MainActor
struct LoreleiMenuBarTests {
    private func makeItems(with session: VoiceSession?) throws -> (items: [NSMenuItem], manager: CompanionManager) {
        let suite = "MenuBar-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            overlayWindowManager: OverlayWindowManagerRecorder(),
            audioFeedback: BuddyAudioFeedbackRecorder(),
            voiceSession: session
        )
        let controller = LoreleiMenuBarController(
            companionManager: manager, actions: .init(openAgent: {}, openHistory: {}, openSettings: {})
        )
        return (controller.makeItems(), manager)
    }

    private func titles(_ items: [NSMenuItem]) -> [String] { items.map { $0.isSeparatorItem ? "-" : $0.title } }

    @Test func offersTalkingAndTypingInAVoiceSession() async throws {
        let listener = ScriptedListener()
        let session = VoiceSession(runner: makeFinderRunner(FakeFinderWindow(), FakeFinderInterpreter()), listener: listener, absences: [])
        let (items, manager) = try makeItems(with: session)
        #expect(titles(items) == ["Start Listening", "Type a Request…", "-", "Agent", "Settings…", "-", "Quit Lorelei"])
        #expect(items.first?.badge?.stringValue == "⌃⌥")
        #expect(items.first { $0.title == "Agent" }?.submenu.map { titles($0.items) } == ["Open Agent Window…", "Project: General", "History…"])

        session.start()
        let controller = LoreleiMenuBarController(
            companionManager: manager, actions: .init(openAgent: {}, openHistory: {}, openSettings: {})
        )
        #expect(controller.makeItems().first?.title == "Stop Listening")
        session.end()
    }

    @Test func waitsForDictationToFinish() throws {
        let session = VoiceSession(
            runner: makeFinderRunner(FakeFinderWindow(), FakeFinderInterpreter()), listener: ScriptedListener(), absences: []
        )
        let (items, manager) = try makeItems(with: session)
        #expect(items.prefix(2).allSatisfy { $0.isEnabled })
        session.canListen = { false }
        let controller = LoreleiMenuBarController(
            companionManager: manager, actions: .init(openAgent: {}, openHistory: {}, openSettings: {})
        )
        #expect(controller.makeItems().prefix(2).allSatisfy { !$0.isEnabled })
    }

    /// The microphone is free by then, the keyboard is not.
    @Test func offersOnlyTalkingUntilDictationHasPasted() throws {
        let session = VoiceSession(
            runner: makeFinderRunner(FakeFinderWindow(), FakeFinderInterpreter()), listener: ScriptedListener(), absences: []
        )
        let manager = try makeItems(with: session).manager
        session.canType = { false }
        let controller = LoreleiMenuBarController(
            companionManager: manager, actions: .init(openAgent: {}, openHistory: {}, openSettings: {})
        )
        #expect(controller.makeItems().prefix(2).map(\.isEnabled) == [true, false])
    }

    @Test func saysHowToTalkWithoutOne() throws {
        let items = try makeItems(with: nil).items
        #expect(titles(items).prefix(2) == ["Hold to Talk", "-"])
        #expect(items.first?.isEnabled == false)
    }

    @Test func theSymbolFollowsTheMenuBar() {
        #expect(LoreleiMenuBarController.symbol.isTemplate)
        #expect(LoreleiMenuBarController.symbol.size == NSSize(width: 18, height: 18))
    }
}
