//
//  FinderCheckReport.swift
//  Lorelei
//

#if DEBUG
import Foundation

nonisolated enum FinderCheckPlace: String, Sendable {
    case same, lost
    case unknown

    init(_ now: FinderWindowState.Place?, comparedWith start: FinderWindowState.Place) {
        guard let now else { self = .unknown; return }
        guard now.windowID == start.windowID else { self = .lost; return }
        guard let folder = now.folder else { self = .unknown; return }
        self = folder == start.folder ? .same : .lost
    }
}

nonisolated struct FinderCheckReport: Sendable {
    enum Understood: String, Sendable {
        case change, question, stop, unsupported, unclear, incomplete, failed
    }

    enum Reading: String, Sendable {
        case phrase
        case guess
        case wrongGuess
        case model
    }

    enum Event: Equatable, Sendable {
        case guessing
        case reading(Reading)
        case understood(Understood)
        case pressed(FinderStep)
        case shown(FinderStep)
        case unavailable(FinderStep)
        case unchanged(FinderStep)
        case corrected
        case stopped
        case tooLate
        case lost
    }

    enum Goal: String, Sendable {
        case reached, missed, undecided
    }

    let expected: FinderGoal
    let start: FinderWindowState
    var end: FinderWindowState?
    private(set) var events: [(event: Event, at: Duration)] = []

    init(expected: FinderGoal, start: FinderWindowState) {
        self.expected = expected
        self.start = start
    }

    mutating func add(_ event: Event, at time: Duration) {
        events.append((event, time))
    }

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

    var unwantedBefore: [FinderStep] { presses(in: events[..<interruption]).filter(isUnwanted) }

    var unwantedAfter: [FinderStep] {
        let later = events[interruption...]
        return later.first?.event == .stopped ? presses(in: later) : presses(in: later).filter(isUnwanted)
    }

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
