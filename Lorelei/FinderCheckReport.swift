//
//  FinderCheckReport.swift
//  Lorelei
//
//  What a finder-check did on the way, not only how the window ended up.
//

#if DEBUG
import Foundation

/// Scores three things apart: whether the interruption landed, whether the
/// window ended up as expected, and which presses nobody wanted. A window
/// that ends up right can still have flickered through a wrong sort order,
/// and a correction nobody understood changes nothing at all.
nonisolated struct FinderCheckReport: Sendable {
    enum Event: Equatable, Sendable {
        case pressed(FinderStep)
        /// The window was seen to show it.
        case shown(FinderStep)
        case corrected
        case stopped
        /// The request had ended before it could be interrupted.
        case tooLate
    }

    let expected: FinderGoal
    let start: FinderWindowState
    /// Nil when the test folder is no longer in front.
    var end: FinderWindowState?
    private(set) var events: [(event: Event, at: Duration)] = []

    init(expected: FinderGoal, start: FinderWindowState) {
        self.expected = expected
        self.start = start
    }

    mutating func add(_ event: Event, at time: Duration) {
        events.append((event, time))
    }

    var reachedGoal: Bool {
        end?.view == expected.view ?? start.view && end?.sort == expected.sort ?? start.sort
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
        let steps = events.map { "\($0.event) \(Int(($0.at / .milliseconds(1)).rounded())) ms" }
        return "interruption \(interrupted); goal \(reachedGoal ? "reached" : "MISSED"); "
            + "unwanted presses \(unwantedBefore.count) before, \(unwantedAfter.count) after; "
            + steps.joined(separator: ", ")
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
