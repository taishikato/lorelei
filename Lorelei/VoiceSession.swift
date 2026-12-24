//
//  VoiceSession.swift
//  Lorelei
//

import AppKit
import Combine
import Foundation

@MainActor
final class VoiceSession: ObservableObject {
    enum Microphone: Equatable {
        case off, starting, listening, muted
    }

    enum Work: Equatable {
        case none
        case understanding
        case changing(FinderStep)
    }

    @Published private(set) var microphone = Microphone.off
    @Published private(set) var work = Work.none
    @Published private(set) var target: String?
    @Published private(set) var message: String?
    @Published private(set) var detail: String?
    @Published private(set) var isDone = false

    var isActive: Bool { microphone != .off }
    var level: Float { microphone == .listening ? listener.level : 0 }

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
    private let doneDuration = Duration.milliseconds(1500)
    private let unchangedDuration = Duration.milliseconds(2500)

    private struct Voice {
        let began: ContinuousClock.Instant
        let place: FinderWindowState.Place?
        let isFinderInFront: Bool
    }

    private var spoken: SpokenRequest
    private var spokenPlace: FinderWindowState.Place?
    private var voices: [Voice] = []
    private var deafUntil = ContinuousClock.now
    private var isAsking = false
    var canListen: () -> Bool = { true }
    private var taken: [FinderStep] = []
    private var lastRequest = (text: "", isAddressed: false)
    private var epoch = UUID()
    private var run = UUID()
    private var waiting: Task<Void, Never>?
    private var hiding: Task<Void, Never>?
    private var watching: Task<Void, Never>?
    private var endings: [() -> Void] = []
#if DEBUG
    var onEvent: ((String) -> Void)?
    var onSpeech: ((HeardSpeech) -> Void)?
#endif

    init(
        runner: FinderCommandRunner,
        listener: any SpeechListening,
        requestAccess: @escaping () async -> Bool = { true },
        absences: [Absence] = Absence.all,
        patience: Duration = .milliseconds(1500),
        messageDuration: Duration = .seconds(4)
    ) {
        self.runner = runner
        self.listener = listener
        self.requestAccess = requestAccess
        self.absences = absences
        spoken = SpokenRequest(patience: patience)
        self.messageDuration = messageDuration
    }

    // MARK: What the user can do

    func toggle() {
        if isActive { end() } else { start() }
    }

    func start() {
        guard !isActive, canListen() else { return }
        epoch = UUID()
        deafUntil = .now
        microphone = .starting
        message = nil
        refreshTarget()
        guard isActive else { return }
        runner.onStep = { [weak self] in
            self?.work = .changing($0)
            self?.taken.append($0)
        }
        let epoch = epoch
        Task {
            guard await requestAccess() else {
                guard self.epoch == epoch else { return }
                end()
                show("Allow the microphone in System Settings to talk to Lorelei.")
                return
            }
            guard self.epoch == epoch else { return }
            guard canListen() else { return end() }
            do {
                try await listener.start(vocabulary: Self.vocabulary) { [weak self] in self?.hear($0, in: epoch) }
                guard self.epoch == epoch else { return }
                if microphone == .starting { microphone = .listening }
            } catch {
                guard self.epoch == epoch else { return }
                LoreleiDiagLog.log("voice session: could not start \(type(of: error))")
                end()
                show("I can't listen right now. Try again.")
            }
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

    func toggleMute() {
        switch microphone {
        case .listening:
            listener.mute()
            forgetSpeech()
            microphone = .muted
        case .muted:
            guard canListen() else { return show("Finish dictating first.") }
            deafUntil = .now
            do {
                try listener.unmute()
                microphone = .listening
            } catch {
                show("I can't listen right now. Try again.")
            }
        case .off, .starting:
            break
        }
    }

    func stopWork() {
        forgetSpeech()
        endWork()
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
        stopWork()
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

    private func hold(for began: ContinuousClock.Instant) {
        let isFinderInFront = runner.beginListening(keepingHeld: true)
        note(work == .none ? "held" : "held work")
        voices.append(Voice(began: began, place: runner.listeningPlace, isFinderInFront: isFinderInFront))
        waiting?.cancel()
        work = .none
        refreshTarget()
    }

    private func take(_ words: String?, together: HeardSpeech.Together?, from voice: Voice, ended: ContinuousClock.Instant) {
        if voice.place?.folder == nil || voice.place != spokenPlace { forgetWords() }
        spokenPlace = voice.place
        guard let words else { return misunderstand("cut short") }
        let isMoreComing = !voices.isEmpty
        let meaning = spoken.hear(words, began: voice.began, ended: ended, isMoreComing: isMoreComing, together: together)
        if isAsking, !spoken.isAsking { hideMessage() }
        switch meaning {
        case .nothing where words.isEmpty && spoken.asksAt != nil && !runner.isHolding:
            if !isMoreComing, let request = spoken.wholeRequest {
                note("misunderstood, no words after a request")
                forgetWords()
                if voice.isFinderInFront { show(SpokenRequest.Question.again.rawValue, detail: Self.quoted(request)) }
                return
            }
            note("ignored")
            if !isMoreComing { waitForTheRest() }
        case .nothing:
            if !isMoreComing, runner.isHolding { misunderstand(words.isEmpty ? "no words" : "other words", heard: words) } else { note("ignored") }
        case .unclear:
            note("misunderstood, a correction")
            waiting?.cancel()
            if let question = spoken.question {
                ask(question, heard: words)
            } else {
                runner.dropHeld()
                show(SpokenRequest.Question.again.rawValue, detail: Self.quoted(words))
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
            carryOut(text, isAddressed: isAddressed, saidBy: voice)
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
                if isAddressed, let message = outcome.message { show(message, detail: Self.quoted(text)) }
            case .answer:
                if isAddressed, let message = outcome.message { show(message) }
            case .already(let goal) where taken.isEmpty:
                show(
                    goal.view.map { "Already in \($0.label) view" } ?? "Already sorted",
                    detail: goal.sort.map { Self.label(for: .sort($0)) }, for: unchangedDuration, isDone: true
                )
            case .done, .already:
                let labels = taken.map(Self.label)
                show(labels[0], detail: labels.dropFirst().last, for: doneDuration, isDone: true)
            case .stopped where taken.isEmpty:
                show("Nothing changed", for: unchangedDuration)
            default:
                if let message = outcome.message { show(message) }
            }
        }
    }

    private func waitForTheRest() {
        guard let asksAt = spoken.asksAt else { return }
        waiting = Task {
            try? await Task.sleep(until: asksAt, clock: .continuous)
            guard !Task.isCancelled else { return }
            if let question = spoken.giveUpWaiting(isCorrecting: runner.isHolding), spokenPlace != nil {
                ask(question)
            } else if runner.isHolding {
                misunderstand("no rest")
            }
        }
    }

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

    private func forgetWords() {
        waiting?.cancel()
        spoken.forget()
        runner.dropHeld()
        if isAsking { hideMessage() }
    }

    // MARK: What is shown

    private func ask(_ question: SpokenRequest.Question, heard words: String = "") {
        note("asked")
        if let part = question.part { runner.keepHeld(besides: part) } else { runner.dropHeld() }
        show(question.rawValue, detail: Self.quoted(words), for: messageDuration * 2, isQuestion: true)
    }

    private static func quoted(_ words: String) -> String? {
        let words = words.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
        return words.isEmpty ? nil : "'\(words)'"
    }

    private func hideMessage() {
        hiding?.cancel()
        clearMessage()
    }

    private func clearMessage() {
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
            while !voices.isEmpty, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            guard !Task.isCancelled else { return }
            clearMessage()
            spoken.dropQuestion()
            if work == .none, voices.isEmpty { runner.dropHeld() }
        }
    }

    private func refreshTarget() {
        let front = runner.frontPlace
        guard isActive else { return }
        if isAsking, front != spokenPlace { forgetWords() }
        let folder = front?.folder.flatMap(URL.init(string:))
        let name = folder.map { $0.lastPathComponent.removingPercentEncoding ?? $0.lastPathComponent }
        if name != target { target = name }
    }

    private func note(_ event: @autoclosure () -> String) {
#if DEBUG
        onEvent?(event())
#endif
    }

    /// The recognizer otherwise hears 'sword by name'.
    static let vocabulary = [
        "sort by name", "sort by size", "sort by kind", "sort by date", "as a list", "as icons", "in columns",
        "gallery view", "stop listening"
    ]
}
