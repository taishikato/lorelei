import Foundation

@MainActor
final class AgentProjectSessionController {
    enum Error: Swift.Error, Equatable {
        case selectionUnavailable
        case projectDirectoryUnavailable(path: String)
    }

    struct AgentProjectSessionCapture: Equatable {
        let agent: AgentRecord
        let project: ProjectRecord?
        let session: ProjectSessionRecord
    }

    private let store: AgentProjectStore
    private let generalWorkingDirectory: () -> String
    private let fileManager: FileManager

    init(
        store: AgentProjectStore,
        generalWorkingDirectory: @escaping () -> String,
        fileManager: FileManager = .default
    ) {
        self.store = store
        self.generalWorkingDirectory = generalWorkingDirectory
        self.fileManager = fileManager
    }

    func captureSelectedSession() throws -> AgentProjectSessionCapture {
        guard let agent = store.snapshot.agents.first(where: { $0.id == store.selectedAgentID }),
              let session = store.selectedSession
        else {
            throw Error.selectionUnavailable
        }

        let project: ProjectRecord?
        if let projectID = store.selectedProjectID {
            guard let selectedProject = store.snapshot.projects.first(where: { $0.id == projectID }) else {
                throw Error.selectionUnavailable
            }
            project = selectedProject
        } else {
            project = nil
        }

        return AgentProjectSessionCapture(agent: agent, project: project, session: session)
    }

    func threadTarget(for capture: AgentProjectSessionCapture) throws -> CodexAppServerThreadTarget {
        let cwd: String
        if let project = capture.project {
            let path = project.directoryPath
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else {
                throw Error.projectDirectoryUnavailable(path: path)
            }
            cwd = path
        } else {
            cwd = generalWorkingDirectory()
        }

        let threadID = capture.session.threadID
        let developerInstructions: String?
        if threadID == nil {
            let trimmed = capture.agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            developerInstructions = trimmed.isEmpty ? nil : trimmed
        } else {
            developerInstructions = nil
        }

        return CodexAppServerThreadTarget(
            threadID: threadID,
            cwd: cwd,
            developerInstructions: developerInstructions
        )
    }

    /// The capture to start a fresh thread with when thread/resume rejected
    /// the session's stored thread. The store keeps the stale ID until the
    /// fresh thread actually starts (`replaceUnresumableThreadID`), so a
    /// failed start loses nothing.
    func captureForFreshThread(replacing capture: AgentProjectSessionCapture) -> AgentProjectSessionCapture {
        var session = capture.session
        session.threadID = nil
        return AgentProjectSessionCapture(agent: capture.agent, project: capture.project, session: session)
    }

    /// Saves the fresh thread in place of the one thread/resume rejected,
    /// unless the session's thread changed in the meantime.
    func replaceUnresumableThreadID(
        _ staleThreadID: String,
        with threadID: String,
        for capture: AgentProjectSessionCapture
    ) throws {
        guard let current = store.snapshot.sessions.first(where: { $0.id == capture.session.id }),
              current.agentID == capture.session.agentID,
              current.projectID == capture.session.projectID,
              current.threadID == staleThreadID
        else {
            return
        }

        try store.setThreadID(threadID, for: current.id)
    }

    func persistFirstThreadID(_ threadID: String, for capture: AgentProjectSessionCapture) throws {
        guard let current = store.snapshot.sessions.first(where: { $0.id == capture.session.id }),
              current.agentID == capture.session.agentID,
              current.projectID == capture.session.projectID,
              current.threadID == nil
        else {
            return
        }

        try store.setThreadID(threadID, for: current.id)
    }
}
