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
    /// The app bundle's file name without ".app". It can differ from the
    /// localized name: Visual Studio Code runs as "Code".
    var bundleName: String? = nil
    let activationPolicy: ActivationPolicy

    /// The processes the request names, best first.
    ///
    /// - A bundle identifier, when given, must match exactly; the name is
    ///   then ignored, so a different app can never stand in for it.
    /// - Otherwise the app's name (localized or bundle file name) must equal
    ///   the requested name, or end with it as whole words ("Chrome" names "Google Chrome", "Word" names
    ///   "Microsoft Word"). "Safari" does not name "Safari Technology
    ///   Preview", and "Chrome" does not name "Google Chrome Helper".
    /// - Prohibited processes are never targets: they include the helpers
    ///   that carry an app's name, such as "Open and Save Panel Service
    ///   (TextEdit)", and cannot be activated. Accessory processes, which
    ///   include menu bar apps but also helpers, are targets only by bundle
    ///   identifier or exact name.
    static func ranked(
        _ candidates: [RunningAppCandidate],
        appName: String?,
        bundleIdentifier: String?
    ) -> [RunningAppCandidate] {
        // Launch Services treats bundle identifiers case-insensitively.
        let bundleIdentifier = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        func rank(_ candidate: RunningAppCandidate) -> [Int]? {
            let policy: Int
            switch candidate.activationPolicy {
            case .regular: policy = 0
            case .accessory: policy = 1
            case .prohibited: return nil
            }
            if let bundleIdentifier, !bundleIdentifier.isEmpty {
                return candidate.bundleIdentifier?.lowercased() == bundleIdentifier ? [0, policy] : nil
            }
            guard let name, !name.isEmpty else { return nil }
            let appNames = [candidate.localizedName, candidate.bundleName].compactMap { $0?.lowercased() }
            if appNames.contains(name) {
                return [1, policy]
            }
            if candidate.activationPolicy == .regular, appNames.contains(where: { $0.hasSuffix(" " + name) }) {
                return [2, policy]
            }
            return nil
        }
        return candidates.enumerated()
            .compactMap { index, candidate in rank(candidate).map { (key: $0 + [index], candidate: candidate) } }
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
                bundleName: application.bundleURL?.deletingPathExtension().lastPathComponent,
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
