//
//  FinderCheckReport.swift
//  Lorelei
//
//  What a finder-check did on the way, not only how the window ended up.
//

#if DEBUG
import Foundation

/// Whether the front window is still the one a check started in.
nonisolated enum FinderCheckPlace: String, Sendable {
    case same, lost
    /// Finder does not tell right now, so nothing can be said about it.
    case unknown

    init(_ now: FinderWindowState.Place?, comparedWith start: FinderWindowState.Place) {
        guard let now else { self = .unknown; return }
        guard now.windowID == start.windowID else { self = .lost; return }
        guard let folder = now.folder else { self = .unknown; return }
        self = folder == start.folder ? .same : .lost
    }
}

/// Scores several things apart: whether it stayed in its window, whether the
/// interruption landed, what was understood, how the window ended up and
/// which presses nobody wanted. A window that ends up right can still have
/// flickered through a wrong sort order, or be right by accident.
nonisolated struct FinderCheckReport: Sendable {
    enum Understood: String, Sendable {
        case change, question, stop, unsupported, unclear, incomplete, failed
    }

    /// How the words were turned into a request.
    enum Reading: String, Sendable {
        /// A set phrase, read without the model.
        case phrase
        /// The model had begun while the user was still speaking.
        case guess
        /// It had, but the words then came out different.
        case wrongGuess
        case model
    }

    enum Event: Equatable, Sendable {
        case guessing
        case reading(Reading)
        case understood(Understood)
        case pressed(FinderStep)
        /// The window was seen to show it.
        case shown(FinderStep)
        /// Finder's menu does not offer it in this window.
        case unavailable(FinderStep)
        /// It was sent, and the window never showed it.
        case unchanged(FinderStep)
        case corrected
        case stopped
        /// The request had ended before it could be interrupted.
        case tooLate
        case lost
    }

    enum Goal: String, Sendable {
        case reached, missed, undecided
    }

    let expected: FinderGoal
    let start: FinderWindowState
    /// Whatever window is in front at the end. Nil when none can be read.
    var end: FinderWindowState?
    private(set) var events: [(event: Event, at: Duration)] = []

    init(expected: FinderGoal, start: FinderWindowState) {
        self.expected = expected
        self.start = start
    }

    mutating func add(_ event: Event, at time: Duration) {
        events.append((event, time))
    }

    /// Being back at the end does not make up for having left.
    var place: FinderCheckPlace {
        events.contains { $0.event == .lost } ? .lost : FinderCheckPlace(end?.place, comparedWith: start.place)
    }

    var goal: Goal {
        guard place == .same, let view = end?.view, let sort = end?.sort,
              let wantedView = expected.view ?? start.view, let wantedSort = expected.sort ?? start.sort
        else { return .undecided }
        return view == wantedView && sort == wantedSort ? .reached : .missed
    }

    var understood: [Understood] {
        events.compactMap { if case .understood(let kind) = $0.event { kind } else { nil } }
    }

    /// Already sent when the user changed their mind. Slow, not wrong.
    var unwantedBefore: [FinderStep] { presses(in: events[..<interruption]).filter(isUnwanted) }

    /// Sent once they had. Always a bug, and after Stop so is any press.
    var unwantedAfter: [FinderStep] {
        let later = events[interruption...]
        return later.first?.event == .stopped ? presses(in: later) : presses(in: later).filter(isUnwanted)
    }

    /// Without the folder or the words, like every log line.
    var summary: String {
        let interrupted = events.indices.contains(interruption) ? "\(events[interruption].event)" : "none"
        let kinds = understood.isEmpty ? "none" : understood.map(\.rawValue).joined(separator: ",")
        let steps = events.map { "\(Self.label($0.event)) \(Int(($0.at / .milliseconds(1)).rounded())) ms" }
        return "place=\(place.rawValue) interruption=\(interrupted) understood=\(kinds) goal=\(goal.rawValue) "
            + "before=\(unwantedBefore.count) after=\(unwantedAfter.count); " + steps.joined(separator: ", ")
    }

    static func label(_ event: Event) -> String {
        func name(_ step: FinderStep) -> String {
            switch step {
            case .view(let view): view.rawValue
            case .sort(let sort): sort.rawValue
            }
        }
        return switch event {
        case .reading(let reading): "reading \(reading.rawValue)"
        case .understood(let kind): "understood \(kind.rawValue)"
        case .pressed(let step): "pressed \(name(step))"
        case .shown(let step): "shown \(name(step))"
        case .unavailable(let step): "unavailable \(name(step))"
        case .unchanged(let step): "unchanged \(name(step))"
        default: "\(event)"
        }
    }

    private var interruption: Int {
        events.firstIndex { [.corrected, .stopped, .tooLate].contains($0.event) } ?? events.endIndex
    }

    private func presses(in events: ArraySlice<(event: Event, at: Duration)>) -> [FinderStep] {
        events.compactMap { if case .pressed(let step) = $0.event { step } else { nil } }
    }

    private func isUnwanted(_ step: FinderStep) -> Bool {
        switch step {
        case .view(let view): view != expected.view
        case .sort(let sort): sort != expected.sort
        }
    }
}
#endif
