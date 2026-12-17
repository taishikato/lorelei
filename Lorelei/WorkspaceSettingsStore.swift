//
//  WorkspaceSettingsStore.swift
//  Lorelei
//
//  The single workspace folder that builds before Agents & Projects kept in
//  UserDefaults. Nothing reads it for behavior any more: the selected
//  session's Project is the only workspace. AgentProjectStore reads it once,
//  when it first creates agents.json, to turn it into a Project.
//

import Foundation

@MainActor
final class WorkspaceSettingsStore {
    static let selectedWorkspacePathDefaultsKey = "selectedWorkspacePath"
    static let selectedWorkspacePathMigrationConsumedDefaultsKey =
        "selectedWorkspacePathConsumedForAgentProjectMigration"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Returns the legacy workspace path if it has not been migrated yet.
    /// Does not write defaults.
    func peekSelectedWorkspacePathForMigration() -> String? {
        if defaults.bool(forKey: Self.selectedWorkspacePathMigrationConsumedDefaultsKey) {
            return nil
        }
        guard let path = defaults.string(forKey: Self.selectedWorkspacePathDefaultsKey),
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return path
    }

    func markSelectedWorkspacePathMigrationConsumed() {
        defaults.set(true, forKey: Self.selectedWorkspacePathMigrationConsumedDefaultsKey)
    }
}
