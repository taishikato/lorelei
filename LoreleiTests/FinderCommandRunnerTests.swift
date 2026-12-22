//
//  FinderCommandRunnerTests.swift
//  LoreleiTests
//
//  Corrections, stops and window changes in the middle of a Finder run, with
//  a scripted window and interpreter.
//

import Foundation
import Testing
@testable import Lorelei

@MainActor
final class FakeFinderWindow: FinderWindowControlling {
    var state: FinderWindowState?
    var isFinderInFront = true
    private(set) var pressed: [FinderStep] = []
    /// Runs right after a press, before anything reads the window again.
    var afterPress: ((FinderStep) -> Void)?
    var ignoresPresses = false

    init(view: FinderView = .icons, sort: FinderSort = .name) {
        state = FinderWindowState(
            place: .init(windowID: 1, folder: "Downloads"),
            view: view,
            sort: sort,
            available: Set(FinderView.allCases.map(FinderStep.view) + FinderSort.allCases.map(FinderStep.sort))
        )
    }

    func read() -> FinderWindowState? { state }

    func press(_ step: FinderStep) -> Bool {
        pressed.append(step)
        if !ignoresPresses {
            switch step {
            case .view(let view): state?.view = view
            case .sort(let sort): state?.sort = sort
            }
        }
        afterPress?(step)
        return true
    }

    func move(to folder: String) {
        state?.place = .init(windowID: 1, folder: folder)
    }
}

@MainActor
final class FakeFinderInterpreter: FinderRequestInterpreting {
    struct Refused: Error {}
    var answers: [String: FinderRequest] = [:]
    var gate: SleepGate?
    var slow: [String: SleepGate] = [:]
    private(set) var asked: [String] = []

    func prewarm() {}

    func interpret(_ transcript: String) async throws -> FinderRequest {
        asked.append(transcript)
        try? await gate?.wait()
        try await slow[transcript]?.wait()
        if let goal = FinderPhraseParser.parse(transcript) { return .change(goal) }
        guard let answer = answers[transcript] else { throw Refused() }
        return answer
    }
}

@MainActor
func makeFinderRunner(_ window: FakeFinderWindow, _ interpreter: FakeFinderInterpreter) -> FinderCommandRunner {
    FinderCommandRunner(
        window: window,
        interpreter: interpreter,
        pollInterval: .milliseconds(1),
        changeTimeout: .milliseconds(20),
        partialSettleDelay: .zero
    )
}

@MainActor
struct FinderCommandRunnerTests {
    private let request = "Show this folder as a list and sort by size."

    @Test func changesViewThenSort() async {
        let window = FakeFinderWindow()
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        #expect(runner.beginListening())
        #expect(await runner.run(request) == .done)
        #expect(window.pressed == [.view(.list), .sort(.size)])
    }

    @Test func pressesNothingWhenTheWindowIsAlreadyRight() async {
        let window = FakeFinderWindow(view: .list, sort: .size)
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        #expect(await runner.run(request) == .done)
        #expect(window.pressed.isEmpty)
    }

    /// New speech after the first step holds the second. A correction keeps
    /// the list view and replaces only the sort.
    @Test func correctionMidRunReplacesTheRemainingStep() async {
        let window = FakeFinderWindow(sort: .kind)
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.afterPress = { _ in _ = runner.beginListening() }
        #expect(await runner.run(request) == .interrupted)
        #expect(window.pressed == [.view(.list)])

        window.afterPress = nil
        #expect(await runner.run("Actually, sort by name.") == .done)
        #expect(window.pressed == [.view(.list), .sort(.name)])
        #expect(window.state?.view == .list)
    }

    /// The correction can come before the first request was even understood.
    @Test func correctionWhileInterpretingKeepsTheFirstRequestsView() async {
        let window = FakeFinderWindow(sort: .kind)
        let interpreter = FakeFinderInterpreter()
        let gate = SleepGate()
        interpreter.gate = gate
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        let first = Task { await runner.run(request) }
        while interpreter.asked.isEmpty { await Task.yield() }
        _ = runner.beginListening()
        await gate.release()
        #expect(await first.value == .interrupted)
        #expect(window.pressed.isEmpty)

        interpreter.gate = nil
        #expect(await runner.run("Actually, sort by name.") == .done)
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    /// The first request was being worked out ahead of time, and the
    /// correction is understood before it is.
    @Test func correctionThatOvertakesTheFirstRequestKeepsItsView() async {
        let window = FakeFinderWindow(sort: .kind)
        let interpreter = FakeFinderInterpreter()
        let gate = SleepGate()
        interpreter.slow = ["rows please, biggest things together": gate]
        interpreter.answers["rows please, biggest things together"] = .change(FinderGoal(view: .list, sort: .size))
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        runner.hearPartial("rows please, biggest things together")
        while interpreter.asked.isEmpty { await Task.yield() }
        let first = Task { await runner.run("Rows please, biggest things together.") }
        for _ in 0..<20 { await Task.yield() }

        _ = runner.beginListening()
        let second = Task { await runner.run("Actually, sort by name.") }
        while interpreter.asked.count < 2 { await Task.yield() }
        await gate.release()

        #expect(await first.value == .interrupted)
        #expect(await second.value == .done)
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    /// A run that ends late must not cancel what the next one is waiting for.
    @Test func lateFirstRequestLeavesTheNextOneAlone() async {
        let window = FakeFinderWindow(sort: .kind)
        let interpreter = FakeFinderInterpreter()
        let firstGate = SleepGate()
        let secondGate = SleepGate()
        interpreter.slow = ["rows please": firstGate, "alphabetize this": secondGate]
        interpreter.answers["rows please"] = .change(FinderGoal(view: .list))
        interpreter.answers["alphabetize this"] = .change(FinderGoal(sort: .name))
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        let first = Task { await runner.run("rows please") }
        while interpreter.asked.isEmpty { await Task.yield() }

        _ = runner.beginListening()
        runner.hearPartial("alphabetize this")
        while interpreter.asked.count < 2 { await Task.yield() }
        await firstGate.release()
        #expect(await first.value == .interrupted)
        let second = Task { await runner.run("Alphabetize this.") }
        await secondGate.release()
        #expect(await second.value == .done)
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    @Test func interruptedGoalDoesNotFollowTheUserToAnotherFolder() async {
        let window = FakeFinderWindow(sort: .kind)
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.afterPress = { _ in
            window.move(to: "Documents")
            window.state?.view = .icons
            _ = runner.beginListening()
        }
        #expect(await runner.run(request) == .interrupted)
        window.afterPress = nil
        #expect(await runner.run("Sort by name.") == .done)
        #expect(window.pressed == [.view(.list), .sort(.name)])
        #expect(window.state?.view == .icons)
    }

    @Test func takingItBackStopsWhereItIs() async {
        let window = FakeFinderWindow()
        let interpreter = FakeFinderInterpreter()
        interpreter.answers["Never mind."] = .stop
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        window.afterPress = { _ in _ = runner.beginListening() }
        _ = await runner.run(request)
        #expect(await runner.run("Never mind.") == .stopped)
        #expect(window.pressed == [.view(.list)])
    }

    @Test func stopHoldsTheRestAndForgetsTheGoal() async {
        let window = FakeFinderWindow(sort: .kind)
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.afterPress = { _ in runner.stop() }
        #expect(await runner.run(request) == .interrupted)
        #expect(window.pressed == [.view(.list)])

        window.afterPress = nil
        window.state?.view = .icons
        _ = runner.beginListening()
        #expect(await runner.run("Sort by name.") == .done)
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    @Test func movingToAnotherFolderStopsTheRest() async {
        let window = FakeFinderWindow()
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.afterPress = { _ in window.move(to: "Documents") }
        guard case .say = await runner.run(request) else {
            Issue.record("expected a message")
            return
        }
        #expect(window.pressed == [.view(.list)])
    }

    @Test func movingWhileSpeakingChangesNothing() async {
        let window = FakeFinderWindow()
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.move(to: "Documents")
        _ = await runner.run(request)
        #expect(window.pressed.isEmpty)
    }

    @Test func pressWithoutEffectIsReportedOnce() async {
        let window = FakeFinderWindow()
        window.ignoresPresses = true
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        #expect(await runner.run(request) == .say("Finder didn't change."))
        #expect(window.pressed == [.view(.list)])
    }

    @Test func unavailableCommandIsNotPressed() async {
        let window = FakeFinderWindow()
        window.state?.available.remove(.view(.list))
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        guard case .say = await runner.run(request) else {
            Issue.record("expected a message")
            return
        }
        #expect(window.pressed.isEmpty)
    }

    @Test func questionsAndRefusalsChangeNothing() async {
        let window = FakeFinderWindow(view: .list, sort: .dateAdded)
        let interpreter = FakeFinderInterpreter()
        interpreter.answers["How is this sorted?"] = .question
        interpreter.answers["Delete the first file."] = .unsupported
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        #expect(await runner.run("How is this sorted?") == .say("List view, sorted by date added"))
        _ = runner.beginListening()
        #expect(await runner.run("Delete the first file.") == .say("I can't do that in Finder yet."))
        _ = runner.beginListening()
        #expect(await runner.run("The model refuses this one.") == .say("I didn't get that. Try again."))
        #expect(window.pressed.isEmpty)
    }

    /// Words heard so far are worked out early but never acted on, and the
    /// result is reused only when the final transcript says the same.
    @Test func partialIsInterpretedOnceAndChangesNothing() async {
        let window = FakeFinderWindow()
        let interpreter = FakeFinderInterpreter()
        interpreter.answers["alphabetize this"] = .change(FinderGoal(sort: .name))
        interpreter.answers["Alphabetize this."] = .unsupported
        window.state?.sort = .size
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        runner.hearPartial("alphabetize this")
        while interpreter.asked.isEmpty { await Task.yield() }
        #expect(window.pressed.isEmpty)
        #expect(await runner.run("Alphabetize this.") == .done)
        #expect(interpreter.asked == ["alphabetize this"])
    }

    @Test func partialThatChangedIsNotReused() async {
        let window = FakeFinderWindow(sort: .size)
        let interpreter = FakeFinderInterpreter()
        interpreter.answers["alphabetize this"] = .change(FinderGoal(sort: .name))
        interpreter.answers["Alphabetize this, forget it."] = .stop
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        runner.hearPartial("alphabetize this")
        while interpreter.asked.isEmpty { await Task.yield() }
        #expect(await runner.run("Alphabetize this, forget it.") == .stopped)
        #expect(window.pressed.isEmpty)
    }

    @Test func otherAppsAreNotListenedTo() {
        let window = FakeFinderWindow()
        window.isFinderInFront = false
        #expect(!makeFinderRunner(window, FakeFinderInterpreter()).beginListening())
    }

    /// Finder is in front but cannot be read: still not a request for Codex.
    @Test func unreadableFinderIsKeptAndChangesNothing() async {
        let window = FakeFinderWindow()
        window.state = nil
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        #expect(runner.beginListening())
        #expect(await runner.run(request) == .say("I can't read this Finder window."))
        #expect(window.pressed.isEmpty)
    }
}
