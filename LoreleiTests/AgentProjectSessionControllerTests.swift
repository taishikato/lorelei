//
//  AgentProjectSessionControllerTests.swift
//  LoreleiTests
//
//  Isolated tests for AgentProjectSessionController capture, thread targets, and first-thread persistence.
//

import Foundation
import Testing
@testable import Lorelei

@MainActor
struct AgentProjectSessionControllerTests {
    @Test func generalCWDUsesInjectedFallback() throws {
        let store = try AgentProjectStore(storageURL: makeTemporaryDirectory().appending(path: "agents.json"))
        let fallbackCWD = "/injected/general/cwd/\(UUID().uuidString)"
        let controller = AgentProjectSessionController(
            store: store,
            generalWorkingDirectory: { fallbackCWD }
        )

        let capture = try controller.captureSelectedSession()
        #expect(capture.project == nil)
        #expect(capture.session.projectID == nil)

        let target = try controller.threadTarget(for: capture)
        #expect(target.cwd == fallbackCWD)
        #expect(target.threadID == nil)
        #expect(target.developerInstructions == nil)
    }

    @Test func projectCWDUsesProjectDirectory() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        _ = try #require(try store.select(agentID: store.selectedAgentID, projectID: project.id))
        let controller = AgentProjectSessionController(
            store: store,
            generalWorkingDirectory: { "/injected/general/cwd" }
        )

        let capture = try controller.captureSelectedSession()
        #expect(capture.project?.id == project.id)

        let target = try controller.threadTarget(for: capture)
        #expect(target.cwd == project.directoryPath)
        #expect(target.cwd != "/injected/general/cwd")
    }

    @Test func missingProjectPathIsRejected() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        _ = try #require(try store.select(agentID: store.selectedAgentID, projectID: project.id))
        let controller = AgentProjectSessionController(
            store: store,
            generalWorkingDirectory: { "/injected/general/cwd" }
        )
        let capture = try controller.captureSelectedSession()

        try FileManager.default.removeItem(at: projectDirectory)

        #expect(throws: AgentProjectSessionController.Error.projectDirectoryUnavailable(path: project.directoryPath)) {
            try controller.threadTarget(for: capture)
        }
    }

    @Test func regularFileProjectPathIsRejected() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        _ = try #require(try store.select(agentID: store.selectedAgentID, projectID: project.id))
        let controller = AgentProjectSessionController(
            store: store,
            generalWorkingDirectory: { "/injected/general/cwd" }
        )
        let capture = try controller.captureSelectedSession()

        try FileManager.default.removeItem(at: projectDirectory)
        try Data("not a directory".utf8).write(to: projectDirectory)

        #expect(throws: AgentProjectSessionController.Error.projectDirectoryUnavailable(path: project.directoryPath)) {
            try controller.threadTarget(for: capture)
        }
    }

    @Test func repeatedTargetIsStableWithStoredThreadIDAndOmitsDeveloperInstructions() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let agent = try store.createAgent(name: "Marketing Bot", title: "Marketing", instructions: "Own market research.")
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        let session = try #require(try store.select(agentID: agent.id, projectID: project.id))
        try store.setThreadID("thread-42", for: session.id)
        let controller = AgentProjectSessionController(
            store: store,
            generalWorkingDirectory: { "/injected/general/cwd" }
        )

        let capture = try controller.captureSelectedSession()
        let first = try controller.threadTarget(for: capture)
        let second = try controller.threadTarget(for: capture)

        #expect(first == second)
        #expect(first.threadID == "thread-42")
        #expect(first.cwd == project.directoryPath)
        #expect(first.developerInstructions == nil)
        #expect(second.developerInstructions == nil)
    }

    @Test func firstReturnedThreadIDPersistsToCapturedSessionAfterSelectionSwitchAndNeverOverwritesExistingID() throws {
        let root = try makeTemporaryDirectory()
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let store = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let agent = try store.createAgent(name: "Marketing Bot", title: "Marketing", instructions: "Own market research.")
        let project = try store.addProject(name: "Lorelei", directoryURL: projectDirectory)
        let capturedSession = try #require(try store.select(agentID: agent.id, projectID: project.id))
        #expect(capturedSession.threadID == nil)
        let controller = AgentProjectSessionController(
            store: store,
            generalWorkingDirectory: { "/injected/general/cwd" }
        )
        let capture = try controller.captureSelectedSession()
        #expect(capture.session.id == capturedSession.id)

        let switchedSession = try #require(try store.select(agentID: agent.id, projectID: nil))
        #expect(switchedSession.id != capturedSession.id)
        #expect(store.selectedSession?.id == switchedSession.id)

        #expect(try controller.saveStartedThreadID("thread-first", replacing: nil, for: capture))

        let persisted = try #require(store.snapshot.sessions.first { $0.id == capturedSession.id })
        #expect(persisted.threadID == "thread-first")
        #expect(persisted.agentID == capturedSession.agentID)
        #expect(persisted.projectID == capturedSession.projectID)
        #expect(store.selectedSession?.id == switchedSession.id)
        #expect(store.selectedSession?.threadID != "thread-first")

        #expect(try !controller.saveStartedThreadID("thread-second", replacing: nil, for: capture))

        let afterOverwriteAttempt = try #require(store.snapshot.sessions.first { $0.id == capturedSession.id })
        #expect(afterOverwriteAttempt.threadID == "thread-first")
        #expect(store.snapshot.sessions.first { $0.id == switchedSession.id }?.threadID != "thread-second")
    }

    @Test func freshThreadForRejectedStoredThreadGetsInstructionsAndReplacesOnlyTheStaleID() throws {
        let store = AgentProjectStore.makeTransientInMemory()
        let agent = try store.createAgent(name: "Marketing Bot", title: "", instructions: "Own market research.")
        let session = try #require(try store.select(agentID: agent.id, projectID: nil))
        try store.setThreadID("thread-stale", for: session.id)
        let controller = AgentProjectSessionController(
            store: store,
            generalWorkingDirectory: { "/injected/general/cwd" }
        )
        let capture = try controller.captureSelectedSession()
        #expect(try controller.threadTarget(for: capture).threadID == "thread-stale")

        let fresh = controller.captureForFreshThread(replacing: capture)
        let freshTarget = try controller.threadTarget(for: fresh)
        #expect(freshTarget.threadID == nil)
        #expect(freshTarget.developerInstructions == "Own market research.")
        // Nothing is dropped from the store until the fresh thread starts.
        #expect(store.selectedSession?.threadID == "thread-stale")

        #expect(try controller.saveStartedThreadID("thread-fresh", replacing: "thread-stale", for: capture))
        #expect(store.selectedSession?.threadID == "thread-fresh")

        // A replacement for a thread that is no longer the stored one is ignored.
        #expect(try !controller.saveStartedThreadID("thread-other", replacing: "thread-stale", for: capture))
        #expect(store.selectedSession?.threadID == "thread-fresh")

        // The same turn's retry replaces the thread that turn itself saved.
        #expect(try controller.saveStartedThreadID("thread-retried", replacing: "thread-fresh", for: capture))
        #expect(store.selectedSession?.threadID == "thread-retried")
    }

    @Test func whitespaceOnlyAgentInstructionsBecomeNilForNewThread() throws {
        let store = try AgentProjectStore(storageURL: makeTemporaryDirectory().appending(path: "agents.json"))
        let agent = try store.createAgent(name: "Blank Bot", title: "Blank", instructions: " \n\t ")
        _ = try #require(try store.select(agentID: agent.id, projectID: nil))
        let controller = AgentProjectSessionController(
            store: store,
            generalWorkingDirectory: { "/injected/general/cwd" }
        )

        let capture = try controller.captureSelectedSession()
        #expect(capture.session.threadID == nil)
        #expect(!capture.agent.instructions.isEmpty)

        let target = try controller.threadTarget(for: capture)
        #expect(target.developerInstructions == nil)
        #expect(target.threadID == nil)
    }
}
