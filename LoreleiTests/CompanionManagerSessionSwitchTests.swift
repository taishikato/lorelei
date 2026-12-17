//
//  CompanionManagerSessionSwitchTests.swift
//  LoreleiTests
//
//  Races between session selection, conversation restore, and turns.
//

import Combine
import Foundation
import Testing
@testable import Lorelei

@MainActor
struct CompanionManagerSessionSwitchTests {
    private static let restoredHistoryResult =
        #"{"thread":{"id":"thread-old","turns":[{"id":"turn-1","status":"completed","items":[{"id":"item-1","type":"userMessage","content":[{"type":"text","text":"open TextEdit"}]},{"id":"item-2","type":"agentMessage","text":"Opened TextEdit."}]}]}}"#
    private static let restoredHistoryLine = #"{"id":2,"result":"# + restoredHistoryResult + "}"

    /// The user speaks while the selected session's conversation is still
    /// being restored. The turn waits for the restore, its progress is not
    /// dropped as stale, the restore does not erase the user's entry, and the
    /// turn can be steered.
    @Test(arguments: [false, true])
    func turnSpokenDuringRestoreKeepsItsEntryProgressAndSteering(viaStartupRestore: Bool) async throws {
        let suiteName = "CompanionManagerSessionSwitchRestoreRace-\(viaStartupRestore)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        try agentStore.setThreadID("thread-old", for: try #require(agentStore.selectedSession).id)
        let transport = BlockingCodexAppServerTransport(lines: [])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { transport },
            runStatusIdleReturnDelay: .seconds(60)
        )

        if viaStartupRestore {
            manager.restoreSelectedConversation()
        } else {
            manager.selectSession(agentID: agentStore.selectedAgentID, projectID: nil)
        }
        manager.handleFinalTranscriptForTesting("what did you just do")
        #expect(manager.conversationLog.map(\.text) == ["what did you just do"])
        for _ in 0..<200 where manager.runStatus != .working("Thinking…") {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Waiting for the restore already shows the run as working.
        #expect(manager.runStatus == .working("Thinking…"))

        await transport.enqueue(#"{"id":1,"result":{"userAgent":"codex-test"}}"#)
        await transport.enqueue(Self.restoredHistoryLine)
        await transport.enqueue(#"{"id":3,"result":{"thread":{"id":"thread-old"}}}"#)
        await transport.enqueue(#"{"method":"turn/started","params":{"threadId":"thread-old","turn":{"id":"turn-2","items":[],"status":"inProgress"}}}"#)
        await transport.enqueue(#"{"method":"item/agentMessage/delta","params":{"delta":"I opened TextEdit."}}"#)
        for _ in 0..<200 where manager.streamText != "I opened TextEdit." {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.streamText == "I opened TextEdit.")

        manager.handleFinalTranscriptForTesting("and Chrome too")
        for _ in 0..<200 where await sentMethods(transport).contains("turn/steer") == false {
            try await Task.sleep(for: .milliseconds(10))
        }
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"completed"}}"#)
        for _ in 0..<200 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(await sentMethods(transport) == [
            "initialize", "initialized", "thread/read", "thread/resume", "turn/start", "turn/steer"
        ])
        #expect(manager.runStatus == .finished(success: true))
        #expect(manager.conversationLog.map(\.role) == [.user, .assistant, .user, .assistant, .user])
        #expect(manager.conversationLog.map(\.text) == [
            "open TextEdit",
            "Opened TextEdit.",
            "what did you just do",
            "I opened TextEdit.",
            "↪ and Chrome too"
        ])
    }

    /// After a session switch, a late approval request from the old session's
    /// turn must not surface in the new session - even once a new turn there
    /// has taken over the manager's turn state - and must be declined.
    @Test func lateApprovalFromOldTurnAfterSwitchIsDeclinedAndNeverSurfaces() async throws {
        let suiteName = "CompanionManagerSessionSwitchLateApproval"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        let secondAgent = try agentStore.createAgent(name: "Second", title: "", instructions: "")
        let oldTransport = BlockingCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-a"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-a","turn":{"id":"turn-a","items":[],"status":"inProgress"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Working"}}"#
        ])
        let newTransport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-b"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-b","turn":{"id":"turn-b","items":[],"status":"inProgress"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"It is noon."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [oldTransport, newTransport])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { try await factory.next() },
            runStatusIdleReturnDelay: .seconds(60)
        )
        let recorder = RunStatusRecorder()
        let statusCancellable = manager.$runStatus.sink { recorder.record($0) }
        defer { statusCancellable.cancel() }

        manager.handleFinalTranscriptForTesting("what did you change yesterday")
        for _ in 0..<200 where manager.streamText != "Working" {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.streamText == "Working")

        manager.selectSession(agentID: secondAgent.id, projectID: nil)
        manager.handleFinalTranscriptForTesting("what time is it")
        for _ in 0..<200 where await sentMethods(oldTransport).contains("turn/interrupt") == false {
            try await Task.sleep(for: .milliseconds(10))
        }

        await oldTransport.enqueue(#"{"id":71,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-a","turnId":"turn-a","itemId":"item-9","command":"rm -rf build","reason":"cleanup"}}"#)
        for _ in 0..<300 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(manager.runStatus == .finished(success: true))
        #expect(!recorder.statuses.contains { status in
            if case .needsApproval = status { return true }
            return false
        })
        #expect(manager.pendingApprovalTitle == nil)
        let oldSent = try await oldTransport.sentLines.map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let approvalResponse = try #require(oldSent.first { $0["id"] as? Int == 71 })
        #expect((approvalResponse["result"] as? [String: Any])?["decision"] as? String == "cancel")
        #expect(manager.conversationLog.map(\.text) == ["what time is it", "It is noon."])
        #expect(agentStore.selectedSession?.agentID == secondAgent.id)
        #expect(agentStore.selectedSession?.threadID == "thread-b")
    }

    /// A codex that accepts the conversation read but never answers must not
    /// hold every later turn hostage: Stop ends the waiting turn and frees
    /// the connection, and the next turn runs. The read failed only because
    /// Stop cut its connection, so the session is not reported as broken,
    /// and the next turn reads the history again before it runs.
    @Test func stopReleasesATurnWaitingOnASilentRestore() async throws {
        let suiteName = "CompanionManagerSessionSwitchSilentRestore"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        try agentStore.setThreadID("thread-old", for: try #require(agentStore.selectedSession).id)
        let silentTransport = HangingAfterLinesCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#
        ])
        let freshTransport = RespondingCodexAppServerTransport(
            threadReadResult: Self.restoredHistoryResult,
            replyText: "Back."
        )
        let factory = AppServerTransportFactoryRecorder(transports: [silentTransport, freshTransport])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { try await factory.next() },
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.restoreSelectedConversation()
        manager.handleFinalTranscriptForTesting("what did you do")
        for _ in 0..<200 where !(((try? await silentTransport.sentJSONMessages()) ?? []).contains { $0["method"] as? String == "thread/read" }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.canStopCurrentRun)

        manager.stopCurrentRun()
        for _ in 0..<200 where manager.canStopCurrentRun || manager.isSelectionLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!manager.canStopCurrentRun)
        #expect(manager.runStatus == .finished(success: false))
        #expect(await silentTransport.didTerminate)
        #expect(!manager.isSelectionLoading)
        #expect(manager.selectionError == nil)

        manager.handleFinalTranscriptForTesting("what now")
        for _ in 0..<200 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.runStatus == .finished(success: true))
        #expect(manager.selectionError == nil)
        #expect(await freshTransport.sentMethods == [
            "initialize", "initialized", "thread/read", "thread/resume", "turn/start"
        ])
        let texts = manager.conversationLog.map(\.text)
        #expect(Array(texts.prefix(3)) == ["open TextEdit", "Opened TextEdit.", "what did you do"])
        #expect(Array(texts.suffix(2)) == ["what now", "Back."])
    }

    /// Stop while the restore's codex is still starting (it never answers
    /// initialize) cuts the handshake, not a broken session: no error, and
    /// the next turn reads the history again before it runs.
    @Test func stopDuringTheRestoreHandshakeDoesNotReportTheSessionBroken() async throws {
        let suiteName = "CompanionManagerSessionSwitchStopDuringHandshake"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        try agentStore.setThreadID("thread-old", for: try #require(agentStore.selectedSession).id)
        let silentTransport = HangingAfterLinesCodexAppServerTransport(lines: [])
        let freshTransport = RespondingCodexAppServerTransport(
            threadReadResult: Self.restoredHistoryResult,
            replyText: "Back."
        )
        let factory = AppServerTransportFactoryRecorder(transports: [silentTransport, freshTransport])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { try await factory.next() },
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.restoreSelectedConversation()
        manager.handleFinalTranscriptForTesting("what did you do")
        for _ in 0..<200 where !(((try? await silentTransport.sentJSONMessages()) ?? []).contains { $0["method"] as? String == "initialize" }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.canStopCurrentRun)

        manager.stopCurrentRun()
        for _ in 0..<200 where manager.canStopCurrentRun || manager.isSelectionLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!manager.canStopCurrentRun)
        #expect(await silentTransport.didTerminate)
        #expect(!manager.isSelectionLoading)
        #expect(manager.selectionError == nil)

        manager.handleFinalTranscriptForTesting("what now")
        for _ in 0..<200 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.runStatus == .finished(success: true))
        #expect(manager.selectionError == nil)
        #expect(await freshTransport.sentMethods == [
            "initialize", "initialized", "thread/read", "thread/resume", "turn/start"
        ])
        let texts = manager.conversationLog.map(\.text)
        #expect(Array(texts.prefix(3)) == ["open TextEdit", "Opened TextEdit.", "what did you do"])
        #expect(Array(texts.suffix(2)) == ["what now", "Back."])
    }

    /// Only codex saying the thread does not exist means the stored thread
    /// is gone. Any other error answering thread/resume (a thread still
    /// closing, an internal error, one without a code) fails this turn but
    /// keeps the stored thread, and the next turn resumes it again.
    @Test(arguments: [
        #"{"code":-32600,"message":"thread thread-kept is closing; retry thread/resume after the thread is closed"}"#,
        #"{"code":-32603,"message":"failed to load rollout: resource busy"}"#,
        #"{"message":"failed to load rollout: resource busy"}"#
    ])
    func transientResumeErrorKeepsTheStoredThread(error: String) async throws {
        let suiteName = "CompanionManagerSessionSwitchTransientResume-\(error.count)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        let sessionID = try #require(agentStore.selectedSession).id
        try agentStore.setThreadID("thread-kept", for: sessionID)
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"error":"# + error + "}",
            #"{"id":3,"result":{"thread":{"id":"thread-kept"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"We talked about TextEdit."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { transport },
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.handleFinalTranscriptForTesting("what did we talk about")
        for _ in 0..<200 where manager.runStatus != .finished(success: false) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.runStatus == .finished(success: false))
        #expect(agentStore.selectedSession?.threadID == "thread-kept")

        manager.handleFinalTranscriptForTesting("try again")
        for _ in 0..<200 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(manager.runStatus == .finished(success: true))
        #expect(await transport.sentMethods == [
            "initialize", "initialized", "thread/resume", "thread/resume", "turn/start"
        ])
        let resumedThreadIDs = try await transport.sentJSONMessages()
            .filter { $0["method"] as? String == "thread/resume" }
            .map { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(resumedThreadIDs == ["thread-kept", "thread-kept"])
        #expect(!manager.conversationLog.map(\.text).contains(CompanionManager.unresumableConversationNotice))
        #expect(agentStore.selectedSession?.id == sessionID)
        #expect(agentStore.selectedSession?.threadID == "thread-kept")
    }

    /// The user speaks while a turn runs and switches session before the
    /// steer's task gets to run. The words belonged to the old session:
    /// they must neither steer its abandoned turn nor start a turn in the
    /// session the user switched to.
    @Test func steerSpokenRightBeforeASwitchStaysWithTheOldSession() async throws {
        let suiteName = "CompanionManagerSessionSwitchSteerRace"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        let secondAgent = try agentStore.createAgent(name: "Second", title: "", instructions: "")
        let transport = BlockingCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-a"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-a","turn":{"id":"turn-a","items":[],"status":"inProgress"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Working"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { try await factory.next() },
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.handleFinalTranscriptForTesting("open the report in project A")
        for _ in 0..<200 where manager.streamText != "Working" {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.streamText == "Working")

        manager.handleFinalTranscriptForTesting("and delete the draft")
        manager.selectSession(agentID: secondAgent.id, projectID: nil)
        for _ in 0..<200 where await sentMethods(transport).contains("turn/interrupt") == false {
            try await Task.sleep(for: .milliseconds(10))
        }
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"interrupted"}}"#)
        for _ in 0..<200 where manager.canStopCurrentRun || manager.isSelectionLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Give a misrouted steer every chance to show up.
        try await Task.sleep(for: .milliseconds(300))

        let methods = await sentMethods(transport)
        #expect(!methods.contains("turn/steer"))
        #expect(methods.filter { $0 == "thread/start" }.count == 1)
        #expect(methods.filter { $0 == "turn/start" }.count == 1)
        #expect(manager.conversationLog.isEmpty)
        #expect(agentStore.selectedSession?.agentID == secondAgent.id)
    }

    /// A stored thread that thread/resume rejects must not fail every turn
    /// until the user presses New Session: the turn starts a fresh thread
    /// once, says so, and the fresh thread replaces the stored one.
    @Test func rejectedStoredThreadStartsAFreshThreadOnceAndSaysSo() async throws {
        let suiteName = "CompanionManagerSessionSwitchRejectedThread"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        let sessionID = try #require(agentStore.selectedSession).id
        try agentStore.setThreadID("thread-gone", for: sessionID)
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"error":{"code":-32600,"message":"no rollout found for thread id thread-gone"}}"#,
            #"{"id":3,"result":{"thread":{"id":"thread-fresh"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Hello again."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { transport },
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.handleFinalTranscriptForTesting("what did we talk about")
        for _ in 0..<200 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }
        for _ in 0..<200 where agentStore.selectedSession?.threadID != "thread-fresh" {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(manager.runStatus == .finished(success: true))
        #expect(await transport.sentMethods == [
            "initialize", "initialized", "thread/resume", "thread/start", "turn/start"
        ])
        #expect(manager.conversationLog.map(\.text) == [
            "what did we talk about",
            CompanionManager.unresumableConversationNotice,
            "Hello again."
        ])
        #expect(agentStore.selectedSession?.id == sessionID)
        #expect(agentStore.selectedSession?.threadID == "thread-fresh")
    }

    /// The first connection starts a fresh thread and dies before the turn
    /// runs; the dead-session retry starts another thread on a new
    /// connection. The session must end up with the thread the turn ran
    /// on, both for a session that had no thread and for one whose stored
    /// thread could not be resumed.
    @Test(arguments: [false, true])
    func freshThreadRetriedOnANewConnectionIsTheOneSaved(storedThreadWasRejected: Bool) async throws {
        let suiteName = "CompanionManagerSessionSwitchRetriedFreshThread-\(storedThreadWasRejected)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        let sessionID = try #require(agentStore.selectedSession).id
        var deadLines = [#"{"id":1,"result":{"userAgent":"codex-test"}}"#]
        if storedThreadWasRejected {
            try agentStore.setThreadID("thread-gone", for: sessionID)
            deadLines.append(#"{"id":2,"error":{"code":-32600,"message":"no rollout found for thread id thread-gone"}}"#)
            deadLines.append(#"{"id":3,"result":{"thread":{"id":"thread-lost"}}}"#)
        } else {
            deadLines.append(#"{"id":2,"result":{"thread":{"id":"thread-lost"}}}"#)
        }
        // The connection closes right after the thread starts.
        let dying = FakeCodexAppServerTransport(lines: deadLines)
        let fresh = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-kept"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Hello."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [dying, fresh])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { try await factory.next() },
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.handleFinalTranscriptForTesting("what can you do")
        for _ in 0..<200 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(manager.runStatus == .finished(success: true))
        #expect(await fresh.sentMethods == ["initialize", "initialized", "thread/start", "turn/start"])
        #expect(agentStore.selectedSession?.id == sessionID)
        #expect(agentStore.selectedSession?.threadID == "thread-kept")
    }

    /// New Session while the old session's history is still being read:
    /// the loading state ends with the selection change, and the late
    /// history never reaches the new session.
    @Test func newSessionDuringRestoreEndsLoadingAndDropsTheLateHistory() async throws {
        let suiteName = "CompanionManagerSessionSwitchNewSessionDuringRestore"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        try agentStore.setThreadID("thread-old", for: try #require(agentStore.selectedSession).id)
        let transport = RespondingCodexAppServerTransport(
            threadReadResult: Self.restoredHistoryResult,
            replyText: "Hi.",
            holdsReads: true
        )
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { transport },
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.restoreSelectedConversation()
        for _ in 0..<200 where await !transport.sentMethods.contains("thread/read") {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.isSelectionLoading)

        manager.startNewChatSession()
        for _ in 0..<100 where manager.isSelectionLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!manager.isSelectionLoading)

        await transport.releaseReads()
        manager.handleFinalTranscriptForTesting("hello")
        for _ in 0..<200 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(manager.runStatus == .finished(success: true))
        #expect(!manager.isSelectionLoading)
        #expect(manager.conversationLog.map(\.text) == ["hello", "Hi."])
        #expect(await transport.sentMethods == ["initialize", "initialized", "thread/read", "thread/start", "turn/start"])
        #expect(agentStore.selectedSession?.threadID == "thread-new")
    }

    /// A second restore request while one is reading must neither read and
    /// prepend the history again nor leave a turn spoken meanwhile running
    /// before the restore.
    @Test func repeatedRestoreRequestReadsTheHistoryOnce() async throws {
        let suiteName = "CompanionManagerSessionSwitchRepeatedRestore"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        try agentStore.setThreadID("thread-old", for: try #require(agentStore.selectedSession).id)
        let transport = RespondingCodexAppServerTransport(
            threadReadResult: Self.restoredHistoryResult,
            replyText: "I opened TextEdit.",
            holdsReads: true
        )
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { transport },
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.restoreSelectedConversation()
        for _ in 0..<200 where await !transport.sentMethods.contains("thread/read") {
            try await Task.sleep(for: .milliseconds(10))
        }
        manager.handleFinalTranscriptForTesting("what did you do")
        manager.restoreSelectedConversation()
        await transport.releaseReads()
        for _ in 0..<200 where manager.runStatus != .finished(success: true) || manager.isSelectionLoading {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(manager.runStatus == .finished(success: true))
        #expect(!manager.isSelectionLoading)
        #expect(await transport.sentMethods == [
            "initialize", "initialized", "thread/read", "thread/resume", "turn/start"
        ])
        #expect(manager.conversationLog.map(\.text) == [
            "open TextEdit",
            "Opened TextEdit.",
            "what did you do",
            "I opened TextEdit."
        ])
    }

    /// A restored turn that Lorelei wrapped in desktop-action instructions
    /// shows the user's own words, and editing it sends them wrapped once.
    @Test func restoredWrappedTurnShowsUserWordsAndEditWrapsOnce() async throws {
        let suiteName = "CompanionManagerSessionSwitchRestoredWords"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        try agentStore.setThreadID("thread-old", for: try #require(agentStore.selectedSession).id)
        let wrapped = CodexPromptBuilder.desktopActionPrompt(for: "open TextEdit", computerUseAvailable: false)
        let content = try #require(String(
            data: JSONSerialization.data(withJSONObject: wrapped.textItems.map { ["type": "text", "text": $0] }),
            encoding: .utf8
        ))
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-old","turns":[{"id":"turn-1","status":"completed","items":[{"id":"item-1","type":"userMessage","content":"# + content + #"},{"id":"item-2","type":"agentMessage","text":"Opened TextEdit."}]},{"id":"turn-2","status":"interrupted","items":[{"id":"item-3","type":"userMessage","content":[{"type":"text","text":"then Chrome"}]}]}]}}}"#,
            #"{"id":3,"result":{"thread":{"id":"thread-old"}}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { transport },
            computerUseInstallationOverride: .some(nil),
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.restoreSelectedConversation()
        for _ in 0..<200 where manager.conversationLog.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.conversationLog.map(\.text) == [
            "open TextEdit",
            "Opened TextEdit.",
            "then Chrome",
            CodexAppServerProtocol.interruptedTurnMarker
        ])

        manager.resubmitEditedUserEntry("open TextEdit again")
        for _ in 0..<200 where await transport.sentMethods.contains("turn/start") == false {
            try await Task.sleep(for: .milliseconds(10))
        }
        let sent = try await transport.sentJSONMessages()
        let turnStart = try #require(sent.first { $0["method"] as? String == "turn/start" })
        let input = try #require((turnStart["params"] as? [String: Any])?["input"] as? [[String: Any]])
        #expect(textItems(input) == CodexPromptBuilder.desktopActionPrompt(
            for: "open TextEdit again",
            computerUseAvailable: false
        ).textItems)
    }

    private func sentMethods(_ transport: BlockingCodexAppServerTransport) async -> [String] {
        await transport.sentLines.compactMap { line in
            guard let root = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                return nil
            }
            return root["method"] as? String
        }
    }
}
