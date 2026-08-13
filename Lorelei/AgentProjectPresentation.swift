//
//  AgentProjectPresentation.swift
//  Lorelei
//
//  Stable labels and compact copy for Agent/Project selection and management.
//

import Foundation

enum AgentProjectPresentation {
    static let generalProjectName = "General"
    static let newSessionLabel = "New Session"
    static let fallbackAgentName = "Agent"
    static let fallbackProjectName = AgentProjectStore.fallbackProjectName
    /// Caps Settings Agent/Project lists so many records cannot grow the window without bound.
    static let settingsListMaxHeight: Double = 160

    static func agentMenuTitle(selectedAgent: AgentRecord?) -> String {
        let name = selectedAgent?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? fallbackAgentName : name
    }

    static func projectMenuTitle(selectedProject: ProjectRecord?) -> String {
        guard let selectedProject else {
            return generalProjectName
        }
        let name = selectedProject.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? fallbackProjectName : name
    }

    static func selectionErrorText(_ error: CompanionSessionSelectionError) -> String {
        switch error {
        case .projectDirectoryUnavailable:
            "Project folder is missing"
        case .conversationUnavailable:
            "Couldn't load conversation"
        case .selectionUnavailable:
            "Session unavailable"
        }
    }

    static func storeErrorText(_ error: AgentProjectStoreError) -> String {
        switch error {
        case .emptyName:
            "Name is required"
        case .duplicateProjectDirectory:
            "That folder is already a project"
        case .cannotArchiveLastActiveAgent:
            "Keep at least one agent"
        case .agentNotFound:
            "Agent not found"
        case .projectNotFound:
            "Project not found"
        case .sessionNotFound, .noSelectedSession, .emptyThreadID:
            "Session unavailable"
        case .writeFailed, .corruptBackupFailed:
            "Couldn't save changes"
        }
    }

    static func requiredName(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func defaultProjectName(from directoryURL: URL) -> String {
        AgentProjectStore.defaultProjectName(from: directoryURL)
    }

    static func defaultProjectName(folderLastComponent: String) -> String {
        AgentProjectStore.defaultProjectName(folderLastComponent: folderLastComponent)
    }

    static func canArchiveAgent(activeAgentCount: Int) -> Bool {
        activeAgentCount > 1
    }

    static func projectDetailText(path: String, isValidDirectory: Bool) -> String {
        isValidDirectory ? path : "Missing folder: \(path)"
    }

    static func isValidDirectory(_ path: String, fileManager: FileManager = .default) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    static func shouldSelect(
        agentID: UUID,
        projectID: UUID?,
        selectedAgentID: UUID,
        selectedProjectID: UUID?
    ) -> Bool {
        agentID != selectedAgentID || projectID != selectedProjectID
    }
}
