//
//  CompanionManagerStopTests.swift
//  LoreleiTests
//
//  What a stopped turn may still do between Stop and its turn/completed.
//

import Combine
import Foundation
import Testing
@testable import Lorelei

@MainActor
struct CompanionManagerStopTests {
    /// Holds the 5 s Stop deadline shut, so a slow test host can never
    /// escalate a Stop that the test expects to wind down by itself.
    static let neverEscalateStop: @Sendable () async throws -> Void = {
        try await SleepGate().wait()
    }

    /// codex can write a tool call or an approval request before it handles
    /// the interrupt that Stop sends. Neither may reach the desktop or the
    /// user, and the run still ends as stopped.
    @Test func stoppedTurnRefusesLateToolCallAndApproval() async throws {
        let suiteName = "CompanionManagerStopLateRequests"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let transport = BlockingCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1","items":[],"status":"inProgress"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Working"}}"#
        ])
        let desktop = FakeDesktopActionExecutor()
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { transport },
            computerUseInstallationOverride: .some(nil),
            runStatusIdleReturnDelay: .seconds(60),
            stopEscalationWait: Self.neverEscalateStop,
            desktopActionExecutor: desktop
        )
        let recorder = RunStatusRecorder()
        let statusCancellable = manager.$runStatus.sink { recorder.record($0) }
        defer { statusCancellable.cancel() }

        manager.handleFinalTranscriptForTesting("open TextEdit and press the button")
        for _ in 0..<200 where manager.streamText != "Working" {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.streamText == "Working")

        manager.stopCurrentRun()
        await transport.enqueue(#"{"id":62,"method":"item/tool/call","params":{"threadId":"thread-1","turnId":"turn-1","callId":"call-1","namespace":"lorelei","tool":"desktop_action","arguments":{"elementId":"e1","action":"press"}}}"#)
        await transport.enqueue(#"{"id":61,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"turn-1","itemId":"item-1","command":"rm -rf build","reason":"cleanup"}}"#)
        for _ in 0..<200 where await sentJSON(transport).contains(where: { $0["id"] as? Int == 61 }) == false {
            try await Task.sleep(for: .milliseconds(10))
        }
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"interrupted"}}"#)
        for _ in 0..<200 where manager.canStopCurrentRun {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(desktop.performCalls.isEmpty)
        #expect(!recorder.statuses.contains { status in
            if case .needsApproval = status { return true }
            return false
        })
        #expect(manager.pendingApprovalTitle == nil)
        #expect(!manager.canStopCurrentRun)
        #expect(manager.runStatus == .finished(success: false))
        #expect(manager.latestResultSummary == "Stopped.")

        let sent = await sentJSON(transport)
        #expect(sent.contains { $0["method"] as? String == "turn/interrupt" })
        let toolResponse = try #require(sent.first { $0["id"] as? Int == 62 })
        let toolResult = try #require(toolResponse["result"] as? [String: Any])
        #expect(toolResult["success"] as? Bool == false)
        let approvalResponse = try #require(sent.first { $0["id"] as? Int == 61 })
        #expect((approvalResponse["result"] as? [String: Any])?["decision"] as? String == "cancel")
    }

    /// Pressing Stop again while the stopped turn winds down asks codex to
    /// interrupt again; it never restarts codex (and its computer-use
    /// child) for that. An error answering the repeated interrupt does not
    /// cut the connection either.
    @Test func secondStopResendsTheInterruptWithoutRestartingCodex() async throws {
        let suiteName = "CompanionManagerStopSecondStop"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let transport = BlockingCodexAppServerTransport(lines: Self.runningTurnLines)
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { try await factory.next() },
            computerUseInstallationOverride: .some(nil),
            runStatusIdleReturnDelay: .seconds(60),
            stopEscalationWait: Self.neverEscalateStop
        )

        manager.handleFinalTranscriptForTesting("open TextEdit and press the button")
        for _ in 0..<200 where manager.streamText != "Working" {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.streamText == "Working")

        manager.stopCurrentRun()
        for _ in 0..<200 where await interrupts(transport).count < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.runStatus == .working("Stopping…"))
        #expect(manager.canStopCurrentRun)

        manager.stopCurrentRun()
        for _ in 0..<200 where await interrupts(transport).count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let sentInterrupts = await interrupts(transport)
        #expect(sentInterrupts.count == 2)
        #expect(manager.runStatus == .working("Stopping…"))
        #expect(!(await transport.didTerminate))

        let secondID = try #require(sentInterrupts.last?["id"] as? Int)
        await transport.enqueue(#"{"id":\#(secondID),"error":{"message":"turn is already being interrupted"}}"#)
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"interrupted"}}"#)
        for _ in 0..<200 where manager.canStopCurrentRun {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(!manager.canStopCurrentRun)
        #expect(manager.runStatus == .finished(success: false))
        #expect(manager.latestResultSummary == "Stopped.")
        for interrupt in sentInterrupts {
            let params = try #require(interrupt["params"] as? [String: Any])
            #expect(params["threadId"] as? String == "thread-1")
            #expect(params["turnId"] as? String == "turn-1")
        }
        #expect(!(await transport.didTerminate))
        #expect(await factory.callCount == 1)
    }

    /// Speech after Stop does not cancel the stopped turn (that would cut
    /// the connection at its next line). The new turn shows 'Stopping…'
    /// until the stopped turn ends, then runs on the same codex, and the
    /// stopped flag no longer holds for it: it may ask for approval.
    @Test func speechAfterStopWaitsForTheStoppedTurnOnTheSameConnection() async throws {
        let suiteName = "CompanionManagerStopSpeechAfterStop"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let transport = BlockingCodexAppServerTransport(lines: Self.runningTurnLines)
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { try await factory.next() },
            computerUseInstallationOverride: .some(nil),
            runStatusIdleReturnDelay: .seconds(60),
            stopEscalationWait: Self.neverEscalateStop
        )
        let recorder = RunStatusRecorder()
        let statusCancellable = manager.$runStatus.sink { recorder.record($0) }
        defer { statusCancellable.cancel() }

        manager.handleFinalTranscriptForTesting("open TextEdit and press the button")
        for _ in 0..<200 where manager.streamText != "Working" {
            try await Task.sleep(for: .milliseconds(10))
        }
        manager.stopCurrentRun()
        for _ in 0..<200 where await interrupts(transport).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        manager.handleFinalTranscriptForTesting("open Safari instead")
        for _ in 0..<200 where manager.runStatus != .working("Stopping…") {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.runStatus == .working("Stopping…"))
        // The stopped turn keeps reading: a late line before its
        // turn/completed must neither cut the connection nor show up.
        await transport.enqueue(#"{"method":"item/agentMessage/delta","params":{"delta":" late"}}"#)
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"interrupted"}}"#)
        for _ in 0..<200 where await turnStarts(transport).count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await turnStarts(transport).count == 2)
        #expect(!(await transport.didTerminate))

        await transport.enqueue(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-2","items":[],"status":"inProgress"}}}"#)
        await transport.enqueue(#"{"id":81,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"turn-2","itemId":"item-2","command":"open -a Safari","reason":"switch"}}"#)
        for _ in 0..<200 where manager.pendingApprovalTitle == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.pendingApprovalTitle != nil)
        manager.acceptPendingApproval()
        await transport.enqueue(#"{"method":"item/agentMessage/delta","params":{"delta":"Opened Safari."}}"#)
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"completed"}}"#)
        for _ in 0..<200 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(manager.runStatus == .finished(success: true))
        #expect(manager.latestResultSummary == "Opened Safari.")
        #expect(await factory.callCount == 1)
        #expect(!(await transport.didTerminate))
        let newTurnStart = try #require(await turnStarts(transport).last)
        let newTurnParams = try #require(newTurnStart["params"] as? [String: Any])
        #expect(newTurnParams["threadId"] as? String == "thread-1")
        #expect(textItems(try #require(newTurnParams["input"] as? [[String: Any]])).contains { $0.contains("open Safari instead") })
        #expect(!manager.conversationLog.contains { $0.text.contains("late") })
        // 'Stopping…' held until the stopped turn ended, then the new turn
        // showed as working on its own.
        let statuses = recorder.statuses
        let lastStopping = try #require(statuses.lastIndex(of: .working("Stopping…")))
        #expect(statuses[lastStopping...].contains(.working("Thinking…")))
    }

    /// codex never ends the stopped turn. After the deadline Lorelei
    /// restarts codex, the run ends as stopped, and the next turn runs on a
    /// fresh codex.
    @Test func stoppedTurnThatNeverEndsIsCutAtTheDeadline() async throws {
        let suiteName = "CompanionManagerStopDeadline"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let transport = BlockingCodexAppServerTransport(lines: Self.runningTurnLines)
        let fresh = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Back."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [transport, fresh])
        let deadline = SleepGate()
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { try await factory.next() },
            computerUseInstallationOverride: .some(nil),
            runStatusIdleReturnDelay: .seconds(60),
            stopEscalationWait: { try await deadline.wait() }
        )

        manager.handleFinalTranscriptForTesting("open TextEdit and press the button")
        for _ in 0..<200 where manager.streamText != "Working" {
            try await Task.sleep(for: .milliseconds(10))
        }
        manager.stopCurrentRun()
        for _ in 0..<200 where await interrupts(transport).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.runStatus == .working("Stopping…"))
        #expect(!(await transport.didTerminate))

        await deadline.release()
        for _ in 0..<200 where manager.canStopCurrentRun {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await transport.didTerminate)
        #expect(!manager.canStopCurrentRun)
        #expect(manager.runStatus == .finished(success: false))
        #expect(manager.latestResultSummary == "Stopped.")

        manager.handleFinalTranscriptForTesting("what now")
        for _ in 0..<200 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(manager.runStatus == .finished(success: true))
        #expect(manager.latestResultSummary == "Back.")
        #expect(await factory.callCount == 2)
    }

    /// The deadline fires late, after the stopped turn already ended while
    /// a new turn waited for it. It must not restart codex under the new
    /// turn, which runs on the same connection.
    @Test func lateStopDeadlineLeavesTheNextTurnAlone() async throws {
        let suiteName = "CompanionManagerStopLateDeadline"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let transport = BlockingCodexAppServerTransport(lines: Self.runningTurnLines)
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let deadline = UncancellableGate()
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { try await factory.next() },
            computerUseInstallationOverride: .some(nil),
            runStatusIdleReturnDelay: .seconds(60),
            stopEscalationWait: { await deadline.wait() }
        )

        manager.handleFinalTranscriptForTesting("open TextEdit and press the button")
        for _ in 0..<200 where manager.streamText != "Working" {
            try await Task.sleep(for: .milliseconds(10))
        }
        manager.stopCurrentRun()
        for _ in 0..<200 where await interrupts(transport).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        manager.handleFinalTranscriptForTesting("open Safari instead")
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"interrupted"}}"#)
        for _ in 0..<200 where manager.hasStoppingTurnForTesting {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!manager.hasStoppingTurnForTesting)
        #expect(await turnStarts(transport).count == 1)
        // The new turn waits for the deadline task to finish; the deadline
        // fires now, after the stopped turn ended.
        await deadline.release()
        for _ in 0..<200 where await turnStarts(transport).count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        await transport.enqueue(#"{"method":"item/agentMessage/delta","params":{"delta":"Opened Safari."}}"#)
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"completed"}}"#)
        for _ in 0..<200 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(manager.runStatus == .finished(success: true))
        #expect(manager.latestResultSummary == "Opened Safari.")
        #expect(!(await transport.didTerminate))
        #expect(await factory.callCount == 1)
    }

    /// Stop while a new turn waits for the stopped one: the waiting turn
    /// never runs, codex is asked to interrupt again and not restarted, and
    /// the run ends as stopped once the stopped turn ends.
    @Test func stopOfATurnWaitingForTheStoppedOneNeverRunsIt() async throws {
        let suiteName = "CompanionManagerStopWaitingTurn"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let transport = BlockingCodexAppServerTransport(lines: Self.runningTurnLines)
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { try await factory.next() },
            computerUseInstallationOverride: .some(nil),
            runStatusIdleReturnDelay: .seconds(60),
            stopEscalationWait: Self.neverEscalateStop
        )

        manager.handleFinalTranscriptForTesting("open TextEdit and press the button")
        for _ in 0..<200 where manager.streamText != "Working" {
            try await Task.sleep(for: .milliseconds(10))
        }
        manager.stopCurrentRun()
        manager.handleFinalTranscriptForTesting("open Safari instead")
        manager.stopCurrentRun()
        for _ in 0..<200 where await interrupts(transport).count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await interrupts(transport).count == 2)
        #expect(manager.runStatus == .working("Stopping…"))

        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"interrupted"}}"#)
        for _ in 0..<200 where manager.canStopCurrentRun {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(!manager.canStopCurrentRun)
        #expect(manager.runStatus == .finished(success: false))
        #expect(manager.latestResultSummary == "Stopped.")
        #expect(await turnStarts(transport).count == 1)
        #expect(!(await transport.didTerminate))
        #expect(await factory.callCount == 1)
    }

    /// The user speaks and presses Stop right away: the steer's task has
    /// not sent anything yet. The words must not go to the stopped turn
    /// (which will not act on them); they start a new turn once it ends.
    @Test func steerRacingStopStartsANewTurnInstead() async throws {
        let suiteName = "CompanionManagerStopSteerRace"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let transport = BlockingCodexAppServerTransport(lines: Self.runningTurnLines)
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { try await factory.next() },
            computerUseInstallationOverride: .some(nil),
            runStatusIdleReturnDelay: .seconds(60),
            stopEscalationWait: Self.neverEscalateStop
        )

        manager.handleFinalTranscriptForTesting("open TextEdit and press the button")
        for _ in 0..<200 where manager.streamText != "Working" {
            try await Task.sleep(for: .milliseconds(10))
        }
        manager.handleFinalTranscriptForTesting("and Chrome too")
        manager.stopCurrentRun()
        for _ in 0..<200 where await interrupts(transport).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"interrupted"}}"#)
        for _ in 0..<200 where await turnStarts(transport).count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        await transport.enqueue(#"{"method":"item/agentMessage/delta","params":{"delta":"Opened Chrome."}}"#)
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"completed"}}"#)
        for _ in 0..<200 where manager.runStatus != .finished(success: true) {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(!(await sentJSON(transport)).contains { $0["method"] as? String == "turn/steer" })
        let newTurnStart = try #require(await turnStarts(transport).last)
        let newTurnParams = try #require(newTurnStart["params"] as? [String: Any])
        #expect(textItems(try #require(newTurnParams["input"] as? [[String: Any]])).contains { $0.contains("and Chrome too") })
        #expect(manager.runStatus == .finished(success: true))
        #expect(manager.conversationLog.map(\.text).contains("and Chrome too"))
        #expect(!manager.conversationLog.contains { $0.text.hasPrefix("↪") })
        #expect(await factory.callCount == 1)
    }

    private static let runningTurnLines = [
        #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
        #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
        #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1","items":[],"status":"inProgress"}}}"#,
        #"{"method":"item/agentMessage/delta","params":{"delta":"Working"}}"#
    ]

    private func interrupts(_ transport: BlockingCodexAppServerTransport) async -> [[String: Any]] {
        await sentJSON(transport).filter { $0["method"] as? String == "turn/interrupt" }
    }

    private func turnStarts(_ transport: BlockingCodexAppServerTransport) async -> [[String: Any]] {
        await sentJSON(transport).filter { $0["method"] as? String == "turn/start" }
    }

    private func sentJSON(_ transport: BlockingCodexAppServerTransport) async -> [[String: Any]] {
        await transport.sentLines.compactMap { line in
            try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        }
    }
}
