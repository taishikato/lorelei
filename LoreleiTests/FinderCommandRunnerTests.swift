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

    /// A folder that only the next read sees.
    var glimpse: String?

    /// Runs once a read has its answer, before anyone sees it. The real menu
    /// bar takes time to walk, and the user can move meanwhile.
    var afterRead: (() -> Void)?

    private(set) var reads = 0

    func read() -> FinderWindowState? {
        reads += 1
        defer { afterRead?() }
        guard let glimpse else { return state }
        self.glimpse = nil
        var other = state
        other?.place = .init(windowID: 1, folder: glimpse)
        return other
    }

    var beforePlace: (() -> Void)?

    func placeNow() -> FinderWindowState.Place? {
        beforePlace?()
        return isFinderInFront ? state?.place : nil
    }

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

    /// Another window that shows the same folder.
    func switchWindow(view: FinderView, sort: FinderSort) {
        let folder = state?.place.folder
        state?.place = .init(windowID: 2, folder: folder)
        state?.view = view
        state?.sort = sort
    }

    func move(to folder: String?) {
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
        if let goal = FinderPhraseParser.parse(transcript) { return .change(FinderAsk(goal)) }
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
        #expect(await runner.start(request).value == .done)
        #expect(window.pressed == [.view(.list), .sort(.size)])
    }

    @Test func pressesNothingWhenTheWindowIsAlreadyRight() async {
        let window = FakeFinderWindow(view: .list, sort: .size)
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        #expect(await runner.start(request).value == .already(FinderGoal(view: .list, sort: .size)))
        #expect(window.pressed.isEmpty)
    }

    /// New speech after the first step holds the second. A correction keeps
    /// the list view and replaces only the sort.
    @Test func correctionMidRunReplacesTheRemainingStep() async {
        let window = FakeFinderWindow(sort: .kind)
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.afterPress = { _ in _ = runner.beginListening() }
        #expect(await runner.start(request).value == .interrupted)
        #expect(window.pressed == [.view(.list)])

        window.afterPress = nil
        #expect(await runner.start("Actually, sort by name.").value == .done)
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
        let first = Task { await runner.start(request).value }
        while interpreter.asked.isEmpty { await Task.yield() }
        _ = runner.beginListening()
        await gate.release()
        #expect(await first.value == .interrupted)
        #expect(window.pressed.isEmpty)

        interpreter.gate = nil
        #expect(await runner.start("Actually, sort by name.").value == .done)
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    /// The first request was being worked out ahead of time, and the
    /// correction is understood before it is.
    @Test func correctionThatOvertakesTheFirstRequestKeepsItsView() async {
        let window = FakeFinderWindow(sort: .kind)
        let interpreter = FakeFinderInterpreter()
        let gate = SleepGate()
        interpreter.slow = ["rows please, biggest things together": gate]
        interpreter.answers["rows please, biggest things together"] = .change(FinderAsk(FinderGoal(view: .list, sort: .size)))
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        runner.hearPartial("rows please, biggest things together")
        while interpreter.asked.isEmpty { await Task.yield() }
        let first = Task { await runner.start("Rows please, biggest things together.").value }
        for _ in 0..<20 { await Task.yield() }

        _ = runner.beginListening()
        let second = Task { await runner.start("Actually, sort by name.").value }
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
        interpreter.answers["rows please"] = .change(FinderAsk(FinderGoal(view: .list)))
        interpreter.answers["alphabetize this"] = .change(FinderAsk(FinderGoal(sort: .name)))
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        let first = Task { await runner.start("rows please").value }
        while interpreter.asked.isEmpty { await Task.yield() }

        _ = runner.beginListening()
        runner.hearPartial("alphabetize this")
        while interpreter.asked.count < 2 { await Task.yield() }
        await firstGate.release()
        #expect(await first.value == .interrupted)
        let second = Task { await runner.start("Alphabetize this.").value }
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
        #expect(await runner.start(request).value == .interrupted)
        window.afterPress = nil
        #expect(await runner.start("Sort by name.").value == .done)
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
        _ = await runner.start(request).value
        #expect(await runner.start("Never mind.").value == .stopped)
        #expect(window.pressed == [.view(.list)])
    }

    @Test func stopHoldsTheRestAndForgetsTheGoal() async {
        let window = FakeFinderWindow(sort: .kind)
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.afterPress = { _ in runner.stop() }
        #expect(await runner.start(request).value == .interrupted)
        #expect(window.pressed == [.view(.list)])

        window.afterPress = nil
        window.state?.view = .icons
        _ = runner.beginListening()
        #expect(await runner.start("Sort by name.").value == .done)
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    /// Stop, or new speech elsewhere, can land before the run gets its first
    /// chance to execute.
    @Test func stopRightAfterStartPressesNothing() async {
        let window = FakeFinderWindow()
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        let run = runner.start(request)
        runner.stop()
        #expect(await run.value == .interrupted)
        #expect(window.pressed.isEmpty)
    }

    @Test func requestInAnotherFolderRightAfterStartLeavesTheFirstBehind() async {
        let window = FakeFinderWindow(sort: .kind)
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        let first = runner.start(request)
        window.move(to: "Documents")
        _ = runner.beginListening()
        let second = runner.start("Sort by name.")
        #expect(await first.value == .interrupted)
        #expect(await second.value == .done)
        #expect(window.pressed == [.sort(.name)])
    }

    /// The transcript of speech that Stop ended can still arrive.
    @Test func transcriptAfterStopDoesNothing() async {
        let window = FakeFinderWindow()
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        runner.stop()
        #expect(await runner.start(request).value == .interrupted)
        #expect(window.pressed.isEmpty)
    }

    /// Finder can change at once, so Stop must get in between two steps even
    /// when there is nothing to wait for.
    @Test func stopQueuedDuringAStepHoldsTheNext() async {
        let window = FakeFinderWindow()
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.afterPress = { _ in Task { @MainActor in runner.stop() } }
        #expect(await runner.start(request).value == .interrupted)
        #expect(window.pressed == [.view(.list)])
    }

    @Test(arguments: [
        (FinderAsk(view: .set(.gallery), sort: .calledOff), [FinderStep.view(.list), .view(.gallery)]),
        (FinderAsk(view: .set(.gallery)), [.view(.list), .view(.gallery), .sort(.size)]),
        (FinderAsk(view: .calledOff, sort: .set(.name)), [.view(.list), .sort(.name)])
    ])
    func correctionCanCallOffTheOtherHalf(_ ask: FinderAsk, _ steps: [FinderStep]) async {
        let window = FakeFinderWindow(sort: .kind)
        let interpreter = FakeFinderInterpreter()
        interpreter.answers["the correction"] = .change(ask)
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        window.afterPress = { _ in _ = runner.beginListening() }
        _ = await runner.start(request).value
        window.afterPress = nil
        #expect(await runner.start("the correction").value == .done)
        #expect(window.pressed == steps)
    }

    /// Seeing another folder once ends the run, even if the first one is
    /// back by the next look.
    @Test func aGlimpseOfAnotherFolderEndsTheRun() async {
        let window = FakeFinderWindow()
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.afterPress = { _ in window.glimpse = "Documents" }
        guard case .say = await runner.start(request).value else {
            Issue.record("expected a message")
            return
        }
        #expect(window.pressed == [.view(.list)])
    }

    /// The read still tells the old folder, but the menu command would act on
    /// the new one.
    @Test func movingDuringAReadChangesNothingThere() async {
        let window = FakeFinderWindow()
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.afterRead = { window.move(to: "Documents") }
        #expect(await runner.start(request).value == .say("Stopped. You moved to another window."))
        #expect(window.pressed.isEmpty)
    }

    @Test func movingDuringALaterReadStopsTheRest() async {
        let window = FakeFinderWindow()
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.afterPress = { _ in window.afterRead = { window.move(to: "Documents") } }
        #expect(await runner.start(request).value == .say("Stopped. You moved to another window."))
        #expect(window.pressed == [.view(.list)])
    }

    @Test func movingToAnotherFolderStopsTheRest() async {
        let window = FakeFinderWindow()
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        window.afterPress = { _ in window.move(to: "Documents") }
        guard case .say = await runner.start(request).value else {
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
        _ = await runner.start(request).value
        #expect(window.pressed.isEmpty)
    }

    @Test func pressWithoutEffectIsReportedOnce() async {
        let window = FakeFinderWindow()
        window.ignoresPresses = true
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        #expect(await runner.start(request).value == .say("Finder didn't change."))
        #expect(window.pressed == [.view(.list)])
    }

    @Test func unavailableCommandIsNotPressed() async {
        let window = FakeFinderWindow()
        window.state?.available.remove(.view(.list))
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        _ = runner.beginListening()
        guard case .say = await runner.start(request).value else {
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
        #expect(await runner.start("How is this sorted?").value == .answer("List view, sorted by date added"))
        _ = runner.beginListening()
        #expect(await runner.start("Delete the first file.").value == .unsupported)
        _ = runner.beginListening()
        #expect(await runner.start("The model refuses this one.").value == .say("I didn't get that. Try again."))
        #expect(window.pressed.isEmpty)
    }

    /// Words heard so far are worked out early but never acted on, and the
    /// result is reused only when the final transcript says the same.
    @Test func partialIsInterpretedOnceAndChangesNothing() async {
        let window = FakeFinderWindow()
        let interpreter = FakeFinderInterpreter()
        interpreter.answers["alphabetize this"] = .change(FinderAsk(FinderGoal(sort: .name)))
        interpreter.answers["Alphabetize this."] = .unsupported
        window.state?.sort = .size
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        runner.hearPartial("alphabetize this")
        while interpreter.asked.isEmpty { await Task.yield() }
        #expect(window.pressed.isEmpty)
        #expect(await runner.start("Alphabetize this.").value == .done)
        #expect(interpreter.asked == ["alphabetize this"])
    }

    @Test func partialThatChangedIsNotReused() async {
        let window = FakeFinderWindow(sort: .size)
        let interpreter = FakeFinderInterpreter()
        interpreter.answers["alphabetize this"] = .change(FinderAsk(FinderGoal(sort: .name)))
        interpreter.answers["Alphabetize this, forget it."] = .stop
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        runner.hearPartial("alphabetize this")
        while interpreter.asked.isEmpty { await Task.yield() }
        #expect(await runner.start("Alphabetize this, forget it.").value == .stopped)
        #expect(window.pressed.isEmpty)
    }

    /// A pause or a question mark can turn the same words into another
    /// request, so what was made of them without it no longer counts.
    @Test(arguments: [
        ("Never mind all that show icons", "Never mind all that. Show icons."),
        ("cancel that show icons instead", "Cancel that, show icons instead."),
        ("rows please", "Rows, please?")
    ])
    func partialWithOtherPausesIsNotReused(_ partial: String, _ final: String) async {
        let window = FakeFinderWindow(view: .list)
        let interpreter = FakeFinderInterpreter()
        interpreter.answers[partial] = .stop
        interpreter.answers[final] = .change(FinderAsk(FinderGoal(view: .icons)))
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        runner.hearPartial(partial)
        while interpreter.asked.isEmpty { await Task.yield() }
        #expect(await runner.start(final).value == .done)
        #expect(window.pressed == [.view(.icons)])
    }

    @Test func otherAppsAreNotListenedTo() {
        let window = FakeFinderWindow()
        window.isFinderInFront = false
        #expect(!makeFinderRunner(window, FakeFinderInterpreter()).beginListening())
    }

    /// Another folder of the same name would look the same, so a change could
    /// land there. Asking about the window is still fine.
    @Test func unknownFolderIsNotChanged() async {
        let window = FakeFinderWindow()
        window.move(to: nil)
        let interpreter = FakeFinderInterpreter()
        interpreter.answers["how is this sorted"] = .question
        let runner = makeFinderRunner(window, interpreter)
        _ = runner.beginListening()
        guard case .say = await runner.start(request).value else {
            Issue.record("expected a message")
            return
        }
        #expect(window.pressed.isEmpty)
        _ = runner.beginListening()
        #expect(await runner.start("how is this sorted").value == .answer("Icon view, sorted by name"))
    }

    /// Finder may rebuild the path bar with the view. Until it tells the
    /// folder again nothing is sent, and then the rest goes on.
    @Test func folderUnknownForAMomentHoldsTheNextStep() async {
        let window = FakeFinderWindow()
        window.afterPress = { step in
            guard step == .view(.list) else { return }
            window.move(to: nil)
            Task {
                try? await Task.sleep(for: .milliseconds(30))
                #expect(window.pressed == [.view(.list)])
                window.move(to: "Downloads")
            }
        }
        let runner = FinderCommandRunner(
            window: window, interpreter: FakeFinderInterpreter(), pollInterval: .milliseconds(1), changeTimeout: .seconds(10)
        )
        _ = runner.beginListening()
        #expect(await runner.start(request).value == .done)
        #expect(window.pressed == [.view(.list), .sort(.size)])
    }

    /// Finder is in front but cannot be read: still not a request for Codex.
    @Test func unreadableFinderIsKeptAndChangesNothing() async {
        let window = FakeFinderWindow()
        window.state = nil
        let runner = makeFinderRunner(window, FakeFinderInterpreter())
        #expect(runner.beginListening())
        #expect(await runner.start(request).value == .say("I can't read this Finder window."))
        #expect(window.pressed.isEmpty)
    }
}

struct FinderFolderTests {
    private func path(_ folders: String...) -> [(name: String, url: URL)] {
        folders.indices.map { (folders[$0], URL(filePath: "/" + folders[...$0].joined(separator: "/"))) }
    }

    @Test func folderIsTheOneTheWindowIsNamedAfter() {
        #expect(AXFinderWindow.folder(titled: "Example", inPath: path("Users", "Example")) == "file:///Users/Example")
    }

    @Test func aSelectedFileIsNotTheFolder() {
        #expect(
            AXFinderWindow.folder(titled: "Example", inPath: path("Users", "Example", "a.txt")) == "file:///Users/Example"
        )
    }

    /// Either the inner folder is open, or it is selected in the outer one.
    @Test func theSameNameTwiceIsNotGuessed() {
        #expect(AXFinderWindow.folder(titled: "Example", inPath: path("Users", "Example", "Example")) == nil)
    }

    @Test func withoutAPathThereIsNoFolder() {
        #expect(AXFinderWindow.folder(titled: "Example", inPath: []) == nil)
        #expect(AXFinderWindow.folder(titled: "Example", inPath: path("Users")) == nil)
    }
}
