//
//  AgentProjectStoreTests.swift
//  LoreleiTests
//
//  Isolated persistence tests for Agent, Project, and ProjectSession metadata.
//

import Foundation
import Testing
@testable import Lorelei

@MainActor
struct AgentProjectStoreTests {
    @Test func defaultProjectNameUsesFolderLastComponent() {
        #expect(
            AgentProjectStore.defaultProjectName(from: URL(fileURLWithPath: "/Users/example/Campaign"))
                == "Campaign"
        )
        #expect(
            AgentProjectStore.defaultProjectName(from: URL(fileURLWithPath: "/Users/example/Campaign/"))
                == "Campaign"
        )
        #expect(AgentProjectStore.defaultProjectName(folderLastComponent: "  ") == AgentProjectStore.fallbackProjectName)
        #expect(AgentProjectStore.defaultProjectName(folderLastComponent: "") == AgentProjectStore.fallbackProjectName)
    }

    @Test func emptyStoreCreatesBuiltInLoreleiAndGeneralSession() throws {
        let store = try AgentProjectStore(storageURL: makeTemporaryDirectory().appending(path: "agents.json"))
        #expect(store.activeAgents.map(\.name) == ["Lorelei"])
        #expect(store.selectedProjectID == nil)
        #expect(store.selectedSession?.agentID == store.selectedAgentID)
    }

    @Test func sameAgentAndProjectResolveOneStableSession() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let agent = try store.createAgent(name: "Marketing Bot", title: "Marketing", instructions: "Own market research.")
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        let first = try #require(try store.select(agentID: agent.id, projectID: project.id))
        let second = try #require(try store.select(agentID: agent.id, projectID: project.id))
        #expect(first.id == second.id)
    }

    @Test func persistedSnapshotRoundTripsAtomically() throws {
        let root = try makeTemporaryDirectory()
        let storageURL = root.appending(path: "agents.json")
        let projectDirectory = root.appending(path: "campaign", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)

        let store = try AgentProjectStore(storageURL: storageURL)
        let agent = try store.createAgent(name: "Marketing Bot", title: "Marketing", instructions: "Own market research.")
        let project = try store.addProject(name: "Campaign", directoryURL: projectDirectory)
        let session = try #require(try store.select(agentID: agent.id, projectID: project.id))
        try store.setThreadID("thread-42", for: session.id)

        let reloaded = try AgentProjectStore(storageURL: storageURL)
        #expect(reloaded.snapshot.schemaVersion == 1)
        #expect(reloaded.activeAgents.map(\.name) == ["Lorelei", "Marketing Bot"])
        #expect(reloaded.activeProjects.map(\.name) == ["Campaign"])
        #expect(reloaded.selectedAgentID == agent.id)
        #expect(reloaded.selectedProjectID == project.id)
        #expect(reloaded.selectedSession?.id == session.id)
        #expect(reloaded.selectedSession?.threadID == "thread-42")
        #expect(reloaded.selectedSession?.agentID == agent.id)
        #expect(reloaded.selectedSession?.projectID == project.id)

        let leftoverTemps = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.contains(".tmp") }
        #expect(leftoverTemps.isEmpty)
    }

    @Test func persistedSnapshotUsesSchemaVersion1() throws {
        let storageURL = try makeTemporaryDirectory().appending(path: "agents.json")
        _ = try AgentProjectStore(storageURL: storageURL)

        let data = try Data(contentsOf: storageURL)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["schemaVersion"] as? Int == 1)
    }

    @Test func duplicateStandardizedDirectoryIsRejected() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        _ = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)

        let standardizedPath = AgentProjectStore.normalizedDirectoryPath(from: projectDirectory)
        #expect(throws: AgentProjectStoreError.duplicateProjectDirectory(standardizedPath)) {
            try store.addProject(name: "Copy", directoryURL: projectDirectory)
        }
        #expect(store.activeProjects.map(\.name) == ["Lorelei"])
    }

    @Test func duplicateDirectoryWithRelativeComponentsIsRejected() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        _ = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)

        let aliasedDirectory = root.appending(path: "project/../project", directoryHint: .isDirectory)
        let standardizedPath = AgentProjectStore.normalizedDirectoryPath(from: projectDirectory)
        #expect(throws: AgentProjectStoreError.duplicateProjectDirectory(standardizedPath)) {
            try store.addProject(name: "Alias", directoryURL: aliasedDirectory)
        }
    }

    @Test func reAddingArchivedProjectFolderUnarchivesItWithItsSessions() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        let session = try #require(try store.select(agentID: store.selectedAgentID, projectID: project.id))
        try store.setThreadID("thread-kept", for: session.id)
        try store.archiveProject(id: project.id)
        #expect(store.activeProjects.isEmpty)

        let restored = try store.addProject(name: "Replacement", directoryURL: projectDirectory)

        #expect(restored.id == project.id)
        #expect(restored.name == "Replacement")
        #expect(!restored.isArchived)
        #expect(store.activeProjects.map(\.id) == [project.id])
        #expect(store.snapshot.projects.count == 1)
        let reselected = try #require(try store.select(agentID: store.selectedAgentID, projectID: restored.id))
        #expect(reselected.id == session.id)
        #expect(reselected.threadID == "thread-kept")
    }

    @Test func repairIntoArchivedProjectFolderIsStillRejected() throws {
        let root = try makeTemporaryDirectory()
        let archivedDirectory = root.appending(path: "archived", directoryHint: .isDirectory)
        let activeDirectory = root.appending(path: "active", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: archivedDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: activeDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let archived = try store.addProject(name: "Archived", directoryURL: archivedDirectory)
        let active = try store.addProject(name: "Active", directoryURL: activeDirectory)
        try store.archiveProject(id: archived.id)

        #expect(throws: AgentProjectStoreError.duplicateProjectDirectory(archived.directoryPath)) {
            try store.repairProjectDirectory(id: active.id, directoryURL: archivedDirectory)
        }
    }

    @Test func normalizedDirectoryPathIsLexical() {
        #expect(AgentProjectStore.normalizedDirectoryPath("/Users/example/Project") == "/Users/example/Project")
        #expect(AgentProjectStore.normalizedDirectoryPath("/Users/example/Project/") == "/Users/example/Project")
        #expect(AgentProjectStore.normalizedDirectoryPath("/Users//example/./nested/../Project//") == "/Users/example/Project")
        #expect(AgentProjectStore.normalizedDirectoryPath("/private/tmp/missing") == "/private/tmp/missing")
        #expect(AgentProjectStore.normalizedDirectoryPath("/") == "/")
        #expect(AgentProjectStore.normalizedDirectoryPath("/..") == "/")
        #expect(
            AgentProjectStore.normalizedDirectoryPath(from: URL(fileURLWithPath: "/Users/example/Project", isDirectory: true))
                == "/Users/example/Project"
        )
    }

    @Test func projectSavedWhileFolderMissingSurvivesFolderCreationAndReload() throws {
        let root = try makeTemporaryDirectory()
        let storageURL = root.appending(path: "agents.json")
        let missingPath = root.path(percentEncoded: false) + "/later"
        // Without a directory hint, Foundation decides the URL's form by
        // looking at the filesystem: no trailing slash while it is missing.
        let missingURL = URL(fileURLWithPath: missingPath)

        let store = try AgentProjectStore(storageURL: storageURL)
        let project = try store.addProject(name: "Later", directoryURL: missingURL)
        _ = try store.select(agentID: store.selectedAgentID, projectID: project.id)

        try FileManager.default.createDirectory(atPath: missingPath, withIntermediateDirectories: true)
        let session = try #require(store.selectedSession)
        try store.setThreadID("thread-after-create", for: session.id)
        #expect(throws: AgentProjectStoreError.duplicateProjectDirectory(project.directoryPath)) {
            try store.addProject(name: "Copy", directoryURL: URL(fileURLWithPath: missingPath))
        }

        let reloaded = try AgentProjectStore(storageURL: storageURL)
        #expect(reloaded.activeProjects.map(\.id) == [project.id])
        #expect(reloaded.selectedProjectID == project.id)
        #expect(reloaded.selectedSession?.threadID == "thread-after-create")
        #expect(try corruptSiblings(of: storageURL).isEmpty)
    }

    /// Stored paths from older builds may carry any lexical variant of the
    /// folder; loading canonicalizes them instead of resetting agents.json.
    @Test(arguments: ["", "/", "//", "/."])
    func storedProjectPathLoadsInAnyLexicalForm(suffix: String) throws {
        let root = try makeTemporaryDirectory()
        let storageURL = root.appending(path: "agents.json")
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: storageURL)
        let project = try store.addProject(name: "Project", directoryURL: projectDirectory)
        _ = try store.select(agentID: store.selectedAgentID, projectID: project.id)

        let data = try Data(contentsOf: storageURL)
        var root0 = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var projects = try #require(root0["projects"] as? [[String: Any]])
        projects[0]["directoryPath"] = project.directoryPath + suffix
        root0["projects"] = projects
        try JSONSerialization.data(withJSONObject: root0).write(to: storageURL, options: .atomic)

        let reloaded = try AgentProjectStore(storageURL: storageURL)
        #expect(reloaded.activeProjects.map(\.id) == [project.id])
        #expect(reloaded.activeProjects.first?.directoryPath == project.directoryPath)
        #expect(reloaded.selectedProjectID == project.id)
        #expect(try corruptSiblings(of: storageURL).isEmpty)
    }

    /// Older builds could store one folder twice, once with a trailing
    /// slash. Loading keeps one project for the folder instead of resetting
    /// agents.json, and the sessions and selection that pointed at the
    /// dropped copy move to the survivor.
    @Test func storedDuplicateProjectFoldersMergeInsteadOfResettingTheFile() throws {
        let root = try makeTemporaryDirectory()
        let storageURL = root.appending(path: "agents.json")
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: storageURL)
        let second = try store.createAgent(name: "Second", title: "", instructions: "")
        let project = try store.addProject(name: "Project", directoryURL: projectDirectory)
        let firstSession = try #require(try store.select(agentID: store.selectedAgentID, projectID: project.id))
        try store.setThreadID("thread-original", for: firstSession.id)
        let firstAgentID = store.selectedAgentID
        let duplicateID = UUID()
        let duplicateSessionID = UUID()
        let secondAgentSessionID = UUID()

        _ = try writeMutatedSnapshotJSON(at: storageURL) { root in
            var projects = try #require(root["projects"] as? [[String: Any]])
            var duplicate = projects[0]
            duplicate["id"] = duplicateID.uuidString
            duplicate["name"] = "Project copy"
            duplicate["directoryPath"] = project.directoryPath + "/"
            projects.append(duplicate)
            root["projects"] = projects

            var sessions = try #require(root["sessions"] as? [[String: Any]])
            let original = try #require(sessions.first { $0["id"] as? String == firstSession.id.uuidString })
            // The first agent has a thread-less session on the copy too;
            // the second agent only ever used the copy, with a thread.
            var duplicateSession = original
            duplicateSession["id"] = duplicateSessionID.uuidString
            duplicateSession["projectID"] = duplicateID.uuidString
            duplicateSession.removeValue(forKey: "threadID")
            sessions.append(duplicateSession)
            var secondAgentSession = original
            secondAgentSession["id"] = secondAgentSessionID.uuidString
            secondAgentSession["agentID"] = second.id.uuidString
            secondAgentSession["projectID"] = duplicateID.uuidString
            secondAgentSession["threadID"] = "thread-second"
            sessions.append(secondAgentSession)
            root["sessions"] = sessions
            root["selectedProjectID"] = duplicateID.uuidString
        }

        let reloaded = try AgentProjectStore(storageURL: storageURL)
        #expect(try corruptSiblings(of: storageURL).isEmpty)
        #expect(reloaded.activeAgents.map(\.id).contains(second.id))
        #expect(reloaded.snapshot.projects.map(\.id) == [project.id])
        #expect(reloaded.snapshot.projects.first?.directoryPath == project.directoryPath)
        #expect(reloaded.selectedAgentID == firstAgentID)
        #expect(reloaded.selectedProjectID == project.id)
        #expect(reloaded.selectedSession?.id == firstSession.id)
        #expect(reloaded.selectedSession?.threadID == "thread-original")
        let projectSessions = reloaded.snapshot.sessions.filter { $0.projectID == project.id }
        let projectSessionIDs = Set(projectSessions.map(\.id))
        #expect(projectSessionIDs == [firstSession.id, secondAgentSessionID])
        #expect(projectSessions.first { $0.agentID == second.id }?.threadID == "thread-second")

        // The merged snapshot is valid, so the next change persists it.
        _ = try reloaded.select(agentID: second.id, projectID: project.id)
        let again = try AgentProjectStore(storageURL: storageURL)
        #expect(again.snapshot.projects.map(\.id) == [project.id])
        #expect(again.selectedSession?.threadID == "thread-second")
    }

    /// The merge can drop a session that has a thread (the agent had one
    /// on each copy of the folder). Its thread ID is logged, and the file as
    /// it was is kept beside agents.json before the merged snapshot first
    /// replaces it - once, and only when a merge happened.
    @Test func mergeLogsTheDroppedThreadAndBacksUpTheOriginalBeforeRewriting() throws {
        let root = try makeTemporaryDirectory()
        let storageURL = root.appending(path: "agents.json")
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: storageURL)
        let project = try store.addProject(name: "Project", directoryURL: projectDirectory)
        let keptSession = try #require(try store.select(agentID: store.selectedAgentID, projectID: project.id))
        try store.setThreadID("thread-kept", for: keptSession.id)
        let duplicateID = UUID()
        let droppedSessionID = UUID()
        let droppedThreadID = "thread-dropped-\(UUID().uuidString)"

        let originalBytes = try writeMutatedSnapshotJSON(at: storageURL) { root in
            var projects = try #require(root["projects"] as? [[String: Any]])
            var duplicate = projects[0]
            duplicate["id"] = duplicateID.uuidString
            duplicate["directoryPath"] = project.directoryPath + "/"
            projects.append(duplicate)
            root["projects"] = projects

            var sessions = try #require(root["sessions"] as? [[String: Any]])
            var dropped = try #require(sessions.first { $0["id"] as? String == keptSession.id.uuidString })
            dropped["id"] = droppedSessionID.uuidString
            dropped["projectID"] = duplicateID.uuidString
            dropped["threadID"] = droppedThreadID
            dropped["lastUsedAt"] = "2020-01-01T00:00:00Z"
            sessions.append(dropped)
            root["sessions"] = sessions
        }

        let reloaded = try AgentProjectStore(storageURL: storageURL)
        #expect(reloaded.selectedSession?.id == keptSession.id)
        #expect(!reloaded.snapshot.sessions.contains { $0.id == droppedSessionID })
        let log = try String(contentsOfFile: LoreleiDiagLog.path, encoding: .utf8)
        let droppedLine = try #require(log.split(separator: "\n").first { $0.contains(droppedSessionID.uuidString) })
        #expect(droppedLine.contains(droppedThreadID))
        #expect(droppedLine.contains(keptSession.id.uuidString))
        // Loading alone rewrites nothing, so it backs up nothing.
        #expect(try backupSiblings(of: storageURL).isEmpty)
        #expect(try Data(contentsOf: storageURL) == originalBytes)

        _ = try reloaded.select(agentID: reloaded.selectedAgentID, projectID: nil)
        let backups = try backupSiblings(of: storageURL)
        #expect(backups.count == 1)
        #expect(try Data(contentsOf: try #require(backups.first)) == originalBytes)
        #expect(try corruptSiblings(of: storageURL).isEmpty)

        _ = try reloaded.select(agentID: reloaded.selectedAgentID, projectID: project.id)
        let again = try AgentProjectStore(storageURL: storageURL)
        _ = try again.select(agentID: again.selectedAgentID, projectID: nil)
        #expect(try backupSiblings(of: storageURL).count == 1)
    }

    @Test func pathsAreStoredInStandardizedForm() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "nested/../project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let project = try store.addProject(name: "Project", directoryURL: projectDirectory)

        let expectedPath = AgentProjectStore.normalizedDirectoryPath(from: projectDirectory)
        #expect(project.directoryPath == expectedPath)
        #expect(store.activeProjects[0].directoryPath == expectedPath)
        #expect(!project.directoryPath.contains(".."))
    }

    @Test func selectUnknownAgentRejectsReferentialIntegrity() throws {
        let store = try AgentProjectStore(storageURL: makeTemporaryDirectory().appending(path: "agents.json"))
        let unknownID = UUID()

        #expect(throws: AgentProjectStoreError.agentNotFound(unknownID)) {
            try store.select(agentID: unknownID, projectID: nil)
        }
        #expect(store.activeAgents.map(\.name) == ["Lorelei"])
        #expect(store.selectedSession?.agentID == store.selectedAgentID)
    }

    @Test func selectUnknownProjectRejectsReferentialIntegrity() throws {
        let store = try AgentProjectStore(storageURL: makeTemporaryDirectory().appending(path: "agents.json"))
        let unknownProjectID = UUID()

        #expect(throws: AgentProjectStoreError.projectNotFound(unknownProjectID)) {
            try store.select(agentID: store.selectedAgentID, projectID: unknownProjectID)
        }
        #expect(store.selectedProjectID == nil)
    }

    @Test func archiveAgentHidesRecordsButKeepsSessionMetadata() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let agent = try store.createAgent(name: "Marketing Bot", title: "Marketing", instructions: "Own market research.")
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        let session = try #require(try store.select(agentID: agent.id, projectID: project.id))
        try store.setThreadID("thread-keep", for: session.id)

        try store.archiveAgent(id: agent.id)

        #expect(store.activeAgents.map(\.name) == ["Lorelei"])
        #expect(store.snapshot.agents.contains { $0.id == agent.id && $0.isArchived })
        #expect(store.snapshot.sessions.contains { $0.id == session.id && $0.threadID == "thread-keep" })
        #expect(store.selectedAgentID != agent.id)
        #expect(store.selectedSession?.agentID == store.selectedAgentID)
        #expect(store.selectedSession?.threadID != "thread-keep")
    }

    @Test func archiveProjectRemovesFromSelectionButKeepsSessionMetadata() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        let session = try #require(try store.select(agentID: store.selectedAgentID, projectID: project.id))
        try store.setThreadID("thread-project", for: session.id)

        try store.archiveProject(id: project.id)

        #expect(store.activeProjects.isEmpty)
        #expect(store.snapshot.projects.contains { $0.id == project.id && $0.isArchived })
        #expect(store.snapshot.sessions.contains { $0.id == session.id && $0.threadID == "thread-project" })
        #expect(store.selectedProjectID == nil)
        #expect(store.selectedSession?.projectID == nil)
        #expect(store.selectedSession?.id != session.id)
    }

    @Test func cannotArchiveTheLastActiveAgent() throws {
        let store = try AgentProjectStore(storageURL: makeTemporaryDirectory().appending(path: "agents.json"))
        let loreleiID = store.selectedAgentID

        #expect(throws: AgentProjectStoreError.cannotArchiveLastActiveAgent) {
            try store.archiveAgent(id: loreleiID)
        }
        #expect(store.activeAgents.map(\.name) == ["Lorelei"])
        #expect(store.selectedAgentID == loreleiID)
    }

    @Test func setThreadIDReplacesExistingThreadID() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let agent = try store.createAgent(name: "Marketing Bot", title: "Marketing", instructions: "Own market research.")
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        let session = try #require(try store.select(agentID: agent.id, projectID: project.id))

        try store.setThreadID("thread-1", for: session.id)
        #expect(store.selectedSession?.threadID == "thread-1")
        try store.setThreadID("thread-2", for: session.id)
        #expect(store.selectedSession?.id == session.id)
        #expect(store.selectedSession?.threadID == "thread-2")
    }

    @Test func createAgentCreatesAGeneralSession() throws {
        let store = try AgentProjectStore(storageURL: makeTemporaryDirectory().appending(path: "agents.json"))
        let agent = try store.createAgent(name: "Marketing Bot", title: "Marketing", instructions: "Own market research.")

        #expect(store.snapshot.sessions.contains { $0.agentID == agent.id && $0.projectID == nil })
    }

    @Test func emptyAgentNameIsRejected() throws {
        let store = try AgentProjectStore(storageURL: makeTemporaryDirectory().appending(path: "agents.json"))

        #expect(throws: AgentProjectStoreError.emptyName) {
            try store.createAgent(name: "   ", title: "Marketing", instructions: "Own market research.")
        }
        #expect(store.activeAgents.map(\.name) == ["Lorelei"])
    }

    @Test func updateAgentPersistsTrimmedFields() throws {
        let storageURL = try makeTemporaryDirectory().appending(path: "agents.json")
        let store = try AgentProjectStore(storageURL: storageURL)
        let agent = try store.createAgent(name: "Marketing Bot", title: "Marketing", instructions: "Own market research.")

        let updated = try store.updateAgent(
            id: agent.id,
            name: "  Growth Bot ",
            title: " Growth ",
            instructions: "Find new channels."
        )
        #expect(updated.name == "Growth Bot")
        #expect(updated.title == "Growth")
        #expect(updated.instructions == "Find new channels.")

        let reloaded = try AgentProjectStore(storageURL: storageURL)
        let reloadedAgent = try #require(reloaded.snapshot.agents.first { $0.id == agent.id })
        #expect(reloadedAgent.name == "Growth Bot")
        #expect(reloadedAgent.title == "Growth")
        #expect(reloadedAgent.instructions == "Find new channels.")
    }

    @Test func updateProjectRenamesWithoutChangingPath() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)

        let updated = try store.updateProject(id: project.id, name: " Desktop ")
        #expect(updated.name == "Desktop")
        #expect(updated.directoryPath == project.directoryPath)
    }

    @Test func repairProjectDirectoryUpdatesStandardizedPath() throws {
        let root = try makeTemporaryDirectory()
        let originalDirectory = root.appending(path: "old", directoryHint: .isDirectory)
        let repairedDirectory = root.appending(path: "new/../moved", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: originalDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repairedDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let project = try store.addProject(name: "Lorelei", directoryURL: originalDirectory)

        let repaired = try store.repairProjectDirectory(id: project.id, directoryURL: repairedDirectory)
        let expectedPath = AgentProjectStore.normalizedDirectoryPath(from: repairedDirectory)
        #expect(repaired.directoryPath == expectedPath)
        #expect(store.activeProjects[0].directoryPath == expectedPath)
    }

    @Test func repairProjectDirectoryRejectsDuplicatePath() throws {
        let root = try makeTemporaryDirectory()
        let firstDirectory = root.appending(path: "first", directoryHint: .isDirectory)
        let secondDirectory = root.appending(path: "second", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: firstDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        _ = try store.addProject(name: "First", directoryURL: firstDirectory)
        let second = try store.addProject(name: "Second", directoryURL: secondDirectory)

        let standardizedPath = AgentProjectStore.normalizedDirectoryPath(from: firstDirectory)
        #expect(throws: AgentProjectStoreError.duplicateProjectDirectory(standardizedPath)) {
            try store.repairProjectDirectory(id: second.id, directoryURL: firstDirectory)
        }
        #expect(store.snapshot.projects.first { $0.id == second.id }?.directoryPath
            == AgentProjectStore.normalizedDirectoryPath(from: secondDirectory))
    }

    @Test func corruptFileIsPreservedAndReplacedWithDefaults() throws {
        let root = try makeTemporaryDirectory()
        let storageURL = root.appending(path: "agents.json")
        let garbage = Data("this is not json {".utf8)
        try garbage.write(to: storageURL, options: .atomic)

        let store = try AgentProjectStore(storageURL: storageURL)
        #expect(store.activeAgents.map(\.name) == ["Lorelei"])
        #expect(store.selectedProjectID == nil)

        let corruptFiles = try corruptSiblings(of: storageURL)
        #expect(corruptFiles.count == 1)
        #expect(try Data(contentsOf: corruptFiles[0]) == garbage)

        let reloaded = try Data(contentsOf: storageURL)
        let decoded = try JSONSerialization.jsonObject(with: reloaded) as? [String: Any]
        #expect(decoded?["schemaVersion"] as? Int == 1)
    }

    @Test func invalidDecodedSnapshotIsPreservedAsCorrupt() throws {
        let root = try makeTemporaryDirectory()
        let storageURL = root.appending(path: "agents.json")
        let missingAgentID = UUID()
        let loreleiID = UUID()
        let now = ISO8601DateFormatter().string(from: Date())
        let invalidJSON = """
        {
          "schemaVersion": 1,
          "agents": [
            {
              "id": "\(loreleiID.uuidString)",
              "name": "Lorelei",
              "title": "",
              "instructions": "",
              "createdAt": "\(now)",
              "updatedAt": "\(now)",
              "appearanceSeed": 1,
              "isArchived": false
            }
          ],
          "projects": [],
          "sessions": [
            {
              "id": "\(UUID().uuidString)",
              "agentID": "\(missingAgentID.uuidString)",
              "projectID": null,
              "threadID": null,
              "createdAt": "\(now)",
              "updatedAt": "\(now)",
              "lastUsedAt": "\(now)"
            }
          ],
          "selectedAgentID": "\(loreleiID.uuidString)",
          "selectedProjectID": null
        }
        """
        let originalBytes = Data(invalidJSON.utf8)
        try originalBytes.write(to: storageURL, options: .atomic)

        let store = try AgentProjectStore(storageURL: storageURL)
        #expect(store.activeAgents.map(\.name) == ["Lorelei"])
        #expect(store.snapshot.sessions.allSatisfy { $0.agentID != missingAgentID })

        let corruptFiles = try corruptSiblings(of: storageURL)
        #expect(corruptFiles.count == 1)
        #expect(try Data(contentsOf: corruptFiles[0]) == originalBytes)
    }

    @Test func writeFailureKeepsPreviousInMemorySnapshot() throws {
        let root = try makeTemporaryDirectory()
        let storageURL = root.appending(path: "agents.json")
        _ = try AgentProjectStore(storageURL: storageURL)

        let store = try AgentProjectStore(
            storageURL: storageURL,
            persistence: testPersistence(
                persistAtomically: { _, _ in throw PersistenceFailure() }
            )
        )
        let originalAgentID = store.selectedAgentID
        let originalSnapshot = store.snapshot

        #expect(throws: AgentProjectStoreError.writeFailed) {
            try store.createAgent(name: "Marketing Bot", title: "Marketing", instructions: "Own market research.")
        }
        #expect(store.snapshot == originalSnapshot)
        #expect(store.activeAgents.map(\.name) == ["Lorelei"])
        #expect(store.selectedAgentID == originalAgentID)
    }

    @Test func migrationPersistenceFailureLeavesWorkspaceMigrationMarkerUnconsumed() throws {
        let root = try makeTemporaryDirectory()
        let workspace = root.appending(path: "OldProject", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(workspace.path, forKey: WorkspaceSettingsStore.selectedWorkspacePathDefaultsKey)
        let workspaceStore = WorkspaceSettingsStore(defaults: defaults)

        #expect(throws: AgentProjectStoreError.writeFailed) {
            try AgentProjectStore(
                storageURL: root.appending(path: "agents.json"),
                workspaceSettingsStore: workspaceStore,
                persistence: testPersistence(
                    persistAtomically: { _, _ in throw PersistenceFailure() }
                )
            )
        }
        #expect(workspaceStore.peekSelectedWorkspacePathForMigration() == workspace.path)
    }

    @Test func corruptPreservationFailureThrowsAndLeavesOriginalUnchanged() throws {
        let root = try makeTemporaryDirectory()
        let storageURL = root.appending(path: "agents.json")
        let garbage = Data("this is not json {".utf8)
        try garbage.write(to: storageURL, options: .atomic)

        #expect(throws: AgentProjectStoreError.corruptBackupFailed) {
            try AgentProjectStore(
                storageURL: storageURL,
                persistence: testPersistence(
                    preserveCorruptOriginal: { _ in throw PersistenceFailure() }
                )
            )
        }
        #expect(try Data(contentsOf: storageURL) == garbage)
        #expect(try corruptSiblings(of: storageURL).isEmpty)
    }

    @Test func legacyAgentsJSONTmpSentinelDoesNotInterfereWithLivePersistence() throws {
        let root = try makeTemporaryDirectory()
        let storageURL = root.appending(path: "agents.json")
        let sentinelURL = root.appending(path: "agents.json.tmp")
        let sentinel = Data("legacy-tmp-sentinel".utf8)
        try sentinel.write(to: sentinelURL, options: .atomic)

        let store = try AgentProjectStore(storageURL: storageURL)
        #expect(store.activeAgents.map(\.name) == ["Lorelei"])
        #expect(try Data(contentsOf: sentinelURL) == sentinel)

        let leftoverTemps = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.contains(".tmp") }
        #expect(leftoverTemps.map(\.lastPathComponent) == ["agents.json.tmp"])
    }

    @Test func migratesOldWorkspaceSelectionIntoBuiltInAgentProject() throws {
        let root = try makeTemporaryDirectory()
        let workspace = root.appending(path: "OldProject", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(workspace.path, forKey: WorkspaceSettingsStore.selectedWorkspacePathDefaultsKey)
        let workspaceStore = WorkspaceSettingsStore(defaults: defaults)

        let storageURL = root.appending(path: "agents.json")
        let store = try AgentProjectStore(
            storageURL: storageURL,
            workspaceSettingsStore: workspaceStore
        )

        #expect(store.activeAgents.map(\.name) == ["Lorelei"])
        #expect(store.activeProjects.count == 1)
        let migrated = try #require(store.activeProjects.first)
        #expect(migrated.directoryPath == AgentProjectStore.normalizedDirectoryPath(from: workspace))
        #expect(migrated.name == "OldProject")
        #expect(store.selectedProjectID == migrated.id)
        #expect(store.selectedSession?.agentID == store.selectedAgentID)
        #expect(store.selectedSession?.projectID == migrated.id)
        #expect(defaults.string(forKey: WorkspaceSettingsStore.selectedWorkspacePathDefaultsKey) == workspace.path)

        let reloaded = try AgentProjectStore(
            storageURL: storageURL,
            workspaceSettingsStore: workspaceStore
        )
        #expect(reloaded.activeProjects.count == 1)
        #expect(reloaded.activeProjects[0].id == migrated.id)
        #expect(reloaded.selectedProjectID == migrated.id)

        let secondRoot = try makeTemporaryDirectory()
        let secondStore = try AgentProjectStore(
            storageURL: secondRoot.appending(path: "agents.json"),
            workspaceSettingsStore: workspaceStore
        )
        #expect(secondStore.activeProjects.isEmpty)
        #expect(secondStore.selectedProjectID == nil)
    }

    @Test func workspaceMigrationIsSkippedWhenNoSelectionExists() throws {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let workspaceStore = WorkspaceSettingsStore(defaults: defaults)

        let store = try AgentProjectStore(
            storageURL: makeTemporaryDirectory().appending(path: "agents.json"),
            workspaceSettingsStore: workspaceStore
        )
        #expect(store.activeProjects.isEmpty)
        #expect(store.selectedProjectID == nil)
        #expect(workspaceStore.peekSelectedWorkspacePathForMigration() == nil)
    }

    @Test func selectUpdatesProjectLastOpenedTimestamp() async throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        let originalOpenedAt = project.lastOpenedAt

        try await Task.sleep(for: .milliseconds(20))
        _ = try store.select(agentID: store.selectedAgentID, projectID: project.id)

        let updated = try #require(store.snapshot.projects.first { $0.id == project.id })
        #expect(updated.lastOpenedAt > originalOpenedAt)
    }

    @Test func setThreadIDTrimsWhitespaceAndRejectsBlank() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        let session = try #require(try store.select(agentID: store.selectedAgentID, projectID: project.id))

        try store.setThreadID("  thread-42\n", for: session.id)
        #expect(store.selectedSession?.threadID == "thread-42")

        #expect(throws: AgentProjectStoreError.emptyThreadID) {
            try store.setThreadID(" \n ", for: session.id)
        }
        #expect(store.selectedSession?.threadID == "thread-42")
    }

    @Test func decodedBlankAndWhitespaceNamesAreCorrupt() throws {
        try assertMutatedSnapshotIsCorrupt { $0["agents"] = mutatedRecords($0["agents"], field: "name", value: "") }
        try assertMutatedSnapshotIsCorrupt { $0["agents"] = mutatedRecords($0["agents"], field: "name", value: "  Lorelei  ") }
        try assertMutatedSnapshotIsCorrupt { $0["projects"] = mutatedRecords($0["projects"], field: "name", value: "") }
        try assertMutatedSnapshotIsCorrupt { $0["projects"] = mutatedRecords($0["projects"], field: "name", value: "  Project  ") }
    }

    @Test func decodedRelativeAndBlankProjectPathsAreCorrupt() throws {
        try assertMutatedSnapshotIsCorrupt { $0["projects"] = mutatedRecords($0["projects"], field: "directoryPath", value: "relative/path") }
        try assertMutatedSnapshotIsCorrupt { $0["projects"] = mutatedRecords($0["projects"], field: "directoryPath", value: "") }
    }

    @Test func decodedBlankAndUntrimmedThreadIDsAreCorrupt() throws {
        try assertMutatedSnapshotIsCorrupt { $0["sessions"] = mutatedRecords($0["sessions"], field: "threadID", value: "") }
        try assertMutatedSnapshotIsCorrupt { root in
            var sessions = try #require(root["sessions"] as? [[String: Any]])
            let index = try #require(sessions.firstIndex { ($0["threadID"] as? String) == "thread-1" })
            sessions[index]["threadID"] = "  thread-1  "
            root["sessions"] = sessions
        }
    }
}

private struct PersistenceFailure: Error {}

private func testPersistence(
    dataIfExists: ((URL) throws -> Data?)? = nil,
    persistAtomically: ((Data, URL) throws -> Void)? = nil,
    preserveCorruptOriginal: ((URL) throws -> Void)? = nil
) -> AgentProjectPersistence {
    let live = AgentProjectPersistence.live
    return AgentProjectPersistence(
        dataIfExists: dataIfExists ?? live.dataIfExists,
        persistAtomically: persistAtomically ?? live.persistAtomically,
        preserveCorruptOriginal: preserveCorruptOriginal ?? live.preserveCorruptOriginal,
        preserveOriginalBeforeRepair: live.preserveOriginalBeforeRepair
    )
}

private func makeIsolatedDefaults() -> (UserDefaults, String) {
    let suiteName = "AgentProjectStoreTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    return (defaults, suiteName)
}

private func corruptSiblings(of storageURL: URL) throws -> [URL] {
    let prefix = storageURL.lastPathComponent + ".corrupt-"
    return try FileManager.default.contentsOfDirectory(
        at: storageURL.deletingLastPathComponent(),
        includingPropertiesForKeys: nil
    ).filter { $0.lastPathComponent.hasPrefix(prefix) }
}

private func backupSiblings(of storageURL: URL) throws -> [URL] {
    let prefix = storageURL.lastPathComponent + ".premerge-"
    return try FileManager.default.contentsOfDirectory(
        at: storageURL.deletingLastPathComponent(),
        includingPropertiesForKeys: nil
    ).filter { $0.lastPathComponent.hasPrefix(prefix) }
}

private func mutatedRecords(_ value: Any?, field: String, value newValue: Any, index: Int = 0) -> [[String: Any]] {
    var records = value as! [[String: Any]]
    records[index][field] = newValue
    return records
}

private func writeMutatedSnapshotJSON(
    at storageURL: URL,
    mutate: (inout [String: Any]) throws -> Void
) throws -> Data {
    var root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: storageURL)) as? [String: Any])
    try mutate(&root)
    let data = try JSONSerialization.data(withJSONObject: root)
    try data.write(to: storageURL, options: .atomic)
    return data
}

@MainActor
private func assertMutatedSnapshotIsCorrupt(
    mutate: (inout [String: Any]) throws -> Void
) throws {
    let root = try makeTemporaryDirectory()
    let storageURL = root.appending(path: "agents.json")
    let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
    let store = try AgentProjectStore(storageURL: storageURL)
    let project = try store.addProject(name: "Project", directoryURL: projectDirectory)
    let session = try #require(try store.select(agentID: store.selectedAgentID, projectID: project.id))
    try store.setThreadID("thread-1", for: session.id)

    let originalBytes = try writeMutatedSnapshotJSON(at: storageURL, mutate: mutate)
    let reloaded = try AgentProjectStore(storageURL: storageURL)
    #expect(reloaded.activeAgents.map(\.name) == ["Lorelei"])
    #expect(reloaded.activeProjects.isEmpty)

    let corruptFiles = try corruptSiblings(of: storageURL)
    #expect(corruptFiles.count == 1)
    #expect(try Data(contentsOf: corruptFiles[0]) == originalBytes)
}
