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
    /// Sends the change. Whether it happened is read back afterwards.
    func press(_ step: FinderStep) -> Bool
}

nonisolated enum FinderOutcome: Equatable, Sendable {
    /// The window shows what was asked, which is the reply.
    case done
    /// The user spoke again or pressed Stop. Whatever they did owns the UI.
    case interrupted
    case stopped
    case say(String)

    /// Never the message, which can describe the user's window.
    var debugLabel: String {
        switch self {
        case .done: return "done"
        case .interrupted: return "interrupted"
        case .stopped: return "stopped"
        case .say: return "said"
        }
    }
}

@MainActor
final class FinderCommandRunner {
    private let window: any FinderWindowControlling
    private let interpreter: any FinderRequestInterpreting
    private let pollInterval: Duration
    private let changeTimeout: Duration
    private let partialSettleDelay: Duration

    private struct Request {
        let place: FinderWindowState.Place
        let interpretation: Task<FinderRequest, Error>
        /// How the window should end up, including what this request kept
        /// from the one it corrected. Nil unless it asks for a change.
        let goal: Task<FinderGoal?, Never>
    }

    /// Changes whenever the user takes over: they started to speak, or
    /// pressed Stop. A run acts only while the turn it started in is current.
    private var turn = 0
    private var target: FinderWindowState.Place?
    private var current: Request?
    /// The request new speech interrupted in this same window, so a
    /// correction can keep the part it does not mention.
    private var interrupted: Request?
    private var guess: (words: [String], task: Task<FinderRequest, Error>)?
    private var guessDelay: Task<Void, Never>?

    init(
        window: any FinderWindowControlling,
        interpreter: any FinderRequestInterpreting,
        pollInterval: Duration = .milliseconds(20),
        changeTimeout: Duration = .milliseconds(1500),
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
    static func prototypeIfEnabled() -> FinderCommandRunner? {
        guard UserDefaults.standard.bool(forKey: "LoreleiFinderPrototypeEnabled") else { return nil }
        return FinderCommandRunner(window: AXFinderWindow(), interpreter: AppleFinderRequestInterpreter())
    }

    /// The user began to speak. Holds any run at its current step and
    /// remembers the window they are looking at. False when another app is in
    /// front, and the request belongs elsewhere.
    func beginListening() -> Bool {
        turn += 1
        dropGuess()
        let isFinderInFront = window.isFinderInFront
        // Finder that cannot be read still owns the request: `run` says so
        // rather than letting it reach an outside AI.
        target = isFinderInFront ? window.read()?.place : nil
        interrupted = nil
        if let current, current.place == target {
            interrupted = current
        } else {
            current?.interpretation.cancel()
        }
        current = nil
        if target != nil { interpreter.prewarm() }
        return isFinderInFront
    }

    /// Words so far. Starts working out what they mean once they pause, but
    /// changes nothing until the final transcript says the same.
    func hearPartial(_ transcript: String) {
        let words = Self.words(transcript)
        guard !words.isEmpty, words != guess?.words, FinderPhraseParser.parse(transcript) == nil else { return }
        dropGuess()
        guessDelay = Task { [partialSettleDelay, interpreter] in
            try? await Task.sleep(for: partialSettleDelay)
            guard !Task.isCancelled else { return }
            self.guess = (words, Task { try await interpreter.interpret(transcript) })
        }
    }

    func stop() {
        turn += 1
        dropGuess()
        current?.interpretation.cancel()
        interrupted?.interpretation.cancel()
        current = nil
        interrupted = nil
    }

    func run(_ transcript: String) async -> FinderOutcome {
        guard let target else { return .say("I can't read this Finder window.") }
        let myTurn = turn
        let interpretation = takeGuess(for: transcript)
            ?? Task { [interpreter] in try await interpreter.interpret(transcript) }
        let goal = Task { [interrupted] () -> FinderGoal? in
            guard case .change(let asked)? = try? await interpretation.value else { return nil }
            guard asked.view == nil || asked.sort == nil,
                  let earlier = await interrupted?.goal.value else { return asked }
            return asked.completed(by: earlier)
        }
        interrupted = nil
        current = Request(place: target, interpretation: interpretation, goal: goal)
        defer {
            if turn == myTurn { current = nil }
        }

        let request: FinderRequest
        do {
            request = try await interpretation.value
        } catch {
            guard turn == myTurn else { return .interrupted }
            LoreleiDiagLog.log("finder: interpret failed \(type(of: error))")
            return .say("I didn't get that. Try again.")
        }
        guard turn == myTurn else { return .interrupted }

        switch request {
        case .stop:
            return .stopped
        case .unsupported:
            return .say("I can't do that in Finder yet.")
        case .question:
            guard let state = window.read(), state.place == target else { return .say("That window is gone.") }
            return .say(Self.describe(state))
        case .change:
            guard let goal = await goal.value, turn == myTurn else { return .interrupted }
            return await reach(goal, turn: myTurn)
        }
    }

    private func reach(_ goal: FinderGoal, turn myTurn: Int) async -> FinderOutcome {
        var taken: Set<FinderStep> = []
        while true {
            guard let state = window.read(), state.place == target else {
                return .say("Stopped. You moved to another window.")
            }
            guard let step = goal.nextStep(from: state) else { return .done }
            // Needed again after it worked: the user changed it back.
            guard taken.insert(step).inserted else { return .stopped }
            guard state.available.contains(step) else {
                return .say("Finder can't do that in this window.")
            }
            // No await between the turn check in the loop below (or in run)
            // and this press, so nothing the user interrupted gets through.
            guard window.press(step), await took(step, turn: myTurn) else {
                return turn == myTurn ? .say("Finder didn't change.") : .interrupted
            }
            guard turn == myTurn else { return .interrupted }
        }
    }

    private func took(_ step: FinderStep, turn myTurn: Int) async -> Bool {
        let deadline = ContinuousClock.now + changeTimeout
        repeat {
            if let state = window.read(), state.shows(step) { return true }
            try? await Task.sleep(for: pollInterval)
            guard turn == myTurn else { return false }
        } while ContinuousClock.now < deadline
        return false
    }

    /// The guess belongs to the run from here on, so later speech cannot
    /// cancel it by dropping its own.
    private func takeGuess(for transcript: String) -> Task<FinderRequest, Error>? {
        guard let guess, guess.words == Self.words(transcript) else {
            dropGuess()
            return nil
        }
        guessDelay = nil
        self.guess = nil
        return guess.task
    }

    private func dropGuess() {
        guessDelay?.cancel()
        guessDelay = nil
        guess?.task.cancel()
        guess = nil
    }

    private static func words(_ transcript: String) -> [String] {
        transcript.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static func describe(_ state: FinderWindowState) -> String {
        let view = state.view.map { "\($0.label) view" }
        let sort = state.sort.map { "sorted by \($0.label)" }
        let parts = [view, sort].compactMap { $0 }
        return parts.isEmpty ? "I can't tell in this window." : parts.joined(separator: ", ").capitalizedFirst
    }
}

private extension FinderWindowState {
    func shows(_ step: FinderStep) -> Bool {
        switch step {
        case .view(let view): return self.view == view
        case .sort(let sort): return self.sort == sort
        }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

private extension FinderView {
    var label: String {
        switch self {
        case .icons: return "icon"
        case .list: return "list"
        case .columns: return "column"
        case .gallery: return "gallery"
        }
    }
}

private extension FinderSort {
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
