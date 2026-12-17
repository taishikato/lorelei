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

    private func sentJSON(_ transport: BlockingCodexAppServerTransport) async -> [[String: Any]] {
        await transport.sentLines.compactMap { line in
            try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        }
    }
}
