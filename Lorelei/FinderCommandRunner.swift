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
    private let pollLimit: Int
    private let partialSettleDelay: Duration

    /// Changes whenever the user takes over: they started to speak, or
    /// pressed Stop. A run acts only while the turn it started in is current.
    private var turn = 0
    private var target: FinderWindowState.Place?
    /// The goal a new utterance interrupted, so a correction can keep the
    /// part it does not mention.
    private var unfinished: FinderGoal?
    private var running: FinderGoal?
    /// The turn new speech interrupted, in case its request is still being
    /// worked out.
    private var interruptedTurn: Int?
    private var guess: (words: [String], task: Task<FinderRequest, Error>)?
    private var guessDelay: Task<Void, Never>?

    init(
        window: any FinderWindowControlling,
        interpreter: any FinderRequestInterpreting,
        pollInterval: Duration = .milliseconds(20),
        pollLimit: Int = 75,
        partialSettleDelay: Duration = .milliseconds(200)
    ) {
        self.window = window
        self.interpreter = interpreter
        self.pollInterval = pollInterval
        self.pollLimit = pollLimit
        self.partialSettleDelay = partialSettleDelay
    }

    /// The user began to speak. Holds any run at its current step and
    /// remembers the window they are looking at. False when another app is in
    /// front, and the request belongs elsewhere.
    func beginListening() -> Bool {
        interruptedTurn = turn
        turn += 1
        dropGuess()
        unfinished = running
        running = nil
        target = nil
        guard window.isFinderInFront else {
            unfinished = nil
            return false
        }
        // Finder that cannot be read still owns the request: `run` says so
        // rather than letting it reach an outside AI.
        target = window.read()?.place
        interpreter.prewarm()
        return true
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
        interruptedTurn = nil
        turn += 1
        dropGuess()
        running = nil
        unfinished = nil
    }

    func run(_ transcript: String) async -> FinderOutcome {
        guard target != nil else {
            unfinished = nil
            return .say("I can't read this Finder window.")
        }
        let myTurn = turn
        let request: FinderRequest
        do {
            request = try await interpret(transcript)
        } catch {
            guard turn == myTurn else { return .interrupted }
            unfinished = nil
            LoreleiDiagLog.log("finder: interpret failed \(type(of: error))")
            return .say("I didn't get that. Try again.")
        }
        guard turn == myTurn else {
            if interruptedTurn == myTurn, case .change(let goal) = request { unfinished = goal }
            return .interrupted
        }

        let interrupted = unfinished
        unfinished = nil
        switch request {
        case .stop:
            return .stopped
        case .unsupported:
            return .say("I can't do that in Finder yet.")
        case .question:
            guard let state = window.read(), state.place == target else { return .say("That window is gone.") }
            return .say(Self.describe(state))
        case .change(let asked):
            let goal = interrupted.map(asked.completed(by:)) ?? asked
            running = goal
            let outcome = await reach(goal, turn: myTurn)
            if turn == myTurn { running = nil }
            return outcome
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
        for _ in 0 ..< pollLimit {
            if let state = window.read(), state.shows(step) { return true }
            try? await Task.sleep(for: pollInterval)
            guard turn == myTurn else { return false }
        }
        return false
    }

    private func interpret(_ transcript: String) async throws -> FinderRequest {
        defer { dropGuess() }
        if let guess, guess.words == Self.words(transcript) {
            return try await guess.task.value
        }
        return try await interpreter.interpret(transcript)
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
