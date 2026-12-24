//
//  VoiceSessionViewTests.swift
//  LoreleiTests
//
//  What the two rows say, and typing instead of talking.
//

import AppKit
import Combine
import Foundation
import Testing
@testable import Lorelei

@MainActor
struct VoiceSessionViewTests {
    private let window = FakeFinderWindow(sort: .kind)
    private let interpreter = FakeFinderInterpreter()
    private let listener = ScriptedListener()
    private static let slow = "show these files in rows of text"

    init() { window.move(to: "file:///Users/test/Quarterly%20Reports/") }

    /// Work counts as slow at once, or never, so that no test depends on time.
    private func makeSession(
        everythingIsSlow: Bool = false, access: Bool = true, overheardDuration: Duration = .seconds(30)
    ) -> VoiceSession {
        VoiceSession(
            runner: makeFinderRunner(window, interpreter), listener: listener, requestAccess: { access }, absences: [],
            patience: .milliseconds(30), messageDuration: .seconds(30), overheardDuration: overheardDuration,
            slowAfter: everythingIsSlow ? .zero : .seconds(60)
        )
    }

    private func wait(_ what: Comment, until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for: \(what)")
    }

    private func start(_ session: VoiceSession) async throws {
        session.start()
        try await wait("listening") { session.microphone == .listening }
    }

    private func say(_ words: String) { listener.finish(listener.begin(), words) }

    /// Starts work that goes on until the gate opens.
    private func startSlowWork(_ session: VoiceSession) async throws -> SleepGate {
        let gate = SleepGate()
        interpreter.slow[Self.slow] = gate
        interpreter.answers[Self.slow] = .change(FinderAsk(view: .set(.list)))
        say(Self.slow)
        try await wait("the slow work") { session.reply == .working("'\(Self.slow)'") }
        return gate
    }

    // MARK: The rows

    @Test func quickWorkShowsOnlyItsResult() async throws {
        let session = makeSession()
        try await start(session)
        #expect(session.status == "Listening" && session.place == "Quarterly Reports" && session.reply == nil)
        say("Show this folder as a list and sort by size")
        #expect(session.work != .none && session.reply == nil)
        try await wait("the result") { session.reply != nil }
        #expect(session.reply == .done("List view, sorted by size"))
        #expect(session.status == "Listening")
    }

    @Test func slowWorkIsShownBesideListening() async throws {
        let session = makeSession(everythingIsSlow: true)
        try await start(session)
        let gate = try await startSlowWork(session)
        #expect(session.status == "Listening")
        await gate.release()
        try await wait("the result") { session.reply == .done("List view") }
    }

    @Test func namesTheChangeThatIsUnderWay() async throws {
        let session = makeSession(everythingIsSlow: true)
        window.ignoresPresses = true
        try await start(session)
        var seen: [VoiceSession.Reply] = []
        let watch = session.objectWillChange.sink { [weak session] in
            Task { @MainActor in if let reply = session?.reply, seen.last != reply { seen.append(reply) } }
        }
        say("Sort by size")
        try await wait("the end") { session.work == .none && session.message != nil }
        watch.cancel()
        #expect(seen.contains(.working("Sorting by size")))
    }

    @Test func muteLeavesTheWorkAlone() async throws {
        let session = makeSession(everythingIsSlow: true)
        try await start(session)
        let gate = try await startSlowWork(session)
        session.toggleMute()
        #expect(session.status == "Muted" && session.reply == .working("'\(Self.slow)'"))
        await gate.release()
        try await wait("the result") { session.reply == .done("List view") }
        #expect(session.status == "Muted")
    }

    @Test func stopEndsTheWorkAndSaysSo() async throws {
        let session = makeSession(everythingIsSlow: true)
        try await start(session)
        let gate = try await startSlowWork(session)
        session.stopWork()
        #expect(session.reply == .said("Stopped", detail: nil) && session.status == "Listening")
        await gate.release()
        try await Task.sleep(for: .milliseconds(50))
        #expect(window.pressed.isEmpty)
    }

    @Test func stopWithNothingToStopSaysNothing() async throws {
        let session = makeSession()
        try await start(session)
        session.stopWork()
        #expect(session.reply == nil)
    }

    @Test func nothingLandsAfterTheEnd() async throws {
        let session = makeSession(everythingIsSlow: true)
        try await start(session)
        let gate = try await startSlowWork(session)
        session.end()
        await gate.release()
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.reply == nil && session.status == nil && window.pressed.isEmpty)
    }

    @Test func saysOnceThatFinderIsMissing() async throws {
        window.isFinderInFront = false
        let session = makeSession()
        try await start(session)
        #expect(session.place == "No Finder window")
        say("Sort this folder by name")
        #expect(session.reply == .said("Go to a Finder window first.", detail: nil))
        #expect(session.place == nil)
    }

    @Test func offersTheSettingsWithoutTheMicrophone() async throws {
        let session = makeSession(access: false)
        session.start()
        #expect(session.status == nil)
        try await wait("the reason") { session.reply != nil }
        #expect(session.reply == .needsMicrophone(VoiceSession.needsMicrophone))
        #expect(!session.isActive)
    }

    @Test func quotesWhatItHeardWhenItAsks() async throws {
        let words = "Show this folder as a lift and sort by size."
        interpreter.answers[words] = .incomplete(FinderAsk(sort: .set(.size)), .view)
        let session = makeSession()
        try await start(session)
        say(words)
        try await wait("the question") { session.reply != nil }
        #expect(session.reply == .question("Which view?", detail: "'Show this folder as a lift and sort by size'"))
    }

    // MARK: Words that ask for nothing

    @Test func showsAFewWordsThatAskForNothing() async throws {
        let session = makeSession()
        try await start(session)
        say("Bless you.")
        #expect(session.reply == .overheard("'Bless you'"))
        // A cough takes nothing away.
        say("")
        #expect(session.reply == .overheard("'Bless you'"))
        say("Sort by size")
        #expect(session.overheard == nil)
        try await wait("the result") { session.reply == .done("Sorted by size") }
        #expect(window.pressed == [.sort(.size)])
    }

    @Test func theWordsGoAwayByThemselves() async throws {
        let session = makeSession(overheardDuration: .milliseconds(30))
        try await start(session)
        say("Bless you.")
        #expect(session.reply != nil)
        try await wait("the end of it") { session.reply == nil }
    }

    @Test func keepsTalkToOthersOffTheScreen() async throws {
        let session = makeSession()
        try await start(session)
        say("I told him to call me back later")
        #expect(session.reply == nil)
        window.isFinderInFront = false
        say("Bless you.")
        #expect(session.reply == nil)
    }

    @Test func aResultIsNotReplacedByOtherWords() async throws {
        let session = makeSession()
        try await start(session)
        say("Sort by size")
        try await wait("the result") { session.reply == .done("Sorted by size") }
        say("Bless you.")
        #expect(session.reply == .done("Sorted by size"))
    }

    @Test func theEndTakesTheWordsAway() async throws {
        let session = makeSession()
        try await start(session)
        say("Bless you.")
        session.end()
        #expect(session.reply == nil)
    }

    // MARK: Typing

    @Test func typingPausesTheMicrophoneUntilItIsSent() async throws {
        let session = makeSession()
        try await start(session)
        session.beginTyping()
        #expect(session.isTyping && session.status == "Paused" && !listener.isOn)
        say("Sort by date")
        session.submit("  Sort by size ")
        #expect(!session.isTyping && session.status == "Listening" && listener.isOn)
        try await wait("the result") { session.reply == .done("Sorted by size") }
        #expect(window.pressed == [.sort(.size)])
    }

    @Test func leavingTheFieldListensAgain() async throws {
        let session = makeSession()
        try await start(session)
        session.beginTyping()
        session.endTyping()
        #expect(session.status == "Listening" && listener.isOn && window.pressed.isEmpty)
    }

    /// Someone types because they cannot talk right now.
    @Test func theFieldStaysOpenUntilItIsSentOrLeft() async throws {
        let session = makeSession()
        try await start(session)
        session.beginTyping()
        var requests = 0
        let watch = session.fieldRequests.sink { requests += 1 }
        session.beginTyping()
        watch.cancel()
        #expect(requests == 1 && session.isTyping)
        #expect(session.status == "Paused" && !listener.isOn)
    }

    @Test func aMuteOutlivesTyping() async throws {
        let session = makeSession()
        try await start(session)
        session.toggleMute()
        session.beginTyping()
        #expect(session.status == "Muted")
        session.submit("Sort by size")
        try await wait("the result") { session.reply == .done("Sorted by size") }
        #expect(session.status == "Muted" && !listener.isOn)
    }

    /// The button means the same while the field is open.
    @Test func muteWhileTypingStays() async throws {
        let session = makeSession()
        try await start(session)
        session.beginTyping()
        session.toggleMute()
        #expect(session.status == "Muted" && session.isTyping)
        session.toggleMute()
        #expect(session.status == "Paused" && !listener.isOn)
        session.toggleMute()
        session.endTyping()
        #expect(session.status == "Muted" && !listener.isOn)
    }

    @Test func aQuestionCanBeAnsweredInWriting() async throws {
        let session = makeSession()
        try await start(session)
        say("Sort by")
        try await wait("the question") { session.isAsking }
        session.beginTyping()
        #expect(session.reply == .question("Sort by what?", detail: nil))
        session.submit("Size")
        try await wait("the result") { session.reply == .done("Sorted by size") }
    }

    /// Nobody types to someone else in the room, or stops halfway.
    @Test(arguments: [
        ("What a lovely day", VoiceSession.Reply.said("I can't do that in Finder yet.", detail: "'What a lovely day'")),
        ("Sort by", .question("Sort by what?", detail: "'Sort by'"))
    ]) func alwaysAnswersWhatWasTyped(_ words: String, _ reply: VoiceSession.Reply) async throws {
        interpreter.answers[words] = .unsupported
        let session = makeSession()
        try await start(session)
        session.beginTyping()
        session.submit(words)
        try await wait("the answer") { session.reply != nil }
        #expect(session.reply == reply)
        #expect(window.pressed.isEmpty)
    }

    @Test func typedWordsReplaceTheWorkUnderWay() async throws {
        let session = makeSession(everythingIsSlow: true)
        try await start(session)
        let gate = try await startSlowWork(session)
        // What the typed words do not mention would stay.
        interpreter.answers[Self.slow] = .change(FinderAsk(sort: .set(.name)))
        session.beginTyping()
        #expect(session.reply == .working("'\(Self.slow)'"))
        session.submit("Sort by size")
        await gate.release()
        try await wait("the result") { session.reply == .done("Sorted by size") }
        #expect(window.pressed == [.sort(.size)])
    }

    /// Asked for from the menu. The microphone is never touched.
    @Test func typingAloneNeverTurnsTheMicrophoneOn() async throws {
        let session = makeSession()
        session.beginTyping()
        #expect(session.isTyping && session.status == "Muted")
        session.submit("Sort by size")
        try await wait("the result") { session.reply == .done("Sorted by size") }
        #expect(listener.starts == 0)
        try await wait("the end") { !session.isActive && session.reply == nil }
        #expect(listener.starts == 0)
    }

    @Test func typingAloneCanBeCalledOff() {
        let session = makeSession()
        session.beginTyping()
        session.endTyping()
        #expect(!session.isActive && listener.starts == 0)
    }

    @Test func theFieldOpensAgainForAnAnswerWithoutTheMicrophone() async throws {
        let session = makeSession()
        session.beginTyping()
        session.submit("Sort by")
        #expect(session.isAsking && session.isTyping)
        session.submit("size")
        try await wait("the result") { session.reply == .done("Sorted by size") }
        #expect(listener.starts == 0)
    }

    @Test(arguments: [true, false]) func typingAloneEndsWithItsQuestion(_ isStopped: Bool) async throws {
        let session = makeSession()
        session.beginTyping()
        session.submit("Sort by")
        session.endTyping()
        #expect(session.isActive && session.isAsking)
        if isStopped { session.stopWork() } else { window.move(to: "file:///Users/test/Other/") }
        try await wait("the end") { !session.isActive }
    }

    @Test func aQuestionTakesNoKeyboardFromDictation() async throws {
        let session = makeSession()
        session.beginTyping()
        session.canType = { false }
        session.submit("Sort by")
        #expect(session.isAsking && !session.isTyping)
        session.canType = { true }
        session.beginTyping()
        session.submit("size")
        try await wait("the result") { session.reply == .done("Sorted by size") }
    }

    @Test func theShortcutTurnsTypingIntoTalking() async throws {
        let session = makeSession()
        session.beginTyping()
        session.toggle()
        try await wait("listening") { session.microphone == .listening }
        #expect(!session.isTyping && listener.starts == 1)
    }

    @Test func typingWhileTheMicrophoneStartsKeepsItOff() async throws {
        let gate = SleepGate()
        let session = VoiceSession(
            runner: makeFinderRunner(window, interpreter), listener: listener,
            requestAccess: { try? await gate.wait(); return true }, absences: []
        )
        session.start()
        session.beginTyping()
        await gate.release()
        try await wait("the microphone") { listener.starts == 1 && !listener.isOn }
        #expect(session.status == "Paused")
        session.endTyping()
        #expect(session.status == "Listening" && listener.isOn)
    }
}

@MainActor
struct VoiceSessionPanelTests {
    private let size = VoiceSessionPanelController.size(isActive: true, isTyping: false, hasReply: false)

    @Test func hangsUnderTheMenuBar() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let frame = VoiceSessionPanelController.frame(
            for: size, screen: screen, visible: CGRect(x: 0, y: 70, width: 1512, height: 879), safeAreaTop: 32
        )
        #expect(frame.maxY == 949 && frame.midX == 756)
    }

    /// A hidden menu bar leaves the notch.
    @Test func staysClearOfTheNotch() {
        let screen = CGRect(x: 1512, y: 0, width: 1512, height: 982)
        let frame = VoiceSessionPanelController.frame(for: size, screen: screen, visible: screen, safeAreaTop: 32)
        #expect(frame.maxY == 950 && frame.midX == 2268)
    }

    @Test func growsOnlyDownwards() {
        let all = VoiceSessionPanelController.size(isActive: true, isTyping: true, hasReply: true)
        #expect(all.width == size.width && all.height > size.height)
    }

    @Test func takesTheKeyboardOnlyForTyping() {
        let panel = VoiceSessionPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        #expect(!panel.canBecomeKey)
        panel.isTyping = true
        #expect(panel.canBecomeKey && !panel.canBecomeMain)
    }
}
