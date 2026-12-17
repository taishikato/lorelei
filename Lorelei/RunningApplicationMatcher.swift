//
//  RunningApplicationMatcher.swift
//  Lorelei
//
//  Resolves the app the agent names (foreground_app, desktop_snapshot) to a
//  running process.
//

import AppKit

nonisolated struct RunningAppCandidate: Equatable {
    enum ActivationPolicy: Equatable {
        case regular
        case accessory
        case prohibited
    }

    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let localizedName: String?
    let activationPolicy: ActivationPolicy

    /// Matching processes, best first: bundle identifier, then exact name,
    /// then partial name; within each, regular apps before accessory apps.
    ///
    /// Prohibited processes are never targets. They include the helpers that
    /// carry an app's name, such as "Open and Save Panel Service (TextEdit)",
    /// and cannot be activated. Accessory apps stay eligible because menu bar
    /// apps are accessory too.
    static func ranked(
        _ candidates: [RunningAppCandidate],
        appName: String?,
        bundleIdentifier: String?
    ) -> [RunningAppCandidate] {
        let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines)
        func matchRank(_ candidate: RunningAppCandidate) -> Int? {
            if let bundleIdentifier, candidate.bundleIdentifier == bundleIdentifier {
                return 0
            }
            guard let name, !name.isEmpty, let localizedName = candidate.localizedName else { return nil }
            if localizedName.caseInsensitiveCompare(name) == .orderedSame {
                return 1
            }
            // One direction only: "Safari Technology Preview" must not
            // resolve to a running Safari.
            if localizedName.localizedCaseInsensitiveContains(name) {
                return 2
            }
            return nil
        }
        func policyRank(_ policy: ActivationPolicy) -> Int? {
            switch policy {
            case .regular: return 0
            case .accessory: return 1
            case .prohibited: return nil
            }
        }
        return candidates.enumerated()
            .compactMap { index, candidate -> (key: [Int], candidate: RunningAppCandidate)? in
                guard let match = matchRank(candidate),
                      let policy = policyRank(candidate.activationPolicy) else { return nil }
                return ([match, policy, index], candidate)
            }
            .sorted { $0.key.lexicographicallyPrecedes($1.key) }
            .map(\.candidate)
    }
}

enum RunningApplicationMatcher {
    @MainActor
    static func matching(appName: String?, bundleIdentifier: String?) -> [NSRunningApplication] {
        let applications = NSWorkspace.shared.runningApplications
        let candidates = applications.map { application in
            RunningAppCandidate(
                processIdentifier: application.processIdentifier,
                bundleIdentifier: application.bundleIdentifier,
                localizedName: application.localizedName,
                activationPolicy: activationPolicy(of: application)
            )
        }
        let byProcessIdentifier = Dictionary(
            applications.map { ($0.processIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return RunningAppCandidate
            .ranked(candidates, appName: appName, bundleIdentifier: bundleIdentifier)
            .compactMap { byProcessIdentifier[$0.processIdentifier] }
    }

    private static func activationPolicy(of application: NSRunningApplication) -> RunningAppCandidate.ActivationPolicy {
        switch application.activationPolicy {
        case .regular: return .regular
        case .accessory: return .accessory
        case .prohibited: return .prohibited
        @unknown default: return .prohibited
        }
    }
}
