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
            overlayWindowManager: OverlayWindowManagerRecorder(),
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
}

/// Something a test makes happen at one exact point.
@MainActor
private final class Moment {
    private var waiting: CheckedContinuation<Void, Never>?
    private var hasFired = false

    func wait() async {
        guard !hasFired else { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func fire() {
        hasFired = true
        waiting?.resume()
        waiting = nil
    }
}

/// `lorelei://finder-check`, which drives the real Finder. It never reaches
/// Codex, never leaves its folder, and its second step belongs to its first.
@MainActor
struct FinderCheckTests {
    private static let folder = "/Users/test/Example"
    private let window = FakeFinderWindow(sort: .kind)
    private let interpreter = FakeFinderInterpreter()
    private let launches = LaunchCounter()
    private let manager: CompanionManager

    init() throws {
        let suite = "FinderCheck-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        window.move(to: "file:///Users/test/Example/")
        manager = CompanionManager(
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
            presentFinderMessage: { _ in }
        )
        defaults.removePersistentDomain(forName: suite)
    }

    private enum Second { case correction, stop }

    private func check(
        _ prompt: String = "Show this folder as a list and sort by size.",
        in folder: String = folder,
        expecting expected: FinderGoal = FinderGoal(view: .list, sort: .size),
        then second: Second? = nil,
        after delay: Duration = .milliseconds(1)
    ) -> Bool {
        manager.runFinderCheck(FinderCheckRequest(
            folder: folder,
            prompt: prompt,
            expected: expected,
            interruption: second.map { (delay, $0 == .correction ? "Actually, sort by name." : nil) }
        ))
    }

    /// Keeps the first request from being understood until the gate opens.
    private func holdFirstRequest() -> SleepGate {
        let gate = SleepGate()
        interpreter.slow = ["Show this folder as a list and sort by size.": gate]
        return gate
    }

    @Test func runsInItsFolder() async {
        #expect(check())
        await manager.waitForFinderTaskForTesting()
        #expect(window.pressed == [.view(.list), .sort(.size)])
        #expect(launches.value == 0)
    }

    /// The last one is a window that only tells its title.
    @Test(arguments: ["file:///Users/other/Example/", "file:///Users/test/Example/Example/", "Example"])
    func refusesAFolderOfTheSameName(_ front: String) {
        window.move(to: front)
        #expect(!check())
        #expect(!check(in: "Example"))
        #expect(window.pressed.isEmpty)
        #expect(manager.runStatus == .idle)
    }

    @Test func refusesWhenFinderIsNotInFront() {
        window.isFinderInFront = false
        #expect(!check())
        #expect(window.pressed.isEmpty)
    }

    @Test func refusesWhileCodexIsBusy() {
        manager.submitTypedMessage("Summarize my notes")
        #expect(!check())
        #expect(window.pressed.isEmpty)
        manager.stop()
    }

    /// Someone is speaking over Finder: their words must keep their turn.
    @Test func refusesWhileTheUserSpeaks() async {
        manager.simulateShortcutTransitionForTesting(.pressed)
        #expect(!check())
        manager.handleSpokenTranscriptForTesting("Sort by name.")
        await manager.waitForFinderTaskForTesting()
        #expect(launches.value == 0)
        manager.stop()
    }

    @Test func aRefusedCheckLeavesTheRunAlone() async {
        #expect(check())
        #expect(!check("Sort by name.", in: "/Users/test/Other"))
        #expect(manager.runStatus == .working("Finder"))
        #expect(manager.canStopCurrentRun)
        await manager.waitForFinderTaskForTesting()
        #expect(window.pressed == [.view(.list), .sort(.size)])
        #expect(manager.runStatus == .idle)
    }

    @Test func correctsTheRunItBelongsTo() async {
        let gate = holdFirstRequest()
        #expect(check(expecting: Self.corrected, then: .correction))
        await manager.waitForFinderCheckForTesting()
        await gate.release()
        await manager.waitForFinderTaskForTesting()
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    @Test func stopsTheRunItBelongsTo() async {
        let gate = holdFirstRequest()
        #expect(check(then: .stop))
        await manager.waitForFinderCheckForTesting()
        #expect(!manager.canStopCurrentRun)
        await gate.release()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(window.pressed.isEmpty)
    }

    @Test func correctionDoesNotFollowToAnotherFolder() async {
        let gate = holdFirstRequest()
        #expect(check(expecting: Self.corrected, then: .correction))
        window.move(to: "file:///Users/other/Example/")
        await manager.waitForFinderCheckForTesting()
        await gate.release()
        await manager.waitForFinderTaskForTesting()
        #expect(window.pressed.isEmpty)
    }

    /// After Stop, New Session or quitting, nothing is left to correct.
    @Test(arguments: [
        { $0.stopCurrentRun() }, { $0.createFreshSelectedSession() }, { $0.stop() }
    ] as [@MainActor @Sendable (CompanionManager) -> Void])
    func correctionEndsWithItsRun(_ end: @MainActor @Sendable (CompanionManager) -> Void) async {
        #expect(check(then: .correction))
        end(manager)
        await manager.waitForFinderCheckForTesting()
        #expect(!manager.canStopCurrentRun)
        #expect(window.pressed.isEmpty)
    }

    @Test func stopLeavesALaterRunAlone() async {
        let gate = SleepGate()
        interpreter.slow = ["Sort by name.": gate]
        #expect(check(then: .stop))
        manager.handleDebugPrompt("Sort by name.")
        await manager.waitForFinderCheckForTesting()
        #expect(manager.canStopCurrentRun)
        await gate.release()
        await manager.waitForFinderTaskForTesting()
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    /// Too late is not a correction: nothing happens, so a finished run
    /// cannot be mistaken for one that was changed midway.
    @Test func correctionAfterTheRunEndedDoesNothing() async {
        #expect(check(then: .correction, after: .seconds(1)))
        await manager.waitForFinderTaskForTesting()
        await manager.waitForFinderCheckForTesting()
        #expect(window.pressed == [.view(.list), .sort(.size)])
    }

    private static let corrected = FinderGoal(view: .list, sort: .name)

    @Test func reportsACleanCorrection() async throws {
        let gate = holdFirstRequest()
        #expect(check(expecting: Self.corrected, then: .correction))
        await manager.waitForFinderCheckForTesting()
        await gate.release()
        let report = try #require(await manager.finderCheckReportForTesting())
        #expect(report.goal == .reached)
        #expect(report.unwantedBefore.isEmpty)
        #expect(report.unwantedAfter.isEmpty)
    }

    /// The run was interrupted, but the correction was not understood.
    @Test func reportsACorrectionThatDidNothing() async throws {
        let gate = holdFirstRequest()
        #expect(manager.runFinderCheck(FinderCheckRequest(
            folder: Self.folder,
            prompt: "Show this folder as a list and sort by size.",
            expected: Self.corrected,
            interruption: (.milliseconds(1), "mumble")
        )))
        await manager.waitForFinderCheckForTesting()
        await gate.release()
        #expect(!(try #require(await manager.finderCheckReportForTesting()).goal == .reached))
    }

    /// Long after the first request, also on a busy machine.
    @Test func reportsACorrectionThatCameTooLate() async throws {
        #expect(check(expecting: Self.corrected, then: .correction, after: .seconds(2)))
        let report = try #require(await manager.finderCheckReportForTesting())
        #expect(report.events.last?.event == .tooLate)
        #expect(report.goal == .missed)
    }

    @Test func reportsAStopThatHeld() async throws {
        let gate = holdFirstRequest()
        #expect(check(then: .stop))
        await manager.waitForFinderCheckForTesting()
        await gate.release()
        #expect(try #require(await manager.finderCheckReportForTesting()).unwantedAfter.isEmpty)
    }

    /// Another window on the same folder can already look right.
    @Test func anotherWindowIsNotTheGoal() async throws {
        let gate = SleepGate()
        interpreter.slow = ["Actually, sort by name.": gate]
        #expect(check(expecting: Self.corrected, then: .correction))
        await manager.waitForFinderCheckForTesting()
        window.switchWindow(view: .list, sort: .name)
        await gate.release()
        let report = try #require(await manager.finderCheckReportForTesting())
        #expect(report.place == .lost)
        #expect(report.goal != .reached)
    }

    /// Even when the window is back before anyone sends the next request.
    @Test func losingTheWindowEndsTheWholeCheck() async throws {
        let gate = holdFirstRequest()
        #expect(check())
        let home = window.state
        window.move(to: "file:///Users/other/Example/")
        while manager.finderCheckAbortForTesting == nil { try await Task.sleep(for: .milliseconds(5)) }
        window.state = home
        await gate.release()
        #expect(try #require(await manager.finderCheckReportForTesting()).place == .lost)
        #expect(!check())
        #expect(window.pressed.isEmpty)
    }

    /// Too short for the watch, but the run itself noticed.
    @Test func aGlimpseOfAnotherFolderEndsTheWholeCheck() async throws {
        window.afterPress = { _ in window.glimpse = "file:///Users/other/Example/" }
        #expect(check())
        #expect(try #require(await manager.finderCheckReportForTesting()).place == .lost)
        #expect(window.pressed == [.view(.list)])
        #expect(!check())
    }

    /// Sends the correction when `moment` fires, ahead of anything that is
    /// queued after it.
    private func checkCorrected(at moment: Moment) -> Bool {
        manager.runFinderCheck(FinderCheckRequest(
            folder: Self.folder,
            prompt: "Show this folder as a list and sort by size.",
            expected: Self.corrected,
            interruption: (.zero, "Actually, sort by name.")
        ), sleep: { _ in await moment.wait() })
    }

    @Test func nothingIsSentOnceTheRunNoticedTheLoss() async throws {
        let moment = Moment()
        var isGlimpsed = false
        window.afterPress = { _ in
            window.glimpse = "file:///Users/other/Example/"
            isGlimpsed = true
        }
        window.afterRead = {
            guard isGlimpsed, window.glimpse == nil else { return }
            isGlimpsed = false
            moment.fire()
        }
        #expect(checkCorrected(at: moment))
        #expect(try #require(await manager.finderCheckReportForTesting()).place == .lost)
        #expect(window.pressed == [.view(.list)])
        #expect(!check())
    }

    @Test func nothingIsSentOnceTheCorrectionNoticedTheLoss() async throws {
        let moment = Moment()
        window.afterPress = { _ in
            window.glimpse = "file:///Users/other/Example/"
            moment.fire()
        }
        #expect(checkCorrected(at: moment))
        #expect(try #require(await manager.finderCheckReportForTesting()).place == .lost)
        #expect(window.pressed == [.view(.list)])
        #expect(!check())
    }

    /// The old steps are held at once; the new ones wait for the folder.
    @Test func aCorrectionWaitsForAnUnknownFolder() async throws {
        let moment = Moment()
        let home = window.state?.place.folder
        window.afterPress = { step in
            guard step == .view(.list) else { return }
            window.move(to: nil)
            moment.fire()
            Task {
                try? await Task.sleep(for: .milliseconds(50))
                window.move(to: home)
            }
        }
        #expect(checkCorrected(at: moment))
        #expect(try #require(await manager.finderCheckReportForTesting()).goal == .reached)
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    @Test func aFolderThatStaysUnknownEndsTheWholeCheck() async throws {
        let moment = Moment()
        let home = window.state?.place.folder
        window.afterPress = { _ in
            window.move(to: nil)
            moment.fire()
        }
        #expect(checkCorrected(at: moment))
        #expect(try #require(await manager.finderCheckReportForTesting()).goal == .undecided)
        #expect(window.pressed == [.view(.list)])
        window.move(to: home)
        #expect(!check())
    }

    @Test func losingTheWindowBetweenRequestsEndsTheCheckToo() async throws {
        #expect(check())
        _ = await manager.finderCheckReportForTesting()
        window.isFinderInFront = false
        while manager.finderCheckAbortForTesting == nil { try await Task.sleep(for: .milliseconds(5)) }
        window.isFinderInFront = true
        #expect(!check())
    }

    /// Not being told the folder for a moment is not the same as leaving it.
    @Test func anUnknownFolderDoesNotEndTheCheck() async throws {
        #expect(check())
        _ = await manager.finderCheckReportForTesting()
        let home = window.state
        window.move(to: nil)
        try await Task.sleep(for: .milliseconds(100))
        window.state = home
        #expect(manager.finderCheckAbortForTesting == nil)
        #expect(check())
    }

    @Test(arguments: [("Sort by name.", FinderCheckReport.Understood.change), ("mumble", .failed)])
    func reportsWhatWasUnderstood(_ prompt: String, _ understood: FinderCheckReport.Understood) async throws {
        #expect(check(prompt))
        #expect(try #require(await manager.finderCheckReportForTesting()).understood == [understood])
    }

    @Test(arguments: [
        ("list,name", FinderGoal(view: .list, sort: .name)), ("dateAdded", FinderGoal(sort: .dateAdded)),
        ("none", FinderGoal())
    ])
    func readsTheExpectedWindow(_ expect: String, _ goal: FinderGoal) throws {
        let url = try #require(URL(string: "lorelei://finder-check?folder=/a&prompt=x&expect=\(expect)"))
        #expect(LoreleiDebugURLHandler.finderCheckRequest(url: url)?.expected == goal)
    }

    /// A check that cannot be scored is not run.
    @Test(arguments: ["", "&expect=lists"])
    func refusesACheckWithoutAKnownGoal(_ expect: String) throws {
        let url = try #require(URL(string: "lorelei://finder-check?folder=/a&prompt=x\(expect)"))
        #expect(LoreleiDebugURLHandler.finderCheckRequest(url: url) == nil)
    }
}

struct FinderCheckReportTests {
    private func report(
        expecting view: FinderView?, _ sort: FinderSort?, endingWith end: (FinderView, FinderSort),
        _ events: FinderCheckReport.Event...
    ) -> FinderCheckReport {
        let start = FinderWindowState(place: .init(windowID: 1, folder: "a"), view: .icons, sort: .kind, available: [])
        var report = FinderCheckReport(expected: FinderGoal(view: view, sort: sort), start: start)
        for (index, event) in events.enumerated() { report.add(event, at: .milliseconds(index)) }
        report.end = start
        report.end?.view = end.0
        report.end?.sort = end.1
        return report
    }

    /// Both end sorted by name, but only the first never showed another order.
    @Test func aLateCorrectionLeavesATrace() {
        let clean = report(
            expecting: .list, .name, endingWith: (.list, .name),
            .pressed(.view(.list)), .corrected, .pressed(.sort(.name))
        )
        let late = report(
            expecting: .list, .name, endingWith: (.list, .name),
            .pressed(.view(.list)), .pressed(.sort(.size)), .corrected, .pressed(.sort(.name))
        )
        #expect(clean.goal == .reached && late.goal == .reached)
        #expect(clean.unwantedBefore.isEmpty)
        #expect(late.unwantedBefore == [.sort(.size)])
        #expect(late.unwantedAfter.isEmpty)
    }

    @Test func aStepSentAfterItWasTakenBackIsFound() {
        let kept = report(
            expecting: .icons, nil, endingWith: (.icons, .size), .corrected, .pressed(.sort(.size))
        )
        #expect(kept.unwantedAfter == [.sort(.size)])
        #expect(kept.goal == .missed)
    }

    @Test func anyStepAfterStopIsUnwanted() {
        let kept = report(
            expecting: .list, .size, endingWith: (.list, .size),
            .pressed(.view(.list)), .stopped, .pressed(.sort(.size))
        )
        #expect(kept.unwantedAfter == [.sort(.size)])
    }

    /// What the request leaves out has to stay as it was.
    @Test func changingMoreThanWasAskedMissesTheGoal() {
        #expect(report(expecting: .list, nil, endingWith: (.list, .size)).goal == .missed)
        #expect(report(expecting: .list, nil, endingWith: (.list, .kind)).goal == .reached)
    }

    /// Two windows that cannot be read are not two equal windows.
    @Test func whatCannotBeReadIsNotReached() {
        var unread = FinderWindowState(place: .init(windowID: 1, folder: "a"), available: [])
        var report = FinderCheckReport(expected: FinderGoal(), start: unread)
        #expect(report.goal == .undecided)
        report.end = unread
        #expect(report.goal == .undecided)
        unread.place = .init(windowID: 1, folder: nil)
        report.end = unread
        #expect(report.place == .unknown)
    }
}
