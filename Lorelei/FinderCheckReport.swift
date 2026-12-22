//
//  FinderCheckReport.swift
//  Lorelei
//
//  What a finder-check did on the way, not only how the window ended up.
//

#if DEBUG
import Foundation

/// A window that ends up right can still have flickered through a sort order
/// nobody wanted, so the report keeps the order of events.
nonisolated struct FinderCheckReport: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        case pressed(FinderStep)
        /// The window was seen to show it.
        case shown(FinderStep)
        case corrected
        case stopped
        /// The request had ended before it could be interrupted.
        case tooLate
    }

    enum Verdict: String, Sendable {
        case uninterrupted
        /// Nothing the user took back had been sent yet.
        case inTime = "in time"
        /// Something they took back had already been sent. Slow, not wrong.
        case afterAPress = "after a press"
        case tooLate = "too late"
        /// Something they took back was sent after they took it back.
        case keptGoing = "KEPT GOING"
    }

    private(set) var events: [(event: Event, at: Duration)] = []

    static func == (left: Self, right: Self) -> Bool {
        left.events.elementsEqual(right.events) { $0 == $1 }
    }

    mutating func add(_ event: Event, at time: Duration) {
        events.append((event, time))
    }

    var verdict: Verdict {
        if events.contains(where: { $0.event == .tooLate }) { return .tooLate }
        guard let interruption = events.firstIndex(where: { $0.event == .corrected || $0.event == .stopped }) else {
            return .uninterrupted
        }
        let before = Self.presses(in: events[..<interruption])
        let after = Self.presses(in: events[interruption...])
        if events[interruption].event == .stopped {
            if !after.isEmpty { return .keptGoing }
            return before.isEmpty ? .inTime : .afterAPress
        }
        if after.indices.contains(where: { Self.isReplaced(after[$0], by: after[($0 + 1)...]) }) { return .keptGoing }
        return before.contains { Self.isReplaced($0, by: after[...]) } ? .afterAPress : .inTime
    }

    /// Without the folder or the words, like every log line.
    var summary: String {
        let start = events.first { if case .pressed = $0.event { true } else { false } }?.at
        let seen = events.first { if case .shown = $0.event { true } else { false } }?.at
        let steps = events.map { "\($0.event) \(Self.milliseconds($0.at))" }.joined(separator: ", ")
        return "\(verdict.rawValue); first press \(start.map(Self.milliseconds) ?? "none"), "
            + "first change seen \(seen.map(Self.milliseconds) ?? "none"); \(steps)"
    }

    private static func presses(in events: ArraySlice<(event: Event, at: Duration)>) -> [FinderStep] {
        events.compactMap { if case .pressed(let step) = $0.event { step } else { nil } }
    }

    /// A later step set the same thing to another value.
    private static func isReplaced(_ step: FinderStep, by later: ArraySlice<FinderStep>) -> Bool {
        later.contains {
            switch (step, $0) {
            case (.view(let old), .view(let new)): old != new
            case (.sort(let old), .sort(let new)): old != new
            default: false
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> String {
        "\(Int((duration / .milliseconds(1)).rounded())) ms"
    }
}
#endif
