//
//  FinderCommandRunner.swift
//  Lorelei
//
//  Carries out spoken requests on the front Finder window, one checked step
//  at a time, with Apple's on-device technology only.
//

import Foundation

@MainActor
protocol FinderWindowControlling: AnyObject {
    var isFinderInFront: Bool { get }
    /// Nil when there is no folder window or it cannot be read.
    func read() -> FinderWindowState?
    /// Where a command sent now would land. Unlike `read` this is a quick
    /// look, and nil when Finder is not in front.
    func placeNow() -> FinderWindowState.Place?
    /// Sends the change. Whether it happened is read back afterwards.
    func press(_ step: FinderStep) -> Bool
}

nonisolated enum FinderOutcome: Equatable, Sendable {
    /// The window shows what was asked, which is the reply.
    case done
    /// It did so before, which nobody can see from the window.
    case already(FinderGoal)
    /// The user spoke again or pressed Stop. Whatever they did owns the UI.
    case interrupted
    case stopped
    case unsupported
    /// A correction that was not understood. Neither it nor what it corrected
    /// is carried out.
    case unclear
    /// Everything but this part is clear, and nothing is carried out yet.
    case incomplete(FinderPart)
    case answer(String)
    case say(String)

    var message: String? {
        switch self {
        case .done, .already, .interrupted, .stopped: return nil
        case .incomplete(let part): return SpokenRequest.Question(about: part).rawValue
        case .unsupported: return "I can't do that in Finder yet."
        case .unclear: return "I didn't get that. Try again."
        case .answer(let message), .say(let message): return message
        }
    }

    /// Never the message, which can describe the user's window.
    var debugLabel: String {
        switch self {
        case .done: return "done"
        case .already: return "already"
        case .incomplete: return "incomplete"
        case .interrupted: return "interrupted"
        case .stopped: return "stopped"
        case .unsupported: return "unsupported"
        case .unclear: return "unclear"
        case .answer: return "answered"
        case .say: return "said"
        }
    }
}

@MainActor
final class FinderCommandRunner {
    private var window: any FinderWindowControlling
    private let interpreter: any FinderRequestInterpreting
    private let pollInterval: Duration
    private let changeTimeout: Duration
    private let partialSettleDelay: Duration

    private struct Listening {
        /// Nil when Finder was in front but its window could not be read.
        let place: FinderWindowState.Place?
    }

    private struct Request {
        let place: FinderWindowState.Place
        let interpretation: Task<FinderRequest, Error>
        /// How the window should end up, including what this request kept
        /// from the one it corrected. Nil unless it asks for a change.
        var goal: Task<FinderGoal?, Never>
        /// Of the request this one corrected.
        let earlierGoal: Task<FinderGoal?, Never>?
    }

    /// Changes whenever the user takes over: they started to speak, or
    /// pressed Stop. A run acts only while the turn it started in is current.
    private var turn = 0
    /// What the next transcript belongs to. Used up by `start`, and gone
    /// after Stop, so words from before a Stop do nothing.
    private var listening: Listening?
    private var current: Request?
    /// The request new speech interrupted in this same window, so a
    /// correction can keep the part it does not mention.
    private var interrupted: Request?
    private var guess: (words: [String], task: Task<FinderRequest, Error>)?
    private var guessDelay: Task<Void, Never>?
    /// A change is being sent.
    var onStep: ((FinderStep) -> Void)?
#if DEBUG
    var onCheckEvent: ((FinderCheckReport.Event) -> Void)?
#endif

    init(
        window: any FinderWindowControlling,
        interpreter: any FinderRequestInterpreting,
        pollInterval: Duration = .milliseconds(20),
        changeTimeout: Duration = .seconds(3),
        partialSettleDelay: Duration = .milliseconds(200)
    ) {
        self.window = window
        self.interpreter = interpreter
        self.pollInterval = pollInterval
        self.changeTimeout = changeTimeout
        self.partialSettleDelay = partialSettleDelay
    }

    /// The prototype, when it is turned on with
    /// `defaults write dev.taishi.lorelei LoreleiFinderPrototypeEnabled -bool YES`.
    /// Speech then goes on for a whole session. To compare it with holding
    /// the shortcut, `-bool YES` for LoreleiFinderHoldToTalk.
    static func prototypeIfEnabled() -> FinderCommandRunner? {
        guard UserDefaults.standard.bool(forKey: "LoreleiFinderPrototypeEnabled") else { return nil }
        return FinderCommandRunner(window: AXFinderWindow(), interpreter: AppleFinderRequestInterpreter())
    }

    /// The user began to speak. Holds any run at its current step and
    /// remembers the window they are looking at. False when another app is in
    /// front, and the request belongs elsewhere.
    /// `keepingHeld` keeps a request that speech held before, for speech that
    /// did not turn out to be a request.
    func beginListening(keepingHeld: Bool = false) -> Bool {
        let isFinderInFront = window.isFinderInFront
        // Finder that cannot be read still owns the request: `run` says so
        // rather than letting it reach an outside AI.
        let place = isFinderInFront ? window.read()?.place : nil
        beginListening(isFinderInFront ? Listening(place: place) : nil, keepingHeld: keepingHeld)
        return isFinderInFront
    }

    private func beginListening(_ next: Listening?, keepingHeld: Bool = false) {
        turn += 1
        dropGuess()
        listening = next
        let place = next?.place
        if !keepingHeld || interrupted?.place != place { dropHeld() }
        if let current, current.place == place {
            interrupted = current
        } else {
            current?.interpretation.cancel()
        }
        current = nil
        if place != nil { interpreter.prewarm() }
    }

#if DEBUG
    /// From here on every look at Finder also checks that it is this window.
    func confine(to place: FinderWindowState.Place, onLost: @escaping () -> Void) {
        window = FinderTrialWindow(window, place: place, onLost: onLost)
    }

    /// The front window, if it shows the folder at this path.
    func frontState(atPath path: String) -> FinderWindowState? {
        guard window.isFinderInFront, let state = window.read(),
              let front = state.place.folder.flatMap(URL.init(string:)), front.isFileURL,
              front.resolvingSymlinksInPath().path == URL(filePath: path).resolvingSymlinksInPath().path
        else { return nil }
        return state
    }

    /// Whatever Finder window is in front.
    func frontState() -> FinderWindowState? {
        window.isFinderInFront ? window.read() : nil
    }

    func standing(of place: FinderWindowState.Place) -> FinderCheckPlace {
        window.isFinderInFront ? FinderCheckPlace(window.placeNow(), comparedWith: place) : .lost
    }

    /// Listens in a place already checked, with no second look that could
    /// find another window.
    func beginListening(at place: FinderWindowState.Place) {
        beginListening(Listening(place: place))
    }
#endif

    /// Words so far. Starts working out what they mean once they pause, but
    /// changes nothing until the final transcript says the same.
    func hearPartial(_ transcript: String) {
        let words = Self.spoken(transcript)
        guard !words.isEmpty, words != guess?.words, FinderPhraseParser.parse(transcript) == nil else { return }
        dropGuess()
        guessDelay = Task { [partialSettleDelay, interpreter] in
            try? await Task.sleep(for: partialSettleDelay)
            guard !Task.isCancelled else { return }
            self.guess = (words, Task { try await interpreter.interpret(transcript) })
#if DEBUG
            onCheckEvent?(.guessing)
#endif
        }
    }

    /// Where the next transcript would act.
    var listeningPlace: FinderWindowState.Place? { listening?.place }

    /// Speech stopped a request that has not been replaced.
    var isHolding: Bool { interrupted != nil }

    /// What was held may be the very thing the user took back.
    func dropHeld() {
        interrupted?.interpretation.cancel()
        interrupted = nil
    }

    /// The part that is asked about is in doubt, the other one is not.
    func keepHeld(besides part: FinderPart) {
        guard let held = interrupted else { return }
        interrupted?.goal = Task { await held.goal.value?.without(part) }
    }

    /// The front window, when Finder is in front.
    var frontPlace: FinderWindowState.Place? { window.placeNow() }

    func stop() {
        turn += 1
        dropGuess()
        current?.interpretation.cancel()
        interrupted?.interpretation.cancel()
        current = nil
        interrupted = nil
        listening = nil
    }

    /// Acts where the words were said, whatever was looked at since.
    func start(_ transcript: String, saidIn place: FinderWindowState.Place?) -> Task<FinderOutcome, Never> {
        if interrupted?.place != place { dropHeld() }
        listening = Listening(place: place)
        return start(transcript)
    }

    /// Takes the request before returning, so that Stop, new speech or
    /// another window right after this call already finds it owned.
    func start(_ transcript: String) -> Task<FinderOutcome, Never> {
        guard let listening else { return Task { .interrupted } }
        self.listening = nil
        guard let place = listening.place else {
            return Task { .say("I can't read this Finder window.") }
        }
#if DEBUG
        onCheckEvent?(.reading(reading(of: transcript)))
#endif
        let interpretation = takeGuess(for: transcript)
            ?? Task { [interpreter] in try await interpreter.interpret(transcript) }
        let goal = Task { [interrupted] () -> FinderGoal? in
            let ask: FinderAsk, missing: FinderPart?
            switch try? await interpretation.value {
            case .change(let all): (ask, missing) = (all, nil)
            case .incomplete(let rest, let part): (ask, missing) = (rest, part)
            default: return nil
            }
            var goal = ask.goal()
            if ask.view == .unmentioned || ask.sort == .unmentioned { goal = ask.goal(after: await interrupted?.goal.value) }
            return missing.map(goal.without) ?? goal
        }
        let request = Request(
            place: place, interpretation: interpretation, goal: goal, earlierGoal: interrupted?.goal
        )
        interrupted = nil
        current = request
        return Task { [turn] in
            let outcome = await self.carryOut(request, turn: turn)
            if self.turn == turn { self.current = nil }
            return outcome
        }
    }

    private func carryOut(_ request: Request, turn myTurn: Int) async -> FinderOutcome {
        let answer: FinderRequest
        do {
            answer = try await request.interpretation.value
        } catch {
            guard turn == myTurn else { return .interrupted }
            LoreleiDiagLog.log("finder: interpret failed \(type(of: error))")
#if DEBUG
            onCheckEvent?(.understood(.failed))
#endif
            return .say("I didn't get that. Try again.")
        }
        guard turn == myTurn else { return .interrupted }
#if DEBUG
        onCheckEvent?(.understood(answer.kind))
#endif

        switch answer {
        case .stop:
            return .stopped
        case .unsupported:
            return .unsupported
        case .unclear:
            // Its view still stands, for an answer to 'Sort by what?'.
            interrupted = request.earlierGoal.map {
                Request(place: request.place, interpretation: request.interpretation, goal: $0, earlierGoal: nil)
            }
            keepHeld(besides: .sort)
            return .unclear
        case .incomplete(_, let part):
            // An answer goes on from what was clear.
            interrupted = Request(place: request.place, interpretation: request.interpretation, goal: request.goal, earlierGoal: nil)
            return .incomplete(part)
        case .question:
            guard let state = window.read(), state.place == request.place else { return .say("That window is gone.") }
            return .answer(Self.describe(state))
        case .change:
            guard let goal = await request.goal.value, turn == myTurn else { return .interrupted }
            guard request.place.folder != nil else {
                return .say("I can't tell which folder this is. Turn on Finder's path bar and try again.")
            }
            return await reach(goal, in: request.place, turn: myTurn)
        }
    }

    private func reach(_ goal: FinderGoal, in place: FinderWindowState.Place, turn myTurn: Int) async -> FinderOutcome {
        var pressed: Set<FinderStep> = []
        var pending: (step: FinderStep, deadline: ContinuousClock.Instant)?
        while true {
            // Finder that does not tell the folder is as good as unreadable.
            let state = window.read().flatMap { $0.place.folder == nil ? nil : $0 }
            guard window.isFinderInFront, state == nil || state?.place == place else {
                return moved()
            }
            if let step = pending?.step, state?.shows(step) == true {
                pending = nil
#if DEBUG
                onCheckEvent?(.shown(step))
#endif
            }

            if let pending {
                guard ContinuousClock.now < pending.deadline else {
#if DEBUG
                    onCheckEvent?(.unchanged(pending.step))
#endif
                    return .say("Finder didn't change.")
                }
            } else {
                guard let state else { return .say("I can't read this Finder window.") }
                guard let step = goal.nextStep(from: state) else { return pressed.isEmpty ? .already(goal) : .done }
                // Needed again after it worked: the user changed it back.
                guard pressed.insert(step).inserted else { return .stopped }
                guard state.available.contains(step) else {
#if DEBUG
                    onCheckEvent?(.unavailable(step))
#endif
                    return .say("Finder can't do that in this window.")
                }
                // The menu command acts on whatever is in front by now, and
                // the read above took a while.
                guard window.placeNow() == place else { return moved() }
                // Nothing suspends between the turn check below and here.
                LoreleiDiagLog.log("finder: press \(step)")
#if DEBUG
                onCheckEvent?(.pressed(step))
#endif
                onStep?(step)
                guard window.press(step) else { return .say("Finder didn't change.") }
                pending = (step, .now + changeTimeout)
            }
            // Even when Finder changes at once, a real pause lets the
            // shortcut and the Stop button in before the next step.
            try? await Task.sleep(for: pollInterval)
            guard turn == myTurn else { return .interrupted }
        }
    }

    private func moved() -> FinderOutcome {
#if DEBUG
        onCheckEvent?(.lost)
#endif
        return .say("Stopped. You moved to another window.")
    }

    /// The guess belongs to the run from here on, so later speech cannot
    /// cancel it by dropping its own.
    private func takeGuess(for transcript: String) -> Task<FinderRequest, Error>? {
        guard let guess, guess.words == Self.spoken(transcript) else {
            dropGuess()
            return nil
        }
        guessDelay = nil
        self.guess = nil
        return guess.task
    }

#if DEBUG
    private func reading(of transcript: String) -> FinderCheckReport.Reading {
        if FinderPhraseParser.parse(transcript) != nil { return .phrase }
        guard let guess else { return .model }
        return guess.words == Self.spoken(transcript) ? .guess : .wrongGuess
    }
#endif

    private func dropGuess() {
        guessDelay?.cancel()
        guessDelay = nil
        guess?.task.cancel()
        guess = nil
    }

    /// Words and pauses: 'never mind, all icons' and 'never mind all icons'
    /// are different requests. Only a period at the very end says nothing new.
    private static func spoken(_ transcript: String) -> [String] {
        let text = transcript.lowercased()
        var parts = text.matches(of: try! Regex("[\\p{L}\\p{N}'’]+|[^\\s\\p{L}\\p{N}'’]")).map { String(text[$0.range]) }
        if parts.last == "." { parts.removeLast() }
        return parts
    }

    private static func describe(_ state: FinderWindowState) -> String {
        let view = state.view.map { "\($0.label) view" }
        let sort = state.sort.map { "sorted by \($0.label)" }
        let parts = [view, sort].compactMap { $0 }
        return parts.isEmpty ? "I can't tell in this window." : parts.joined(separator: ", ").capitalizedFirst
    }
}

#if DEBUG
private extension FinderRequest {
    var kind: FinderCheckReport.Understood {
        switch self {
        case .change: return .change
        case .question: return .question
        case .stop: return .stop
        case .unsupported: return .unsupported
        case .unclear: return .unclear
        case .incomplete: return .incomplete
        }
    }
}
#endif

private extension FinderWindowState {
    func shows(_ step: FinderStep) -> Bool {
        switch step {
        case .view(let view): return self.view == view
        case .sort(let sort): return self.sort == sort
        }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

extension FinderView {
    var label: String {
        switch self {
        case .icons: return "icon"
        case .list: return "list"
        case .columns: return "column"
        case .gallery: return "gallery"
        }
    }
}

extension FinderSort {
    var label: String {
        switch self {
        case .name, .kind, .size, .tags: return rawValue
        case .dateModified: return "date modified"
        case .dateCreated: return "date created"
        case .dateAdded: return "date added"
        case .dateLastOpened: return "date last opened"
        }
    }
}
