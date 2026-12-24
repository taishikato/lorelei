//
//  VoiceSessionTests.swift
//  LoreleiTests
//
//  A whole conversation with one press of the shortcut, with a scripted
//  listener in place of the microphone and the recognizer.
//

import AppKit
import AVFoundation
import Combine
import Foundation
import Testing
@testable import Lorelei

@MainActor
final class ScriptedListener: SpeechListening {
    struct Broken: Error {}
    var level: Float = 0
    var isBroken = false
    private(set) var isOn = false
    private(set) var starts = 0
    private var onHeard: ((HeardSpeech) -> Void)?

    func start(vocabulary: [String], onHeard: @escaping @MainActor (HeardSpeech) -> Void) async throws {
        if isBroken { throw Broken() }
        starts += 1
        isOn = true
        self.onHeard = onHeard
    }

    func mute() { isOn = false }
    func unmute() throws { isOn = true }
    func stop() { isOn = false }

    func begin() -> ContinuousClock.Instant {
        let voice = ContinuousClock.now
        onHeard?(.voiceBegan(voice))
        return voice
    }

    func finish(_ voice: ContinuousClock.Instant, _ words: String?) {
        onHeard?(.words(words, began: voice, ended: .now))
    }

    func fail() { onHeard?(.failed) }

    /// Spoken now, heard of only when the result is called.
    func delayed(_ words: String) -> () -> Void {
        let voice = ContinuousClock.now
        return { [onHeard] in
            onHeard?(.voiceBegan(voice))
            onHeard?(.words(words, began: voice, ended: .now))
        }
    }
}

@MainActor
struct VoiceSessionTests {
    private let window = FakeFinderWindow(sort: .kind)
    private let interpreter = FakeFinderInterpreter()
    private let listener = ScriptedListener()
    private let workspace = NotificationCenter()
    private let session: VoiceSession

    init() {
        window.move(to: "file:///Users/test/Quarterly%20Reports/")
        session = VoiceSession(
            runner: makeFinderRunner(window, interpreter),
            listener: listener,
            absences: [.init(center: workspace, name: .init("away"))],
            patience: .milliseconds(30),
            messageDuration: .seconds(30)
        )
    }

    private func wait(_ what: Comment, until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for: \(what)")
    }

    private func start() async throws {
        session.start()
        try await wait("listening") { session.microphone == .listening }
    }

    private func say(_ words: String?) { listener.finish(listener.begin(), words) }

    private func settle() async throws { try await wait("the work") { session.work == .none } }

    @Test func keepsListeningAfterOnePress() async throws {
        try await start()
        say("Show this folder as a list and sort by size")
        try await settle()
        #expect(window.pressed == [.view(.list), .sort(.size)])
        say("Actually, sort by name")
        try await settle()
        #expect(window.pressed == [.view(.list), .sort(.size), .sort(.name)])
        #expect(listener.starts == 1 && listener.isOn)
    }

    @Test func aPauseAfterActuallyIsNotTheEnd() async throws {
        try await start()
        say("Actually")
        say("sort by name")
        try await settle()
        #expect(window.pressed == [.sort(.name)])
        #expect(interpreter.asked == ["Actually, sort by name"])
    }

    /// Finished, still going on, or waiting for an answer.
    @Test(arguments: ["done", "running", "asked"], [
        ("Never mind the list.", nil), ("No icons.", "Which view?"), ("No, icons.", "Which view?"),
        ("Forget it, no tags.", "Sort by what?"), ("Never mind the size", nil)
    ]) func takingSomethingBackChangesNothing(_ state: String, _ said: (words: String, question: String?)) async throws {
        try await start()
        var voice: ContinuousClock.Instant?
        if state == "running" { window.afterPress = { [listener] _ in if voice == nil { voice = listener.begin() } } }
        say("Show this folder as a list and sort by size")
        if state == "running" {
            try await wait("the first step") { voice != nil }
        } else {
            try await settle()
        }
        if state == "asked" {
            say("Actually, sort by")
            try await wait("the question") { session.message == "Sort by what?" }
        }
        let before = window.pressed
        listener.finish(voice ?? listener.begin(), said.words)
        try await Task.sleep(for: .milliseconds(80))
        #expect(window.pressed == before)
        #expect(session.work == .none)
        #expect(session.message == said.question ?? (state == "running" ? "Stopped" : nil))
        say("What a lovely day")
        try await Task.sleep(for: .milliseconds(80))
        #expect(window.pressed == before)
    }

    @Test func aCorrectionCanComeInsteadOfTheRest() async throws {
        try await start()
        say("Sort by name")
        try await settle()
        say("Actually, sort by")
        say("Sorry, columns.")
        try await settle()
        #expect(window.pressed == [.sort(.name), .view(.columns)])
    }

    /// What the correction left alone still counts.
    @Test func anAnswerKeepsTheRestOfWhatWasHeld() async throws {
        try await start()
        var voice: ContinuousClock.Instant?
        window.afterPress = { [listener] _ in if voice == nil { voice = listener.begin() } }
        say("Show this folder as a list and sort by size")
        try await wait("the first step") { voice != nil }
        listener.finish(try #require(voice), "No, icons.")
        #expect(session.message == "Which view?")
        say("Icons.")
        try await settle()
        #expect(window.pressed == [.view(.list), .view(.icons), .sort(.size)])
    }

    /// The view was misheard. Nothing is done by halves, and one word is enough.
    @Test(arguments: ["List.", "As a list", "the list, please"]) func asksOnlyForWhatWasMisheard(_ answer: String) async throws {
        let words = "Show this folder as a lift and sort by size."
        interpreter.answers[words] = .incomplete(FinderAsk(sort: .set(.size)), .view)
        try await start()
        say(words)
        try await wait("the question") { session.message == "Which view?" }
        #expect(session.detail == "'Show this folder as a lift and sort by size'")
        #expect(window.pressed.isEmpty)
        say(answer)
        try await settle()
        #expect(window.pressed == [.view(.list), .sort(.size)])
    }

    @Test func aRequestThatBreaksOffIsAskedAbout() async throws {
        interpreter.answers["Switch to I can view."] = .incomplete(FinderAsk(), .view)
        try await start()
        say("Switch to")
        try await wait("the question") { session.message == "Which view?" }
        say("I can view.")
        try await wait("the question again") { session.message == "Which view?" && session.detail == "'Switch to I can view'" }
        say("Columns.")
        try await settle()
        #expect(window.pressed == [.view(.columns)])
        say("I'll switch to")
        say("the other lane")
        try await Task.sleep(for: .milliseconds(150))
        #expect(session.message != "Which view?")
    }

    /// Nothing moves in the window, so it has to be said.
    @Test func saysWhatWasLikeThatAlready() async throws {
        try await start()
        say("Sort by kind")
        try await settle()
        #expect(window.pressed.isEmpty)
        #expect(session.message == "Already sorted" && session.detail == "Sorted by kind" && session.isDone)
        say("Show this as a list and sort by size")
        try await settle()
        #expect(session.message == "List view" && session.detail == "Sorted by size" && session.isDone)
        say("Show this as a list and sort by size")
        try await settle()
        #expect(session.message == "Already in list view" && session.detail == "Sorted by size")
    }

    /// A word overheard next would complete it.
    @Test func halfARequestInAConversationIsNotAskedAbout() async throws {
        let talk = "Put everyone's lunch orders in a list before you go."
        interpreter.answers[talk] = .incomplete(FinderAsk(view: .set(.list)), .sort)
        try await start()
        say(talk)
        try await settle()
        #expect(session.message == nil)
        say("By name")
        try await Task.sleep(for: .milliseconds(80))
        #expect(window.pressed.isEmpty)
    }

    @Test func showsTheWordsItCannotCarryOut() async throws {
        interpreter.answers["Sort these files by color."] = .unsupported
        try await start()
        say("Sort these files by color.")
        try await settle()
        #expect(session.message == "I can't do that in Finder yet.")
        #expect(session.detail == "'Sort these files by color'" && !session.isDone)
        say("Sort by name")
        try await settle()
        #expect(session.message == "Sorted by name" && session.detail == nil)
    }

    /// Nothing may be sent once someone speaks, long before the words come.
    @Test func aVoiceHoldsTheRestBeforeItsWordsAreKnown() async throws {
        try await start()
        var voice: ContinuousClock.Instant?
        window.afterPress = { [listener] _ in if voice == nil { voice = listener.begin() } }
        say("Show this folder as a list and sort by size")
        try await wait("the first step") { voice != nil }
        try await Task.sleep(for: .milliseconds(60))
        #expect(window.pressed == [.view(.list)])

        listener.finish(try #require(voice), "sort by name")
        try await settle()
        #expect(window.pressed == [.view(.list), .sort(.name)])
    }

    /// 'Stop' has been heard as nothing at all, so silence is no permission
    /// to go on.
    @Test(arguments: ["", "thought my aim", nil]) func neverResumesWhatWasHeld(_ words: String?) async throws {
        interpreter.answers["show these files in rows of text"] = .change(FinderAsk(FinderGoal(view: .list)))
        let gate = SleepGate()
        interpreter.slow["show these files in rows of text"] = gate
        try await start()
        say("show these files in rows of text")
        say(words)
        await gate.release()
        try await Task.sleep(for: .milliseconds(60))
        #expect(window.pressed.isEmpty)
        #expect(session.message == "Say that again?")
        #expect(session.microphone == .listening)
    }

    /// 'Please' after a pause takes nothing back.
    @Test func pleaseLetsItGoOn() async throws {
        try await start()
        // Both arrive before the first request gets to do anything.
        say("sort this folder by name")
        say("Please.")
        try await settle()
        #expect(window.pressed == [.sort(.name)])
        #expect(session.message == "Sorted by name")
    }

    /// Someone in the room said something like a request, and went on.
    @Test func doesNotTalkIntoAConversation() async throws {
        interpreter.slow["Could you crack the window open?"] = SleepGate()
        try await start()
        say("Could you crack the window open?")
        say("It is stuffy in here.")
        #expect(session.message == nil)
        #expect(session.work == .none)
    }

    @Test(arguments: ["Name", "By name.", "My name"]) func asksForTheMissingWordAndTakesItAlone(_ answer: String) async throws {
        try await start()
        say("Sort this folder by")
        try await wait("the question") { session.message == "Sort by what?" }
        #expect(window.pressed.isEmpty)
        say(answer)
        try await settle()
        #expect(window.pressed == [.sort(.name)])
    }

    // MARK: Waiting words belong to one place, for a while

    @Test(arguments: [true, false]) func waitingWordsStayInTheirFolder(_ isAsked: Bool) async throws {
        try await start()
        say("Sort by")
        if isAsked { try await wait("the question") { session.message == "Sort by what?" } }
        window.move(to: "file:///Users/test/Other/")
        say("Name")
        try await settle()
        #expect(window.pressed.isEmpty)
        #expect(session.message == nil)
    }

    @Test func waitingWordsStayInTheirApp() async throws {
        try await start()
        window.isFinderInFront = false
        say("Sort by")
        window.isFinderInFront = true
        say("Name")
        try await settle()
        #expect(window.pressed.isEmpty)
    }

    /// The second half began in another folder before the first was heard.
    @Test func wordsBelongWhereTheirVoiceBegan() async throws {
        try await start()
        let first = listener.begin()
        window.move(to: "file:///Users/test/Other/")
        let second = listener.begin()
        listener.finish(first, "Sort by")
        listener.finish(second, "Name")
        try await settle()
        #expect(window.pressed.isEmpty)
    }

    /// 'Stop' is understood only after the next sentence began.
    @Test(arguments: [0, 1, 2, 3]) func aLateStopDoesNotMoveTheNextRequest(_ step: Int) async throws {
        let isMoving = step > 0
        try await start()
        let first = listener.begin()
        if step == 3 { window.move(to: "file:///Users/test/Other/") }
        let second = listener.begin()
        if step == 1 { window.move(to: "file:///Users/test/Other/") }
        if step == 2 { window.isFinderInFront = false }
        listener.finish(first, "Stop.")
        listener.finish(second, "Sort by name.")
        try await settle()
        // Staying, or starting to speak in the other folder, is fine.
        #expect(window.pressed == (isMoving && step != 3 ? [] : [.sort(.name)]))
        #expect(session.work == .none)
    }

    @Test func aCorrectionStaysInItsFolder() async throws {
        try await start()
        say("Sort by size")
        try await settle()
        window.move(to: "file:///Users/test/Other/")
        say("By name")
        try await settle()
        #expect(window.pressed == [.sort(.size)])
    }

    @Test func muteForgetsWhatWasOnlyBegun() async throws {
        try await start()
        say("Sort by")
        session.toggleMute()
        session.toggleMute()
        say("Name")
        try await settle()
        #expect(window.pressed.isEmpty)
    }

    /// The words are known, so no voice is left to drop. The list is.
    @Test(arguments: [true, false]) func muteForgetsWhatAVoiceHeld(_ isMuted: Bool) async throws {
        try await start()
        var voice: ContinuousClock.Instant?
        window.afterPress = { [listener] _ in if voice == nil { voice = listener.begin() } }
        say("Show this folder as a list and sort by size")
        try await wait("the first step") { voice != nil }
        listener.finish(try #require(voice), "Actually.")
        if isMuted {
            session.toggleMute()
            session.toggleMute()
        }
        say("Show icons.")
        try await settle()
        #expect(window.pressed == [.view(.list), .view(.icons)] + (isMuted ? [] : [.sort(.size)]))
    }

    /// The question goes away in another folder, and all it was about with it.
    @Test func aHeldRequestGoesWithItsQuestion() async throws {
        try await start()
        let gate = SleepGate()
        interpreter.slow["show these as a list and sort by size"] = gate
        interpreter.answers["show these as a list and sort by size"] = .change(FinderAsk(FinderGoal(view: .list, sort: .size)))
        say("show these as a list and sort by size")
        say("Actually, sort by")
        try await wait("the question") { session.message == "Sort by what?" }
        let place = try #require(window.state?.place)
        window.move(to: "file:///Users/test/Other/")
        try await wait("no question") { session.message == nil }
        window.state?.place = place
        await gate.release()
        say("Sort by name")
        try await settle()
        #expect(window.pressed == [.sort(.name)])
    }

    /// Someone else talks while the question is on screen.
    @Test(arguments: ["They lined the pumpkins up", "they lined the pumpkins off", "What a day", "No big deal"])
    func talkIsNoAnswer(_ talk: String) async throws {
        try await start()
        say("Sort by")
        try await wait("the question") { session.message == "Sort by what?" }
        say(talk)
        #expect(session.message == nil)
        say("by size")
        try await settle()
        #expect(window.pressed.isEmpty)
        #expect(interpreter.asked.isEmpty)
    }

    @Test func theAnswerCanBeTheRestOfTheSentence() async throws {
        try await start()
        say("Sort everything")
        try await wait("the question") { session.message == "Sort by what?" }
        say("here by size")
        try await settle()
        #expect(interpreter.asked == ["Sort everything here by size"])
    }

    @Test func aLostCorrectionIsAnswered() async throws {
        try await start()
        say("Sort by size")
        try await settle()
        say("Sorry.")
        say("I meant dig modified")
        #expect(session.message == "Say that again?")
        #expect(window.pressed == [.sort(.size)])
        say("By tags.")
        try await settle()
        #expect(window.pressed == [.sort(.size), .sort(.tags)])
        #expect(session.message == "Sorted by tags")
    }

    @Test func hesitationIsNoAnswer() async throws {
        try await start()
        say("Sort this by")
        try await wait("the question") { session.message == "Sort by what?" }
        say("Hmm.")
        try await Task.sleep(for: .milliseconds(80))
        #expect(session.message == "Sort by what?")
        say("Name")
        try await settle()
        #expect(window.pressed == [.sort(.name)])
    }

    /// 'Oh.' alone neither lets the held request go on nor ends it for good.
    @Test func hesitationResumesNothing() async throws {
        try await start()
        say("Sort by size")
        say("Oh.")
        #expect(session.message == nil)
        try await wait("the reply") { session.message == "Say that again?" }
        #expect(window.pressed.isEmpty)
    }

    /// A cough neither ends the wait nor makes it longer.
    @Test func aCoughDoesNotLeaveWordsWaiting() async throws {
        try await start()
        say("Sort this by")
        say("")
        try await wait("the question") { session.message == "Sort by what?" }
        say("Name")
        try await settle()
        #expect(window.pressed == [.sort(.name)])
    }

    /// The noise may have been 'stop', so the request is not carried out.
    @Test(arguments: ["Sort by name.", "Show this as a list."])
    func aNoiseRightAfterARequestAsksForItAgain(_ words: String) async throws {
        try await start()
        let request = listener.begin()
        let noise = listener.begin()
        listener.finish(request, words)
        listener.finish(noise, "")
        #expect(session.message == "Say that again?")
        #expect(session.detail == "'\(words.dropLast())'")
        #expect(window.pressed.isEmpty)
        say(words)
        try await settle()
        #expect(window.pressed.count == 1)
    }

    @Test func aNoiseAfterTalkSaysNothing() async throws {
        try await start()
        let talk = listener.begin()
        let noise = listener.begin()
        listener.finish(talk, "I told them about it.")
        listener.finish(noise, "")
        #expect(session.message == nil)
    }

    @Test func unfinishedTalkIsForgottenInTime() async throws {
        try await start()
        say("She told me to")
        try await Task.sleep(for: .milliseconds(80))
        #expect(session.message == nil)
        say("sort by size")
        try await settle()
        #expect(window.pressed == [.sort(.size)])
    }

    // MARK: What was said before Stop or Mute

    @Test func aVoiceFromBeforeAStopIsTooLate() async throws {
        try await start()
        let deliver = listener.delayed("Sort by name")
        session.stopWork()
        deliver()
        try await settle()
        #expect(window.pressed.isEmpty)
        say("Sort by size")
        try await settle()
        #expect(window.pressed == [.sort(.size)])
    }

    @Test(arguments: [true, false]) func aVoiceFromBeforeAMuteIsTooLate(_ isUnmuted: Bool) async throws {
        try await start()
        let deliver = listener.delayed("Sort by name")
        session.toggleMute()
        if isUnmuted { session.toggleMute() }
        deliver()
        try await settle()
        #expect(window.pressed.isEmpty)
        if !isUnmuted { session.toggleMute() }
        say("Sort by size")
        try await settle()
        #expect(window.pressed == [.sort(.size)])
    }

    /// The Mac was slow, and everything arrives after the unmute.
    @Test func aVoiceFromWhileMutedIsTooLate() async throws {
        try await start()
        session.toggleMute()
        let deliver = listener.delayed("Sort by name")
        session.toggleMute()
        deliver()
        try await settle()
        #expect(window.pressed.isEmpty)
    }

    /// The work stops at once and the session follows.
    @Test func stopListeningInTwoPartsEndsTheSession() async throws {
        try await start()
        say("Stop")
        #expect(session.microphone == .listening)
        try await Task.sleep(for: .milliseconds(20))
        say("listening")
        #expect(session.microphone == .off && !listener.isOn)
    }

    // MARK: Talk

    @Test(arguments: [
        ["They lined the pumpkins up by size"],
        ["They lined the pumpkins up", "by size"],
        ["She said", "sort by size"],
        ["My grandma kept her buttons separated", "by kind"],
        ["We should keep the plates", "in a list", "by name"]
    ]) func storiesChangeNothing(_ parts: [String]) async throws {
        try await start()
        parts.forEach { say($0) }
        try await settle()
        #expect(window.pressed.isEmpty)
        #expect(session.message == nil)
    }

    /// After a request too, once the talk turns to something else.
    @Test func talkEndsTheTopic() async throws {
        try await start()
        say("Sort by size")
        try await settle()
        say("They lined the pumpkins up")
        say("by name")
        try await settle()
        #expect(window.pressed == [.sort(.size)])
    }

    @Test func aFewWordsCorrectTheLastRequest() async throws {
        try await start()
        say("Sort by size")
        try await settle()
        say("By name")
        try await settle()
        #expect(window.pressed == [.sort(.size), .sort(.name)])
    }

    @Test func aBareWordMeansNothingWithoutTheQuestion() async throws {
        try await start()
        say("Name")
        try await settle()
        #expect(window.pressed.isEmpty)
        #expect(interpreter.asked.isEmpty)
    }

    @Test func roomTalkReachesNothing() async throws {
        try await start()
        for words in [
            "Wrong size, figures.", "Put the framed photo on the top shelf instead.",
            "That third column on the whiteboard is hard to read.", "Wait, did I turn the stove off?"
        ] { say(words) }
        try await settle()
        #expect(window.pressed.isEmpty)
        #expect(interpreter.asked.isEmpty)
        #expect(session.message == nil)
    }

    @Test func stopEndsTheWorkAndKeepsListening() async throws {
        let gate = SleepGate()
        interpreter.slow["show these files in rows of text"] = gate
        try await start()
        say("show these files in rows of text")
        #expect(session.work == .understanding)
        say("Stop.")
        #expect(session.work == .none)
        await gate.release()
        say("sort by size")
        try await settle()
        #expect(window.pressed == [.sort(.size)])
        #expect(session.microphone == .listening)
    }

    /// The Stop button, in the middle of a sentence.
    @Test func whatWasBeingSaidWhenStoppedDoesNotCount() async throws {
        try await start()
        let voice = listener.begin()
        session.stopWork()
        let next = listener.begin()
        listener.finish(voice, "sort by size")
        listener.finish(next, "sort by name")
        try await settle()
        #expect(window.pressed == [.sort(.name)])
    }

    @Test func muteLeavesTheWorkAlone() async throws {
        interpreter.answers["show these files in rows of text"] = .change(FinderAsk(FinderGoal(view: .list)))
        let gate = SleepGate()
        interpreter.slow["show these files in rows of text"] = gate
        try await start()
        say("show these files in rows of text")
        session.toggleMute()
        #expect(session.microphone == .muted && !listener.isOn)
        #expect(session.work == .understanding)
        await gate.release()
        try await settle()
        #expect(window.pressed == [.view(.list)])
        session.toggleMute()
        #expect(session.microphone == .listening && listener.isOn)
    }

    @Test(arguments: [true, false]) func endingTurnsEverythingOff(_ isSpoken: Bool) async throws {
        interpreter.answers["show these files in rows of text"] = .change(FinderAsk(FinderGoal(view: .list)))
        let gate = SleepGate()
        interpreter.slow["show these files in rows of text"] = gate
        try await start()
        say("show these files in rows of text")
        if isSpoken { say("Stop listening") } else { session.toggle() }
        #expect(session.microphone == .off && !listener.isOn)
        await gate.release()
        say("sort by size")
        try await Task.sleep(for: .milliseconds(60))
        #expect(window.pressed.isEmpty)
    }

    /// A locked or sleeping Mac must not go on listening to the room.
    @Test func endsWhenNobodyIsThere() async throws {
        try await start()
        workspace.post(name: .init("away"), object: nil)
        try await wait("the end") { session.microphone == .off }
        #expect(!listener.isOn)

        // And not only the first time.
        try await start()
        workspace.post(name: .init("away"), object: nil)
        try await wait("the second end") { session.microphone == .off }
    }

    @Test func knowsEverySignOfAbsence() {
        #expect(Set(VoiceSession.Absence.all.map(\.name.rawValue)) == [
            "NSWorkspaceWillSleepNotification", "NSWorkspaceScreensDidSleepNotification",
            "NSWorkspaceSessionDidResignActiveNotification", "com.apple.screenIsLocked"
        ])
    }

    @Test func doesNothingWhenFinderIsNotInFront() async throws {
        window.isFinderInFront = false
        try await start()
        #expect(session.target == nil)
        say("What a day")
        #expect(session.message == nil)
        say("Sort this folder by name")
        #expect(session.message == "Go to a Finder window first.")
        #expect(window.pressed.isEmpty && interpreter.asked.isEmpty)
    }

    @Test func namesTheFolderItWouldChange() async throws {
        try await start()
        #expect(session.place == "Quarterly Reports")
        #expect(session.status == "Listening")
    }

    @Test func saysWhyItIsNotListening() async throws {
        listener.isBroken = true
        session.start()
        try await wait("the reason") { session.message != nil }
        #expect(session.microphone == .off)

        listener.isBroken = false
        try await start()
        listener.fail()
        #expect(session.microphone == .off)
        #expect(session.message == "I stopped hearing you. Start again.")
    }
}

@MainActor
private final class ScriptedAccess {
    var beforeAnswer: (() -> Void)?
}

/// The session behind the real shortcut handling.
@MainActor
struct VoiceSessionShortcutTests {
    private let window = FakeFinderWindow(sort: .kind)
    private let interpreter = FakeFinderInterpreter()
    private let listener = ScriptedListener()
    private let access = ScriptedAccess()
    private let launches = LaunchCounter()
    private let dictation: BuddyDictationManager
    private let session: VoiceSession
    private let manager: CompanionManager

    init() throws {
        let suite = "VoiceSession-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        dictation = BuddyDictationManager(
            audioInputDeviceStore: AudioInputDeviceStore(defaults: defaults),
            transcriptionProvider: ScriptedSpeech(),
            audioCapture: SilentAudioCapture()
        )
        let runner = makeFinderRunner(window, interpreter)
        session = VoiceSession(runner: runner, listener: listener, requestAccess: { [access] in
            access.beforeAnswer?()
            return true
        })
        manager = CompanionManager(
            buddyDictationManager: dictation,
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
            finderRunner: runner,
            voiceSession: session
        )
        defaults.removePersistentDomain(forName: suite)
    }

    private func press() {
        manager.handleShortcutTransitionForTesting(.pressed)
        manager.handleShortcutTransitionForTesting(.released)
    }

    private func start() async throws {
        press()
        for _ in 0..<500 where session.microphone != .listening { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.microphone == .listening)
    }

    private func say(_ words: String) { listener.finish(listener.begin(), words) }

    @Test func onePressStartsAndTheNextEnds() async throws {
        #expect(!listener.isOn && listener.starts == 0)
        try await start()
        press()
        #expect(session.microphone == .off && !listener.isOn)
        #expect(launches.value == 0)
    }

    /// Each of them would take the other's words.
    @Test func doesNotStartWhileDictationRecords() async throws {
        await dictation.startPersistentDictationFromMicrophoneButton(
            currentDraftText: "", updateDraftText: { _ in }, submitDraftText: { _ in }
        )
        #expect(dictation.isDictationInProgress)
        press()
        #expect(session.microphone == .off && listener.starts == 0)
        dictation.cancelCurrentDictation()
        try await start()
    }

    /// Muted, the session leaves the microphone to dictation.
    @Test func doesNotUnmuteWhileDictationRecords() async throws {
        try await start()
        session.toggleMute()
        await dictation.startPersistentDictationFromMicrophoneButton(
            currentDraftText: "", updateDraftText: { _ in }, submitDraftText: { _ in }
        )
        session.toggleMute()
        #expect(session.microphone == .muted && !listener.isOn)
        dictation.cancelCurrentDictation()
        session.toggleMute()
        #expect(session.microphone == .listening)
    }

    /// Dictation pastes into the field that has the keyboard.
    @Test(arguments: [true, false]) func opensNoFieldWhileDictationRecords(_ isActive: Bool) async throws {
        if isActive {
            try await start()
            session.toggleMute()
        }
        await dictation.startPersistentDictationFromMicrophoneButton(
            currentDraftText: "", updateDraftText: { _ in }, submitDraftText: { _ in }
        )
        session.beginTyping()
        #expect(!session.isTyping && session.isActive == isActive)
        #expect(session.message == "Finish dictating first.")
        let menu = LoreleiMenuBarController(
            companionManager: manager, actions: .init(openAgent: {}, openHistory: {}, openSettings: {})
        )
        #expect(menu.makeItems().prefix(2).map(\.isEnabled) == [isActive, false])

        dictation.cancelCurrentDictation()
        #expect(menu.makeItems().prefix(2).map(\.isEnabled) == [true, true])
        session.beginTyping()
        #expect(session.isTyping)
    }

    /// The keyboard may be in the document again when dictation begins.
    @Test func leavesTheKeyboardWhereItIsWhileDictationRecords() async throws {
        try await start()
        session.beginTyping()
        var requests = 0
        let watch = session.fieldRequests.sink { requests += 1 }
        defer { watch.cancel() }
        await dictation.startPersistentDictationFromMicrophoneButton(
            currentDraftText: "", updateDraftText: { _ in }, submitDraftText: { _ in }
        )
        session.beginTyping()
        #expect(requests == 0 && session.isTyping)
    }

    @Test func dictationNeverPastesIntoTheSessionsOwnField() async throws {
        try await start()
        session.beginTyping()
        session.hasKeyboard = { true }
        #expect(!manager.canStartSystemDictation)
        session.hasKeyboard = { false }
        #expect(manager.canStartSystemDictation)
    }

    @Test func escapeTwiceStopsTheWorkOnly() async throws {
        interpreter.slow["show these files in rows of text"] = SleepGate()
        try await start()
        say("show these files in rows of text")
        manager.handleEscape()
        #expect(session.work == .understanding)
        manager.handleEscape()
        #expect(session.work == .none)
        #expect(session.microphone == .listening)
    }

    // MARK: The trial, in one window only

    private func startTrial(_ lines: StringRecorder) {
        window.move(to: "file:///Users/test/Example/")
        #expect(manager.startFinderVoiceTrial(
            .init(folder: "/Users/test/Example", sentences: ["Sort by size"]), log: { lines.record($0) }
        ))
    }

    @Test func aTrialRunsTheSessionAndWritesDownNoWords() async throws {
        let lines = StringRecorder()
        startTrial(lines)
        try await start()
        let first = listener.begin()
        let second = listener.begin()
        listener.finish(first, "Hmm.")
        listener.finish(second, "Sort by size.")
        for _ in 0..<500 where session.work != .none { try await Task.sleep(for: .milliseconds(10)) }
        press()
        #expect(session.microphone == .off)
        #expect(lines.values.map { $0.replacing(try! Regex("^finder-voice: -?[0-9.]+ "), with: "") } == [
            "#0 ready", "#0 key down", "#0 press starts the session", "#0 listening",
            "#1 voice began", "#1 held", "#2 voice began", "#2 held",
            "#1 voice ended", "#1 words sentence=0", "#1 unfinished",
            "#2 voice ended", "#2 words sentence=1", "#2 request", "#2 reading phrase", "#2 understood change",
            "#2 pressed size", "#2 shown size", "#2 ended done place=same now=icons,size",
            "#2 key down", "#2 press ends the session"
        ])
        #expect(launches.value == 0)
    }

    /// Coming back does not start it again.
    @Test(arguments: [true, false]) func aTrialEndsWithItsWindow(_ isOtherApp: Bool) async throws {
        startTrial(StringRecorder())
        try await start()
        let voice = listener.begin()
        if isOtherApp { window.isFinderInFront = false } else { window.move(to: "file:///Users/test/Other/") }
        for _ in 0..<500 where session.isActive { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!session.isActive && !listener.isOn)

        window.isFinderInFront = true
        window.move(to: "file:///Users/test/Example/")
        listener.finish(voice, "Sort by size")
        press()
        #expect(!session.isActive)
        session.toggle()
        #expect(!session.isActive && listener.starts == 1)
        #expect(window.pressed.isEmpty)
    }

    @Test func aTrialKeepsTheWordsOnlyInTheFileItWasGiven() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "words-\(UUID().uuidString)")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let lines = StringRecorder()
        window.move(to: Self.example)
        #expect(manager.startFinderVoiceTrial(
            .init(folder: "/Users/test/Example", sentences: [], wordsFile: file.path), log: { lines.record($0) }
        ))
        try await start()
        say("What a lovely day")
        say("Sort by size")
        press()
        #expect(try String(contentsOf: file, encoding: .utf8) == "#1 What a lovely day\n#2 Sort by size\n")
        #expect(lines.values.first?.hasSuffix("keeps words") == true)
        #expect(!lines.values.contains { $0.contains("lovely") || $0.contains("Sort") })
    }

    private static let example = "file:///Users/test/Example/"

    private func waitForTheEnd() async throws {
        for _ in 0..<500 where session.isActive { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!session.isActive && !listener.isOn)
        #expect(session.target == nil && session.work == .none && session.message == nil)
    }

    /// The window is back in the test folder before anyone looks again, so
    /// only the look that found another one can end the trial.
    @Test(arguments: ["voice", "request", "end"]) func aTrialEndsWhoeverFindsAnotherFolder(_ look: String) async throws {
        interpreter.slow["show these files in rows of text"] = SleepGate()
        startTrial(StringRecorder())
        try await start()
        switch look {
        case "voice":
            window.glimpse = "file:///Users/test/Other/"
            _ = listener.begin()
            #expect(!session.isActive)
        case "request":
            let voice = listener.begin()
            window.glimpse = "file:///Users/test/Other/"
            listener.finish(voice, "Sort by size")
        default:
            // Nothing to change, so the read after the one for the request
            // is the one for the log.
            var reads = 0
            window.afterRead = { [window] in
                reads += 1
                if reads == 2 { window.glimpse = "file:///Users/test/Other/" }
            }
            say("Sort by kind")
        }
        try await waitForTheEnd()
        #expect(manager.finderCheckAbortForTesting != nil)
        window.afterRead = nil

        press()
        #expect(!session.isActive)
        session.toggle()
        #expect(!session.isActive)
        say("Sort by name")
        try await Task.sleep(for: .milliseconds(50))
        #expect(!session.isActive && listener.starts == 1)
        #expect(window.pressed.isEmpty)
    }

    @Test func aTrialDoesNotListenToAWindowItCannotRead() async throws {
        startTrial(StringRecorder())
        window.move(to: nil)
        press()
        #expect(session.microphone == .off)
        session.toggle()
        #expect(session.microphone == .off && listener.starts == 0)
        window.move(to: Self.example)
        try await start()
        session.toggleMute()
        window.move(to: nil)
        session.toggleMute()
        #expect(session.microphone == .muted && !listener.isOn)
        press()
        #expect(session.microphone == .off)
    }

    /// The microphone must not come on once the trial is over.
    @Test func aTrialLostWhileItStartsStaysSilent() async throws {
        startTrial(StringRecorder())
        var looks = 0
        window.beforePlace = { [window] in
            looks += 1
            // The shortcut and the session have looked, the panel has not.
            if looks == 3 { window.move(to: "file:///Users/test/Other/") }
        }
        press()
        window.beforePlace = nil
        #expect(looks == 3)
        try await Task.sleep(for: .milliseconds(50))
        #expect(listener.starts == 0)
        try await waitForTheEnd()
    }

    /// Asking for the microphone takes a while, and the window can go
    /// meanwhile. Off again right after is too late.
    @Test(arguments: ["file:///Users/test/Other/", nil])
    func aTrialLooksAgainBeforeItOpensTheMicrophone(_ folder: String?) async throws {
        startTrial(StringRecorder())
        access.beforeAnswer = { [window] in window.move(to: folder) }
        press()
        #expect(session.microphone == .starting)
        try await waitForTheEnd()
        #expect(listener.starts == 0)
    }

    @Test func dictationThatBeganMeanwhileKeepsTheMicrophone() async throws {
        var isDictating = false
        session.canListen = { !isDictating }
        access.beforeAnswer = { isDictating = true }
        press()
        try await waitForTheEnd()
        #expect(listener.starts == 0)
    }

    /// Finder may not tell its folder for a moment.
    @Test func aTrialOutlivesAMomentWithoutItsFolder() async throws {
        startTrial(StringRecorder())
        try await start()
        window.move(to: nil)
        let voice = listener.begin()
        try await Task.sleep(for: .milliseconds(100))
        window.move(to: Self.example)
        listener.finish(voice, "Sort by size")
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.microphone == .listening)
        #expect(window.pressed.isEmpty)
        say("Sort by name")
        for _ in 0..<500 where window.pressed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(window.pressed == [.sort(.name)])
    }

    @Test func aTrialEndsWhenItsWindowStaysUnreadable() async throws {
        startTrial(StringRecorder())
        try await start()
        window.move(to: nil)
        try await waitForTheEnd()
        window.move(to: Self.example)
        press()
        #expect(!session.isActive && listener.starts == 1)
    }

    /// Everyday use would act in whatever folder is in front.
    @Test func aRefusedTrialLeavesTheShortcutDead() async throws {
        window.move(to: "file:///Users/test/Other/")
        #expect(!manager.startFinderVoiceTrial(.init(folder: "/Users/test/Example", sentences: []), log: { _ in }))
        press()
        #expect(session.microphone == .off)
        session.toggle()
        #expect(session.microphone == .off && listener.starts == 0)
        #expect(launches.value == 0)

        startTrial(StringRecorder())
        try await start()
    }

    @Test func theShortcutIsDeadUntilTheTrialIsReady() async throws {
        try await start()
        manager.keepSpeechForFinderTrial()
        #expect(!session.isActive && !listener.isOn)
        press()
        #expect(session.microphone == .off && listener.starts == 1)
        startTrial(StringRecorder())
        try await start()
    }

    /// Whoever begins to speak is waiting for the work to be held.
    @Test func writingItDownTakesNoSecondLook() async throws {
        func looksAtAVoice() async throws -> Int {
            try await start()
            let before = window.reads
            let voice = listener.begin()
            let looks = window.reads - before
            listener.finish(voice, "")
            press()
            return looks
        }
        let everyday = try await looksAtAVoice()
        startTrial(StringRecorder())
        #expect(try await looksAtAVoice() == everyday)
    }

    /// Whatever Finder cannot do stays on this Mac.
    @Test func nothingIsHandedToCodex() async throws {
        try await start()
        interpreter.answers["Open the finder folder with my taxes and email it"] = .unsupported
        say("What is the weather like?")
        say("Open the finder folder with my taxes and email it")
        for _ in 0..<500 where session.work != .none { try await Task.sleep(for: .milliseconds(10)) }
        #expect(interpreter.asked.count == 1)
        #expect(launches.value == 0)
    }
}

struct SpokenRequestTests {
    private let start = ContinuousClock.now

    /// Parts of speech with these pauses, in milliseconds, before them.
    private func hear(_ parts: [(pause: Int, words: String)]) -> [SpokenRequest.Meaning] {
        var spoken = SpokenRequest()
        var time = start
        return parts.map { part in
            let began = time + .milliseconds(part.pause)
            time = began + .seconds(1)
            return spoken.hear(part.words, began: began, ended: time)
        }
    }

    /// Alone, 'by size' would do what was just ruled out.
    @Test func aNegationReachesOverAPause() {
        #expect(hear([(0, "Don't sort these files"), (400, "by size")]).last
            == .request("Don't sort these files by size", isAddressed: true))
        #expect(hear([(0, "Do not sort these files."), (400, "By size.")]).last
            == .request("Do not sort these files By size.", isAddressed: true))
    }

    /// Half a request may be all that was heard of the last one.
    @Test func aNewRequestDoesNotGoOnFromAnOldHalf() {
        var spoken = SpokenRequest()
        func hear(
            _ words: String, from began: Int, to ended: Int, isMoreComing: Bool = false, together: HeardSpeech.Together? = nil
        ) -> SpokenRequest.Meaning {
            spoken.hear(
                words, began: start + .milliseconds(began), ended: start + .milliseconds(ended),
                isMoreComing: isMoreComing, together: together
            )
        }
        #expect(hear("Switch", from: 0, to: 700) == .unfinished)
        #expect(hear("Show these", from: 4_600, to: 4_900, isMoreComing: true) == .unfinished)
        #expect(hear(
            "as a lift and sort by kind", from: 5_100, to: 6_800,
            together: .init(words: "Show these as a list and sort by kind", began: start + .milliseconds(4_600))
        ) == .request("Show these as a list and sort by kind", isAddressed: true))
    }

    /// 'List' alone is the rest of a request, 'list these files' is a new one.
    @Test(arguments: ["Show this as a", "Put these in a", "Can you make it a"])
    func aListAfterALongPauseCompletesARequest(_ half: String) {
        guard case .request("\(half) list.", _)? = hear([(0, half), (2_000, "list.")]).last else {
            Issue.record("'\(half)' and 'list' are one request")
            return
        }
        #expect(hear([(0, half), (2_000, "list these files by size")]).last
            == .request("list these files by size", isAddressed: true))
    }

    /// A 'no' is never dropped, however long the pause.
    @Test func aNewRequestStillGoesOnFromARefusal() {
        #expect(hear([(0, "Show these but do not"), (2_000, "sort by size")]).last
            == .request("Show these but do not sort by size", isAddressed: true))
    }

    @Test(arguments: ["actually no sort by size", "No sort by size", "sorry I meant sort by size"])
    func aCorrectionIsNoStory(_ words: String) {
        guard case .request(let text, _)? = hear([(0, "Sort by name"), (300, words)]).last else {
            Issue.record("'\(words)' is a request")
            return
        }
        #expect(!text.lowercased().contains("no sort"))
    }

    /// Whoever just said not to sort did not ask for anything that 'by size'
    /// could go on from.
    @Test(arguments: [1_500, 1_700, 4_000, 29_999]) func aNegationIsNoTopic(_ pause: Int) {
        #expect(hear([(0, "Don't sort these files."), (pause, "By size.")]).last == .nothing)
        #expect(hear([(0, "Sort by name."), (3_000, "Don't sort these files."), (pause, "By size.")]).last == .nothing)
        #expect(hear([(0, "Don't sort these files."), (pause, "Sort by size.")]).last
            == .request("Sort by size.", isAddressed: true))
        #expect(hear([(0, "Sort by name."), (pause, "By size.")]).last == .request("By size.", isAddressed: false))
    }

    /// What the last request led to decides what may go on from it.
    @Test func onlyWhatWasForFinderIsATopic() {
        func hearBySize(after first: String, _ outcome: FinderOutcome) -> SpokenRequest.Meaning {
            var spoken = SpokenRequest()
            _ = spoken.hear(first, began: start, ended: start)
            spoken.settle(outcome)
            return spoken.hear("By size", began: start + .seconds(3), ended: start + .seconds(4))
        }
        let request = SpokenRequest.Meaning.request("By size", isAddressed: false)
        #expect(hearBySize(after: "Don't sort by name, sort by kind", .done) == request)
        #expect(hearBySize(after: "Sort these files by color", .unsupported) == request)
        #expect(hearBySize(after: "Do not sort these files", .unsupported) == .nothing)
        #expect(hearBySize(after: "Sort by name", .unclear) == .nothing)
        #expect(hearBySize(after: "Put it in a list", .unsupported) == .nothing)
    }

    @Test(arguments: [
        ["Oh.", "Sorry, I meant icon view."], ["Oh sorry.", "I meant icon view."], ["Sorry, I meant icon view."],
        ["Oh.", "Um.", "Actually, icon view."], ["No.", "Icons."], ["Hmm.", "No, make it icons."]
    ]) func aCorrectionSurvivesHesitation(_ parts: [String]) {
        guard case .request(let text, _)? = hear([(0, "Switch to list view.")] + parts.map { (380, $0) }).last else {
            Issue.record("the correction is lost")
            return
        }
        #expect(text.lowercased().contains("icon"))
    }

    @Test func aPauseInsideAViewsNameIsNoNewRequest() {
        #expect(hear([(0, "Flip this over to list."), (400, "View and sort it by size.")]).last
            == .request("Flip this over to list View and sort it by size.", isAddressed: true))
        #expect(hear([(0, "Sort by size"), (400, "view from up there")]).last == .nothing)
    }

    @Test func aReasonTakesNothingBack() {
        #expect(hear([(0, "Switch to gallery view"), (400, "so I can see the pictures")]).last == .goOn)
        #expect(hear([(0, "Switch to gallery view"), (400, "so I can see the thumbnails better")]).last == .goOn)
        for other in ["so I can see them as icons", "so I can see no icons", "because I want it by size", "so I said wait", "so anyway I left"] {
            #expect(hear([(0, "Switch to gallery view"), (400, other)]).last != .goOn)
        }
        #expect(hear([(0, "so I can see the pictures")]) == [.nothing])
    }

    /// The second half has the shape of a request, the whole does not.
    @Test(arguments: [
        ["Could you boil the patient charts", "and arrange them by name before noon"],
        ["Whoever wrote the lunch orders didn't", "line them up in columns at all"],
        ["He took the boxes", "and then sort them by size"]
    ]) func talkGoesOnOverAPause(_ parts: [String]) {
        #expect(!hear(parts.map { (400, $0) }).contains { if case .request = $0 { true } else { false } })
    }

    @Test func aRequestAfterTalkIsStillOne() {
        #expect(hear([(0, "What a day"), (400, "Sort by name")]).last == .request("Sort by name", isAddressed: true))
        #expect(hear([(0, "What a day"), (3_000, "and sort by name")]).last
            == .request("and sort by name", isAddressed: true))
    }

    /// Saying nothing would leave the wrong order without a word.
    @Test func aLostCorrectionIsAskedFor() {
        #expect(hear([(0, "Sort by date created"), (400, "sorry"), (400, "I meant dig modified")]).last == .unclear)
        #expect(hear([(0, "What a day"), (400, "sorry"), (400, "I meant dig modified")]).last == .nothing)
        #expect(hear([(0, "Sort by date created"), (6_000, "wait"), (400, "the dog is out")]).last == .nothing)
    }

    @Test(arguments: ["Actually no, sword by tags.", "Oh wait, sword my tags", "Sorry, I meant dig modified"])
    func aCorrectionLostInOneBreathIsAskedFor(_ words: String) {
        #expect(hear([(0, "Sort by size."), (600, words)]).last == .unclear)
        #expect(hear([(0, "Sort by size."), (600, words), (2_000, "By tags.")]).last
            == .request("By tags.", isAddressed: false))
        #expect(hear([(0, "Sort by size."), (600, words), (2_000, "What a day"), (400, "by tags")]).last == .nothing)
        #expect(hear([(0, "What a day"), (600, words)]).last == .nothing)
    }

    @Test(arguments: [
        (["Sorry, I meant size."], "sort by size"), (["Sorry.", "I meant size."], "sort by size"),
        (["No.", "Kind."], "sort by kind"), (["Actually,", "tags"], "sort by tags"), (["No, by type please."], "sort by type"),
        (["Sorry, I meant icons."], "icon view"), (["No wait, the list."], "list view"), (["No, columns instead."], "column view"),
        (["Nope, icons."], "icon view"), (["No, as a list."], "list view"), (["Never mind, size instead."], "sort by size"),
        (["Scratch that.", "Tags."], "sort by tags")
    ]) func oneNameIsEnoughForACorrection(_ parts: [String], _ whole: String) {
        #expect(hear([(0, "Sort by name.")] + parts.map { (900, $0) }).last == .request(whole, isAddressed: true))
        #expect(hear([(0, "What a day.")] + parts.map { (900, $0) }).last == .nothing)
        if case .request = hear([(0, "Don't sort these files.")] + parts.map { (2_000, $0) }).last {
            Issue.record("nothing goes on from a refusal")
        }
    }

    private static let names = [
        "icons", "icon view", "list", "list view", "columns", "gallery view", "name", "size", "kind", "type", "tags", "date modified"
    ]

    /// 'No icons' and 'no, icons' sound the same, and the recognizer guesses
    /// the comma. So neither changes anything, and one more word settles it.
    @Test(arguments: ["No", "Oh no", "Actually no", "Sorry, no", "Wait, no", "No no", "Never mind", "Forget it", "Scratch that", "Forget it, no"], names)
    func aNameThatMayBeTakenBackIsAskedFor(_ cue: String, _ name: String) {
        for words in ["\(cue) \(name).", "\(cue), \(name).", "\(cue). \(name) please."] {
            let heard = hear([(0, "Show this as a list and sort by kind."), (900, words), (900, name)])
            #expect(heard[1] == .unclear, "\(words)")
            guard case .request = heard[2] else {
                Issue.record("'\(name)' answers the question after '\(words)'")
                continue
            }
            #expect(hear([(0, "Show this as a list and sort by kind."), (900, words), (900, words)]).last == .unclear)
        }
    }

    @Test(arguments: ["Never mind", "No, never mind", "Forget it,", "Never mind about"], ["icons", "list", "columns", "size", "kind", "tags"])
    func aNameThatIsTakenBackAsksForNothing(_ cue: String, _ name: String) {
        #expect(hear([(0, "Sort by name."), (900, "\(cue) the \(name)."), (900, name)]).suffix(2) == [.stop, .nothing])
    }

    /// What was asked for is no reason to take 'not size' for 'size'.
    @Test(arguments: ["No size.", "Not size.", "Never by size.", "Not by size."]) func aRefusalIsNoAnswer(_ words: String) {
        var spoken = SpokenRequest()
        _ = spoken.hear("Sort by", began: start, ended: start)
        #expect(spoken.giveUpWaiting(isCorrecting: false) == .sortByWhat)
        let meaning = spoken.hear(words, began: start + .seconds(3), ended: start + .seconds(4))
        if case .request(let text, _) = meaning, FinderPhraseParser.parse(text) != nil { Issue.record("'\(words)' sorts by size") }
    }

    @Test(arguments: ["No, one size fits all.", "Actually, that's very kind of you.", "No, the name is Bob.", "Size.", "Actually, name one."])
    func aNameAmongOtherWordsIsNoCorrection(_ words: String) {
        if case .request = hear([(0, "Sort by name."), (900, words)]).last { Issue.record("'\(words)' is talk") }
    }

    @Test func aNameIsNoCorrectionWhileMoreIsComing() {
        var spoken = SpokenRequest()
        _ = spoken.hear("Sort by size.", began: start, ended: start + .seconds(1))
        #expect(spoken.hear("No, name", began: start + .seconds(2), ended: start + .seconds(3), isMoreComing: true) == .unfinished)
        let rest = spoken.hear("one good reason", began: start + .milliseconds(3_300), ended: start + .seconds(4))
        if case .request = rest { Issue.record("it is talk") }
    }

    /// 'By size' after a misheard 'do not' may be what is not wanted.
    @Test func aLostNegationIsNoTopic() {
        #expect(hear([(0, "Sort by name."), (600, "Actually no, sword not by kind"), (2_000, "By size.")]).suffix(2)
            == [.unclear, .nothing])
    }

    @Test(arguments: [
        "No, I told him already", "Wait, the dog is out", "Actually, did you eat?", "No, thanks.", "Okay, lunch time",
        "No worries.", "Sorry, go ahead.", "Actually, let's get lunch.", "Sorry about that.",
        "No big deal.", "Wait, listen to this.", "Sorry, give me some space.", "Wait, heavy traffic ahead.",
        "Actually, what's his name?", "Sorry, wrong size."
    ]) func talkRightAfterARequestIsNoLostCorrection(_ words: String) {
        let heard = hear([(0, "Sort by size."), (600, words), (2_000, "By name.")])
        #expect(heard[1] != .unclear)
        #expect(heard[2] == .nothing)
    }

    /// Thinking about it is not talk.
    @Test(arguments: ["Actually,", "No, wait", "Hmm.", "Could you sort"]) func aPauseBeforeAChangeKeepsTheTopic(_ words: String) {
        #expect(hear([(0, "Sort by size."), (600, words), (5_000, "By name.")]).last
            == .request("By name.", isAddressed: false))
    }

    /// What was said is lost, so what answers it could be anything.
    @Test func aCorrectionWithNothingOfFinderInItIsAskedForButNotAnswered() {
        #expect(hear([(0, "Sort by size."), (600, "Sorry."), (400, "I meant dig"), (2_000, "By name.")]).suffix(2)
            == [.unclear, .nothing])
    }

    /// Two voices 300 ms apart, and what they are when heard as one.
    private func hear(_ first: String, _ second: String, together: String, isMoreComing: Bool = true) -> SpokenRequest.Meaning {
        var spoken = SpokenRequest()
        let next = start + .milliseconds(1_300)
        _ = spoken.hear(first, began: start, ended: start + .seconds(1), isMoreComing: isMoreComing)
        return spoken.hear(second, began: next, ended: next + .seconds(1), together: .init(words: together, began: start))
    }

    @Test func aSentenceWithAShortPauseIsReadAsAWhole() {
        #expect(hear("Show this folder as a", "lift and sort by tags.", together: "Show this folder as a list and sort by tags.")
            == .request("Show this folder as a list and sort by tags.", isAddressed: true))
        #expect(hear("Show this in columns.", "And sort by dig modified.", together: "Show this in columns and sort by date modified.", isMoreComing: false)
            == .request("Show this in columns and sort by date modified.", isAddressed: true))
    }

    /// Only the quick reading has the pause, and either may lose a 'not'.
    @Test func whatTakesSomethingBackCountsInEitherReading() {
        #expect(hear("Don't sort these", "by size.", together: "Sort these by size.") == .request("Don't sort these by size.", isAddressed: true))
        #expect(hear("Sort these by name", "switch to icons.", together: "Sort these by name but don't switch to icons.")
            == .request("Sort these by name but don't switch to icons.", isAddressed: true))
        #expect(hear("Sort by kind", "Stock.", together: "Sort by kind, stop.") == .stop)
        #expect(hear("Sort by kind", "Stop.", together: "Sort by kind stock.") == .stop)
    }

    /// What may change once a request was carried out and this was heard.
    private func changes(_ first: String, _ second: String, together: String) -> FinderGoal? {
        guard case .request(let text, _) = hear(first, second, together: together, isMoreComing: false) else { return nil }
        if let goal = FinderPhraseParser.parse(text) { return goal }
        // The model at its worst wants everything that was named.
        let all = FinderGoal(view: text.lowercased().contains("icon") ? .icons : nil, sort: text.contains("tags") ? .tags : .name)
        guard case .change(let ask) = FinderEvidence.request(all, from: text) else { return nil }
        return ask.goal()
    }

    @Test(arguments: ["no", "not", "don't use", "never"], ["And", "But", "Then", ""])
    func whatOneReadingRefusesIsNotDoneOnTheWordOfTheOther(_ negation: String, _ joiner: String) {
        let refused = "\(joiner) \(negation) icons.", asked = "\(joiner) icons."
        #expect(changes("Sort by name.", refused, together: "Sort by name \(asked)")?.view == nil)
        #expect(changes("Sort by name.", asked, together: "Sort by name \(refused)")?.view == nil)
        let refusedTags = "\(joiner) \(negation) tags.", askedTags = "\(joiner) by tags."
        #expect(changes("Switch to icon view.", refusedTags, together: "Switch to icon view \(askedTags)")?.sort == nil)
        #expect(changes("Switch to icon view.", askedTags, together: "Switch to icon view \(refusedTags)")?.sort == nil)
    }

    /// The name was misheard as well, so only the 'no' tells.
    @Test func aRefusalOfSomethingMisheardCounts() {
        #expect(changes("Sort by name.", "And no lift.", together: "Sort by name and list.")?.view == nil)
        #expect(changes("Sort by name.", "Icons.", together: "Sort by name, don't eye cons.")?.view == nil)
    }

    @Test func readingsThatRefuseDifferentThingsAreAskedAbout() {
        #expect(hear("Sort by name.", "And icons, no tags.", together: "Sort by name and tags, no icons.", isMoreComing: false) == .unclear)
    }

    /// Alone, 'make this a list' passes for talk.
    @Test func aRefusalCountsAfterWhatPassedForTalk() {
        #expect(changes("Make this a list.", "And by tags.", together: "Make this a list and no tags.")?.sort == nil)
        #expect(changes("Make this a list.", "And no tags.", together: "Make this a list and by tags.")?.sort == nil)
        #expect(hear("Make this a list.", "And arrange it by", together: "Make this a list and arrange it by kind.", isMoreComing: false)
            == .request("Make this a list and arrange it by kind.", isAddressed: true))
    }

    /// Only the whole has the 'no'. It takes nothing back but what was done,
    /// and needs no model.
    @Test(arguments: [
        ("By name.", "No, by name."), ("By name.", "no by name."), ("Sort by name.", "No, sort by name."),
        ("I meant name.", "No, I meant name."), ("Sorry, by name.", "No, sorry, by name."), ("By name instead.", "No, by name instead.")
    ])
    func aCorrectionIsNoRefusal(_ second: String, _ heardAsOne: String) {
        guard case .request(let text, _) = hear("Sort by size.", second, together: "Sort by size. \(heardAsOne)", isMoreComing: false) else {
            Issue.record("no request")
            return
        }
        #expect(FinderPhraseParser.parse(text) == FinderGoal(sort: .name))
    }

    @Test func aNoThatMayBeEitherIsAskedAbout() {
        #expect(hear("Switch to list view.", "Icon view.", together: "Switch to list view. No, icon view.", isMoreComing: false) == .unclear)
    }

    /// 'Stop' is easily a misheard 'sort', and that part was carried out.
    @Test func aMisheardSortRefusesNothing() {
        #expect(hear("Sort by size.", "By name.", together: "Stop by size by name.", isMoreComing: false) == .request("By name.", isAddressed: true))
    }

    @Test func aNoThatAsksForSomethingElseStillWorks() {
        #expect(changes("Sort by name.", "And no, icons instead.", together: "Sort by name and icons instead.")?.view == .icons)
        #expect(changes("Sort by name.", "And no, by size.", together: "Sort by name and by size.")?.sort == .size)
        #expect(changes("Sort by name.", "And icons.", together: "Sort by name and icons.") == FinderGoal(view: .icons, sort: .name))
    }

    @Test func theReadingWithMoreOfFinderInItCounts() {
        #expect(hear("Organize these by", "type and show them in a list.", together: "Organize these by Ty and show them in a list.")
            == .request("Organize these by type and show them in a list.", isAddressed: false))
    }

    /// 'Sort by name' was carried out before 'but don't' was heard.
    @Test(arguments: ["But", "But don't", ""]) func aNegationThatBeginsLateReachesTheRest(_ second: String) {
        var spoken = SpokenRequest()
        let times = [0, 1_300, 2_600].map { start + .milliseconds($0) }
        _ = spoken.hear("Sort by name.", began: times[0], ended: times[0] + .seconds(1))
        #expect(spoken.hear(
            second, began: times[1], ended: times[1] + .seconds(1),
            together: .init(words: "Sort these by name, but don't", began: times[0])
        ) == .unfinished)
        #expect(spoken.hear("switch to icons.", began: times[2], ended: times[2] + .seconds(1))
            == .request("Sort these by name, but don't switch to icons.", isAddressed: true))
    }

    @Test func aReadingOfOtherVoicesDoesNotCount() {
        var spoken = SpokenRequest()
        _ = spoken.hear("Sort by", began: start, ended: start + .seconds(1))
        let meaning = spoken.hear(
            "name", began: start + .milliseconds(2_300), ended: start + .seconds(3),
            together: .init(words: "noise name", began: start + .milliseconds(1_900))
        )
        #expect(meaning == .request("Sort by name", isAddressed: true))
    }

    @Test func umInsideARequestIsNothing() {
        #expect(hear([(0, "Could you, uh, sort everything in here by tags?")])
            == [.request("Could you, uh, sort everything in here by tags?", isAddressed: false)])
        #expect(hear([(0, "Sort by name, um")]) == [.unfinished])
    }

    @Test func talkAfterHesitationIsStillTalk() {
        let request = SpokenRequest.Meaning.request("Switch to list view.", isAddressed: true)
        #expect(hear([(0, "Switch to list view."), (380, "Oh."), (380, "I have to go"), (380, "by size")])
            == [request, .unfinished, .nothing, .nothing])
        #expect(hear([(0, "Oh."), (380, "by size")]) == [.unfinished, .nothing])
        #expect(hear([(0, "Sort by"), (380, "uh"), (380, "name")]).last == .request("Sort by name", isAddressed: true))
    }

    @Test func laterItIsARequestOfItsOwn() {
        #expect(hear([(0, "Don't sort these files."), (400, "Put the photo on the shelf instead.")]).last == .nothing)
        #expect(hear([(0, "Don't sort by name."), (400, "Sort by size.")]).last
            == .request("Sort by size.", isAddressed: true))
        #expect(hear([(0, "Don't sort these files"), (40_000, "by size")]).last == .nothing)
    }

    @Test func whatFollowsARequestAtOnceBelongsToIt() {
        #expect(hear([(0, "Sort by name"), (400, "and open the first one")]).last
            == .request("and open the first one", isAddressed: true))
        #expect(hear([(0, "Sort by name"), (4000, "and open the first one")]).last == .nothing)
    }

    /// Said slowly, it is still one request.
    @Test(arguments: [
        ("Could you sort these", "by size please", "Could you sort these by size please"),
        ("Please show these", "files as a list", "Please show these files as a list"),
        ("Can you please change", "the view to icons", "Can you please change the view to icons")
    ]) func aRequestWaitsUntilItSaysHow(_ first: String, _ rest: String, _ whole: String) {
        #expect(hear([(0, first), (2_000, rest)]) == [.unfinished, .request(whole, isAddressed: true)])
        #expect(hear([(0, first), (9_000, "What a day")]) == [.unfinished, .nothing])
    }

    @Test func somethingFinderHasNotIsWholeAsWell() {
        #expect(hear([(0, "Sort these files by color")]) == [.request("Sort these files by color", isAddressed: true)])
    }

    @Test(arguments: ["sort by", "Actually,", "Show this as", "No, wait", "Can you", "ordered by file"])
    func waitsForTheRest(_ words: String) {
        #expect(hear([(0, words)]) == [.unfinished])
    }

    @Test(arguments: ["Sort by name, please.", "Show columns instead.", "Pop this into icon view for me"])
    func doesNotWaitWhenItIsWhole(_ words: String) {
        guard case .request? = hear([(0, words)]).first else {
            Issue.record("'\(words)' is a request")
            return
        }
    }

    @Test(arguments: [
        "It drives me crazy when you don't sort the silverware by kind in the tray.",
        "This Saturday I'm organizing the garage tools by type on the pegboard."
    ]) func aStoryRightAfterARequestIsStillOne(_ words: String) {
        #expect(hear([(0, "Sort by size."), (600, words)]).last == .nothing)
    }

    @Test(arguments: ["This by name", "It as a list, please.", "These files by kind", "Everything sorted by tags"])
    func aShortRequestCanSayWhatItIsAbout(_ words: String) {
        guard case .request = hear([(0, "Sort by size."), (900, words)]).last else {
            Issue.record("'\(words)' goes on from the last request")
            return
        }
    }

    @Test func stopAndStopListeningDiffer() {
        #expect(hear([(0, "Stop.")]) == [.stop])
        #expect(hear([(0, "Never mind")]) == [.stop])
        #expect(hear([(0, "Sort by size, stop.")]) == [.stop])
        #expect(hear([(0, "Sort by size, actually never mind")]) == [.stop])
        #expect(hear([(0, "Stop listening.")]) == [.endSession])
        #expect(hear([(0, "Hey, stop clicking your pen")]) == [.nothing])
    }
}

struct VoiceActivityDetectorTests {
    private func events(_ levels: [(level: Float, slices: Int)]) -> [(VoiceActivityDetector.Event, slice: Int)] {
        var detector = VoiceActivityDetector()
        return levels.flatMap { Array(repeating: $0.level, count: $0.slices) }.enumerated()
            .compactMap { index, level in detector.hear(level).map { ($0, index + 1) } }
    }

    @Test func noticesAVoiceIn60msAndAPauseIn200ms() {
        let events = events([(0.0005, 50), (0.05, 25), (0.0005, 50)])
        #expect(events.map(\.0) == [.began, .paused])
        #expect(events.map(\.slice) == [53, 85])
    }

    @Test func ignoresAClickAndTheGapInsideAWord() {
        #expect(events([(0.0005, 50), (0.2, 2), (0.0005, 50)]).isEmpty)
        #expect(events([(0.0005, 50), (0.05, 10), (0.0005, 6), (0.05, 10)]).map(\.0) == [.began])
    }

    /// A fan is not a voice for long, and a voice still stands out from it.
    @Test func getsUsedToNoise() {
        #expect(events([(0.0005, 50), (0.008, 1000), (0.06, 25), (0.008, 50)]).map(\.0)
            == [.began, .paused, .began, .paused])
    }

    /// A microphone can start without any sound, and no room is that quiet.
    @Test func learnsTheRoomAfterASilentStart() throws {
        let events = events([(0, 15), (0.006, 400), (0.06, 25), (0.006, 50)])
        #expect(events.map(\.0) == [.began, .paused, .began, .paused])
        #expect(try #require(events.dropFirst().first).slice < 150)
    }

    /// Noise is uneven. One quiet moment tells nothing about the room.
    @Test func aQuietMomentDoesNotMakeNoiseAVoice() {
        let events = events([(0.006, 200), (0.0005, 1), (0.06, 25), (0.006, 200)])
        #expect(events.suffix(2).map(\.0) == [.began, .paused])
        #expect(events.last?.slice == 200 + 1 + 25 + 10)
    }
}

struct LoudnessTests {
    private func loudness(of hertz: Float) -> Float {
        var loudness = Loudness()
        // The first second is for the filter to settle.
        return (0..<100).map { slice in
            loudness.hear((0..<320).map { Int16(sin(2 * .pi * hertz * Float(slice * 320 + $0) / 16_000) * 3_277) })
        }.last!
    }

    @Test func hearsAVoiceAndNotTheHumOfAFan() {
        #expect(abs(loudness(of: 500) - 0.0707) < 0.002)
        #expect(loudness(of: 40) < 0.0707 / 10)
    }
}

struct SpeechPartsTests {
    private let now = ContinuousClock.now

    private func words(_ heard: [HeardSpeech]) -> [String?] {
        heard.map { if case .words(let words, _, _, _) = $0 { words } else { "?" } }
    }

    private func word(_ text: String, _ start: Int64, _ end: Int64) -> SpeechParts.Word {
        SpeechParts.Word(text: text, start: start, end: end)
    }

    /// The recognizer works in steps of 960 samples, so it reports an end of
    /// 87040 for speech that ended at 86720.
    @Test func wordsStayWithTheirSpeechWhenTheirEndIsRoundedUp() {
        var parts = SpeechParts()
        parts.pause(at: 86_720, began: now, ended: now)
        parts.add(word("in a list", 52_640, 87_040))
        #expect(words(parts.finish(through: 87_040)) == ["in a list"])
        parts.add(word(" by file type", 87_040, 111_360))
        parts.pause(at: 111_040, began: now, ended: now)
        #expect(words(parts.finish(through: 111_360)) == ["by file type"])
    }

    @Test func joinsWordsThatCameBeforeThePause() {
        var parts = SpeechParts()
        parts.add(word("sort by", 100, 500))
        parts.pause(at: 1_000, began: now, ended: now)
        parts.add(word("name", 600, 900))
        #expect(words(parts.finish(through: 1_000)) == ["sort by name"])
    }

    @Test func unfinishedWordsAreNotPassedOff() {
        var parts = SpeechParts()
        parts.add(word("sort by", 100, 500))
        parts.pause(at: 1_000, began: now, ended: now)
        #expect(words(parts.finish(through: 500)).isEmpty)
        #expect(words(parts.giveUp(at: 1_000)) == [nil])
        #expect(words(parts.finish(through: 1_000)).isEmpty)
    }

    @Test(arguments: [true, false]) func aLateWordDoesNotJoinTheNextPart(_ isGivenUp: Bool) {
        var parts = SpeechParts()
        parts.pause(at: 16_000, began: now, ended: now)
        _ = isGivenUp ? parts.giveUp(at: 16_000) : parts.finish(through: 16_000)
        parts.add(word("sort by size", 14_200, 15_990))
        parts.pause(at: 24_000, began: now, ended: now)
        #expect(words(parts.finish(through: 24_000)) == [""])
    }

    /// A part owns the words that start in it, also after it is gone.
    @Test(arguments: ["drop", "give up", "finish"]) func aLateWordOverTheEdgeIsOld(_ how: String) {
        var parts = SpeechParts()
        parts.pause(at: 16_000, began: now, ended: now)
        switch how {
        case "drop": parts.drop(through: 16_000)
        case "give up": _ = parts.giveUp(at: 16_000)
        default: _ = parts.finish(through: 16_000)
        }
        parts.add(word("old", 15_680, 16_640))
        parts.add(word("new", 16_000, 16_960))
        parts.pause(at: 24_000, began: now, ended: now)
        #expect(words(parts.finish(through: 24_000)) == ["new"])
    }

    @Test func aPairHasNothingFromBeforeIt() {
        var pairs = SpeechParts()
        pairs.add(word("what a day", 0, 8_000))
        pairs.add(word("sort by", 10_000, 14_000))
        pairs.pause(at: 24_000, from: 9_600, began: now, ended: now)
        pairs.add(word("name", 18_000, 22_000))
        #expect(words(pairs.finish(through: 24_000)) == ["sort by name"])
    }

    @Test func droppedSpeechNeverComesBack() {
        var parts = SpeechParts()
        parts.drop(through: 1_000)
        parts.add(word("sort by size", 100, 900))
        parts.pause(at: 2_000, began: now, ended: now)
        parts.add(word("sort by name", 1_040, 1_900))
        #expect(words(parts.finish(through: 2_000)) == ["sort by name"])
    }
}

struct SpeechQueueTests {
    private let first = ContinuousClock.now
    private var second: ContinuousClock.Instant { first + .seconds(1) }

    @Test func wordsWaitForThePairAndKeepTheirOrder() {
        var queue = SpeechQueue()
        let third = first + .seconds(2)
        queue.expect(second, togetherWith: first)
        queue.add("sort", began: first, ended: first)
        #expect(queue.next() == [.words("sort", began: first, ended: first)])
        queue.add("bye name", began: second, ended: second)
        queue.add("stop", began: third, ended: third)
        #expect(queue.next().isEmpty)
        queue.settle(second, together: "sort by name")
        #expect(queue.next() == [
            .words("bye name", began: second, ended: second, together: .init(words: "sort by name", began: first)),
            .words("stop", began: third, ended: third)
        ])
    }

    @Test(arguments: [true, false]) func aPairThatNeverComesHoldsNothingUp(_ isEarly: Bool) {
        var queue = SpeechQueue()
        queue.expect(second, togetherWith: first)
        if isEarly { queue.settle(second, together: nil) }
        queue.add("by name", began: second, ended: second)
        if !isEarly { queue.settle(second, together: nil) }
        #expect(queue.next() == [.words("by name", began: second, ended: second)])
        queue.settle(second, together: "too late")
        #expect(queue.next().isEmpty)
    }
}

/// Without `open`, as when the recognizer is not ready yet.
struct SpeechEngineTests {
    private let engine: SpeechEngine
    private let heard: AsyncStream<HeardSpeech>
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    init() {
        let (heard, continuation) = AsyncStream<HeardSpeech>.makeStream()
        self.heard = heard
        engine = SpeechEngine(heard: continuation)
    }

    /// A voice has a short gap in every syllable or two. A steady sound is a fan.
    private func play(_ seconds: Double, loud: Bool) {
        for slice in 0..<Int(seconds / 0.02) {
            let isLoud = loud && slice % 20 < 15
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320)!
            buffer.frameLength = 320
            for index in 0..<320 { buffer.int16ChannelData![0][index] = isLoud ? (index % 2 == 0 ? 3_000 : -3_000) : 3 }
            engine.hear(buffer)
        }
    }

    private func kinds() async -> [String] {
        engine.close()
        var kinds: [String] = []
        for await speech in heard {
            switch speech {
            case .voiceBegan: kinds.append("began")
            case .words(let words, _, _, _): kinds.append(words ?? "not heard")
            case .failed: kinds.append("failed")
            }
        }
        return kinds
    }

    @Test func keepsNoMoreSoundThanItSays() async {
        play(1, loud: false)
        for _ in 0..<40 {
            play(1, loud: true)
            #expect(engine.keptSeconds <= 12.5)
        }
        play(1, loud: false)
        #expect(await kinds() == ["began", "not heard"])
    }

    @Test func aLostMicrophoneIsToldOnce() async {
        engine.fail()
        engine.fail()
        #expect(await kinds() == ["failed"])
    }

    /// The rest of a voice whose beginning is lost is no request.
    @Test func aNewVoiceIsHeardAfterALostOne() async {
        play(1, loud: false)
        play(20, loud: true)
        play(2, loud: false)
        play(1, loud: true)
        play(2, loud: false)
        #expect(await kinds() == ["began", "not heard", "began"])
    }

    @Test func muteAndTheEndKeepNothing() {
        play(1, loud: false)
        play(3, loud: true)
        #expect(engine.keptSeconds > 3)
        engine.dropSpeech()
        #expect(engine.keptSeconds == 0)
        play(3, loud: true)
        engine.close()
        #expect(engine.keptSeconds == 0)
    }
}
