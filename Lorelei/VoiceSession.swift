//
//  VoiceSession.swift
//  Lorelei
//
//  Talk to Finder without touching the keyboard again. Speech is heard until
//  the session ends, and every voice first holds whatever is being done.
//

import AppKit
import Combine
import Foundation

@MainActor
final class VoiceSession: ObservableObject {
    enum Microphone: Equatable {
        case off, starting, listening, muted, pausedForTyping
    }

    enum Work: Equatable {
        case none
        case understanding
        case changing(FinderStep)
    }

    /// The microphone and the work are separate: Mute leaves the work alone,
    /// and Stop leaves the microphone on.
    @Published private(set) var microphone = Microphone.off {
        didSet { if microphone != oldValue { watchStart() } }
    }
    @Published private(set) var work = Work.none {
        didSet { if (work == .none) != (oldValue == .none) { watchWork() } }
    }
    @Published private(set) var request: String?
    @Published private(set) var isSlowToStart = false
    @Published private(set) var isSlow = false
    @Published private(set) var isTyping = false
    let fieldFocusRequests = PassthroughSubject<Void, Never>()
    /// The folder a request would act on. Nil when Finder is not in front.
    @Published private(set) var target: String?
    @Published private(set) var message: String?
    /// More about the message, such as the words that were heard.
    @Published private(set) var detail: String?
    /// The message says that the window is as wanted.
    @Published private(set) var isDone = false
    @Published private(set) var overheard: String?

    var isActive: Bool { microphone != .off }
    var level: Float { microphone == .listening ? listener.level : 0 }

    /// A sign that nobody sits at this Mac any more.
    struct Absence {
        let center: NotificationCenter
        let name: Notification.Name

        /// The lock screen tells only the distributed center.
        static let all = [
            NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ].map { Absence(center: NSWorkspace.shared.notificationCenter, name: $0) }
            + [Absence(center: DistributedNotificationCenter.default(), name: .init("com.apple.screenIsLocked"))]
    }

    private let runner: FinderCommandRunner
    private let listener: any SpeechListening
    private let requestAccess: () async -> Bool
    private let absences: [Absence]
    private let messageDuration: Duration
    private let overheardDuration: Duration
    private let slowAfter: Duration
    private let mostWordsOverheard = 4
    private let slowStartAfter = Duration.milliseconds(150)
    private let doneDuration = Duration.milliseconds(1500)
    /// Nothing moved in the window, so this is all there is to notice.
    private let unchangedDuration = Duration.milliseconds(2500)

    private struct Voice {
        let began: ContinuousClock.Instant
        /// Where the user was looking when they started to speak.
        let place: FinderWindowState.Place?
        let isFinderInFront: Bool
        var isTyped = false
    }

    private enum Listening { case off, starting, on }
    private var listening = Listening.off
    private var isTypedOnly: Bool { isActive && listening == .off }

    private var spoken: SpokenRequest
    /// Where the words in `spoken` were said. They mean nothing elsewhere.
    private var spokenPlace: FinderWindowState.Place?
    /// Voices whose words have not come yet, oldest first.
    private var voices: [Voice] = []
    /// Voices from before the last Stop, Mute or start do not count, however
    /// late they are heard of.
    private var deafUntil = ContinuousClock.now
    private(set) var isAsking = false
    /// False while something else has the microphone.
    var canListen: () -> Bool = { true }
    var canType: () -> Bool = { true }
    var hasKeyboard: () -> Bool = { false }
    /// What the current request changed so far.
    private var taken: [FinderStep] = []
    /// The request that a new voice may hold.
    private var lastRequest = (text: "", isAddressed: false)
    /// Changes when a session starts or ends.
    private var epoch = UUID()
    private var run = UUID()
    private var waiting: Task<Void, Never>?
    private var hiding: Task<Void, Never>?
    private var fading: Task<Void, Never>?
    private var watching: Task<Void, Never>?
    private var slowStart: Task<Void, Never>?
    private var slowWork: Task<Void, Never>?
    /// Undo what listens for the user leaving.
    private var endings: [() -> Void] = []
#if DEBUG
    /// Kinds and times, never words.
    var onEvent: ((String) -> Void)?
    var onSpeech: ((HeardSpeech) -> Void)?
#endif

    init(
        runner: FinderCommandRunner,
        listener: any SpeechListening,
        requestAccess: @escaping () async -> Bool = { true },
        absences: [Absence] = Absence.all,
        patience: Duration = .milliseconds(1500),
        messageDuration: Duration = .seconds(4),
        overheardDuration: Duration = .milliseconds(1500),
        slowAfter: Duration = .milliseconds(250)
    ) {
        self.runner = runner
        self.listener = listener
        self.requestAccess = requestAccess
        self.absences = absences
        spoken = SpokenRequest(patience: patience)
        self.messageDuration = messageDuration
        self.overheardDuration = overheardDuration
        self.slowAfter = slowAfter
    }

    // MARK: What the user can do

    func toggle() {
        if isTypedOnly {
            isTyping = false
            resumeListening()
        } else if isActive { end() } else { start() }
    }

    func start() {
        begin(as: .starting)
        if isActive { openMicrophone() }
    }

    private func begin(as microphone: Microphone) {
        guard !isActive, canListen() else { return }
        epoch = UUID()
        deafUntil = .now
        self.microphone = microphone
        hideMessage()
        refreshTarget()
        guard isActive else { return }
        runner.onStep = { [weak self] in
            self?.work = .changing($0)
            self?.taken.append($0)
        }
        watching = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.refreshTarget()
            }
        }
        endings = absences.map { absence in
            let observer = absence.center.addObserver(forName: absence.name, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.end() }
            }
            return { absence.center.removeObserver(observer) }
        }
    }

    private func openMicrophone() {
        let epoch = epoch
        listening = .starting
        Task {
            guard await requestAccess() else {
                guard self.epoch == epoch else { return }
                end()
                show(Self.needsMicrophone)
                return
            }
            guard self.epoch == epoch else { return }
            // Asking takes a while.
            guard canListen() else { return end() }
            do {
                try await listener.start(vocabulary: Self.vocabulary) { [weak self] in self?.hear($0, in: epoch) }
                guard self.epoch == epoch else { return }
                listening = .on
                if microphone == .starting { microphone = .listening } else { listener.mute() }
                note("listening")
            } catch {
                guard self.epoch == epoch else { return }
                LoreleiDiagLog.log("voice session: could not start \(type(of: error))")
                end()
                show("I can't listen right now. Try again.")
            }
        }
    }

    func toggleMute() {
        switch microphone {
        case .listening:
            listener.mute()
            // What was accepted goes on. What was only begun does not, nor
            // what a voice held.
            forgetSpeech()
            microphone = .muted
        case .pausedForTyping:
            microphone = .muted
        case .muted where isTyping && listening != .off:
            microphone = .pausedForTyping
        case .muted:
            isTyping = false
            resumeListening()
        case .off, .starting:
            break
        }
    }

    private func resumeListening() {
        microphone = .muted
        guard canListen() else { return show("Finish dictating first.") }
        deafUntil = .now
        switch listening {
        case .on:
            do {
                try listener.unmute()
                microphone = .listening
            } catch {
                show("I can't listen right now. Try again.")
            }
        case .starting:
            microphone = .starting
        case .off:
            microphone = .starting
            openMicrophone()
        }
    }

    /// Ends the work, not the listening.
    func stopWork() {
        let wasWorking = work != .none || runner.isHolding
        forgetSpeech()
        endWork()
        if wasWorking { show("Stopped", for: doneDuration) } else { endIfOnlyTyped() }
    }

    func beginTyping() {
        guard canType() else { return show("Finish dictating first.") }
        guard !isTyping else { return fieldFocusRequests.send() }
        if !isActive { begin(as: .muted) }
        guard isActive else { return }
        isTyping = true
        guard microphone == .listening || microphone == .starting else { return }
        if microphone == .listening { listener.mute() }
        voices = []
        deafUntil = .now
        if !isAsking { forgetWords() }
        microphone = .pausedForTyping
    }

    func endTyping() {
        guard isTyping else { return }
        isTyping = false
        if microphone == .pausedForTyping { resumeListening() }
        endIfOnlyTyped()
    }

    func submit(_ text: String) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isTyping, !words.isEmpty else { return }
        hold(for: .now, isTyped: true)
        guard isActive, let voice = voices.popLast() else { return }
        isTyping = false
        take(words, together: nil, from: voice, ended: .now)
        if microphone == .pausedForTyping { resumeListening() }
        endIfOnlyTyped()
    }

    private func endIfOnlyTyped() {
        guard isTypedOnly, !isTyping, work == .none, message == nil else { return }
        end()
    }

    private func endWork() {
        forgetWords()
        run = UUID()
        runner.stop()
        work = .none
        hideMessage()
    }

    func end() {
        guard isActive else { return }
        epoch = UUID()
        listener.stop()
        listening = .off
        isTyping = false
        forgetSpeech()
        endWork()
        microphone = .off
        target = nil
        watching?.cancel()
        endings.forEach { $0() }
        endings = []
    }

    // MARK: What is heard

    private func hear(_ speech: HeardSpeech, in epoch: UUID) {
        guard epoch == self.epoch else { return }
#if DEBUG
        onSpeech?(speech)
#endif
        switch speech {
        case .voiceBegan(let time):
            guard time >= deafUntil, microphone == .listening || microphone == .starting else { return }
            hold(for: time)
        case .words(let words, let began, let ended, let together):
            guard let index = voices.firstIndex(where: { $0.began == began }) else { return }
            take(words, together: together, from: voices.remove(at: index), ended: ended)
        case .failed:
            end()
            show("I stopped hearing you. Start again.")
        }
    }

    /// Before knowing what is said: it may be 'stop'.
    private func hold(for began: ContinuousClock.Instant, isTyped: Bool = false) {
        let isFinderInFront = runner.beginListening(keepingHeld: true)
        // Nothing more is sent from here on.
        note(work == .none ? "held" : "held work")
        voices.append(Voice(began: began, place: runner.listeningPlace, isFinderInFront: isFinderInFront, isTyped: isTyped))
        waiting?.cancel()
        work = .none
        refreshTarget()
    }

    private func take(_ words: String?, together: HeardSpeech.Together?, from voice: Voice, ended: ContinuousClock.Instant) {
        // A place that cannot be told may be another one.
        if voice.place?.folder == nil || voice.place != spokenPlace { forgetWords() }
        spokenPlace = voice.place
        guard let words else { return misunderstand("cut short") }
        let isMoreComing = !voices.isEmpty
        let meaning = spoken.hear(words, began: voice.began, ended: ended, isMoreComing: isMoreComing, together: together)
        if isAsking, !spoken.isAsking { hideMessage() }
        switch meaning {
        case .nothing where voice.isTyped:
            carryOut(words, isAddressed: true, saidBy: voice)
        case .nothing where words.isEmpty && spoken.asksAt != nil && !runner.isHolding:
            if !isMoreComing, let request = spoken.wholeRequest {
                // It may have been 'stop', so the request is not carried out.
                note("misunderstood, no words after a request")
                forgetWords()
                if voice.isFinderInFront { show(SpokenRequest.Question.again.rawValue, detail: Self.quoted(request)) }
                return
            }
            // A cough does not end the sentence, nor give it more time.
            note("ignored")
            if !isMoreComing { waitForTheRest() }
        case .nothing:
            // Nothing is taken up again by itself. 'Stop' has been heard as
            // no words at all.
            if !isMoreComing, runner.isHolding {
                misunderstand(words.isEmpty ? "no words" : "other words", heard: words)
            } else {
                note("ignored")
                if voice.isFinderInFront { overhear(words) }
            }
        case .unclear:
            note("misunderstood, a correction")
            waiting?.cancel()
            if let question = spoken.question {
                ask(question, heard: words)
            } else {
                runner.dropHeld()
                show(SpokenRequest.Question.again.rawValue, detail: Self.quoted(words))
            }
        case .unfinished where voice.isTyped:
            note("unfinished")
            if voice.isFinderInFront, let question = spoken.giveUpWaiting(isCorrecting: runner.isHolding) {
                ask(question, heard: words)
            } else {
                spoken.forget()
                carryOut(words, isAddressed: true, saidBy: voice)
            }
        case .unfinished:
            note("unfinished")
            if !isMoreComing { waitForTheRest() }
        case .stop:
            note("stop")
            let wasWorking = runner.isHolding
            endWork()
            if wasWorking { show("Stopped", for: doneDuration) }
        case .endSession:
            note("end")
            end()
        case .request(let text, let isAddressed):
            carryOut(text, isAddressed: isAddressed || voice.isTyped, saidBy: voice)
        case .goOn:
            note("go on")
            if !isMoreComing, runner.isHolding {
                carryOut(lastRequest.text, isAddressed: lastRequest.isAddressed, saidBy: voice, goingOn: true)
            }
        }
    }

    private func carryOut(_ text: String, isAddressed: Bool, saidBy voice: Voice, goingOn: Bool = false) {
        guard voice.isFinderInFront else {
            note("no finder")
            if isAddressed { show("Go to a Finder window first.") }
            return
        }
        hideMessage()
        note("request")
        let earlier = lastRequest.text
        lastRequest = (text, isAddressed)
        let id = UUID()
        run = id
        request = text
        work = .understanding
        if !goingOn { taken = [] }
        let outcome = runner.start(text, saidIn: voice.place)
        Task {
            let outcome = await outcome.value
            guard run == id else { return }
            note("ended \(outcome.debugLabel)")
            guard run == id else { return }
            work = .none
            guard outcome != .interrupted else { return }
            spoken.settle(outcome)
            switch outcome {
            case .unclear:
                ask(spoken.askAgain(after: earlier.isEmpty ? text : earlier), heard: text)
            case .incomplete:
                if let question = spoken.question { ask(question, heard: text) } else { runner.dropHeld() }
            case .unsupported:
                // The words tell what Finder cannot do from what was misheard.
                if isAddressed, let message = outcome.message { show(message, detail: Self.quoted(text)) }
            case .answer:
                if isAddressed, let message = outcome.message { show(message) }
            case .already(let goal) where taken.isEmpty:
                show(
                    goal.view.map { "Already in \($0.label) view" } ?? "Already sorted",
                    detail: goal.sort.map { Self.label(for: .sort($0)) }, for: unchangedDuration, isDone: true
                )
            case .done, .already:
                // The change itself takes a blink. This says what was understood.
                let labels = taken.map(Self.label)
                show(labels[0], detail: labels.dropFirst().last, for: doneDuration, isDone: true)
            case .stopped where taken.isEmpty:
                show("Nothing changed", for: unchangedDuration)
            default:
                if let message = outcome.message { show(message) }
            }
            endIfOnlyTyped()
        }
    }

    private func waitForTheRest() {
        guard let asksAt = spoken.asksAt else { return }
        waiting = Task {
            try? await Task.sleep(until: asksAt, clock: .continuous)
            guard !Task.isCancelled else { return }
            // Outside Finder there is nothing to ask about.
            if let question = spoken.giveUpWaiting(isCorrecting: runner.isHolding), spokenPlace != nil {
                ask(question)
            } else if runner.isHolding {
                misunderstand("no rest")
            }
        }
    }

    /// Something was said over a request and it is not known what.
    private func misunderstand(_ reason: String, heard words: String = "") {
        note("misunderstood, \(reason)")
        let wasHolding = runner.isHolding
        forgetWords()
        if wasHolding, lastRequest.isAddressed { show(SpokenRequest.Question.again.rawValue, detail: Self.quoted(words)) }
    }

    private func forgetSpeech() {
        voices = []
        deafUntil = .now
        forgetWords()
    }

    /// Nothing said so far counts for what comes next. What it held goes too:
    /// nothing else would end it, and the next request would take it over.
    private func forgetWords() {
        waiting?.cancel()
        spoken.forget()
        runner.dropHeld()
        if isAsking { hideMessage() }
    }

    // MARK: What is shown

    /// What was held stays for the answer, except for what is asked about.
    private func ask(_ question: SpokenRequest.Question, heard words: String = "") {
        note("asked")
        if let part = question.part { runner.keepHeld(besides: part) } else { runner.dropHeld() }
        show(question.rawValue, detail: Self.quoted(words), for: messageDuration * 2, isQuestion: true)
        if listening == .off, canType() { beginTyping() }
    }

    private static func quoted(_ words: String) -> String? {
        let words = words.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
        return words.isEmpty ? nil : "'\(words)'"
    }

    private func hideMessage() {
        hiding?.cancel()
        clearMessage()
    }

    private func overhear(_ words: String) {
        guard message == nil, work == .none, words.split(separator: " ").count <= mostWordsOverheard, let quoted = Self.quoted(words) else { return }
        fading?.cancel()
        overheard = quoted
        fading = Task {
            try? await Task.sleep(for: overheardDuration)
            if !Task.isCancelled { overheard = nil }
        }
    }

    private func clearMessage() {
        fading?.cancel()
        overheard = nil
        message = nil
        detail = nil
        isDone = false
        isAsking = false
    }

    private func show(
        _ text: String, detail: String? = nil, for duration: Duration? = nil, isDone: Bool = false, isQuestion: Bool = false
    ) {
        hideMessage()
        if !isQuestion { spoken.dropQuestion() }
        isAsking = isQuestion
        message = text
        self.detail = detail
        self.isDone = isDone
        hiding = Task {
            try? await Task.sleep(for: duration ?? messageDuration)
            // Someone may be answering it.
            while !voices.isEmpty || isTyping && isAsking, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            guard !Task.isCancelled else { return }
            clearMessage()
            spoken.dropQuestion()
            if work == .none, voices.isEmpty { runner.dropHeld() }
            endIfOnlyTyped()
        }
    }

    private func refreshTarget() {
        let front = runner.frontPlace
        guard isActive else { return }
        // An answer here would be about another folder.
        if isAsking, front != spokenPlace {
            forgetWords()
            endIfOnlyTyped()
            guard isActive else { return }
        }
        let folder = front?.folder.flatMap(URL.init(string:))
        let name = folder.map { $0.lastPathComponent.removingPercentEncoding ?? $0.lastPathComponent }
        if name != target { target = name }
    }

    private func watchStart() {
        slowStart?.cancel()
        if isSlowToStart { isSlowToStart = false }
        guard microphone == .starting else { return }
        slowStart = Task {
            try? await Task.sleep(for: slowStartAfter)
            if !Task.isCancelled { isSlowToStart = true }
        }
    }

    private func watchWork() {
        slowWork?.cancel()
        if isSlow { isSlow = false }
        guard work != .none else { return }
        slowWork = Task {
            try? await Task.sleep(for: slowAfter)
            if !Task.isCancelled { isSlow = true }
        }
    }

    private func note(_ event: @autoclosure () -> String) {
#if DEBUG
        onEvent?(event())
#endif
    }

    static let needsMicrophone = "Allow the microphone to talk to Lorelei."

    /// The recognizer otherwise hears 'sword by name' and 'bless you' for
    /// 'list view'.
    static let vocabulary = [
        "sort by name", "sort by size", "sort by kind", "sort by date", "as a list", "as icons", "in columns",
        "icon view", "list view", "column view", "gallery view", "stop listening"
    ]
}
