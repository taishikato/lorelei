//
//  AppServerExecutorTests.swift
//  LoreleiTests
//

import Testing
import AppKit
import Combine
import CoreAudio
import Foundation
import CoreGraphics
import ServiceManagement
@testable import Lorelei

@MainActor
struct AppServerExecutorTests {

    @Test func appServerExecutorDefaultTurnTimeoutIsFiveMinutes() async throws {
        let executor = CodexAppServerExecutor(
            makeTransport: { FakeCodexAppServerTransport(lines: []) },
            acceptsToolPrompts: true
        )

        #expect(executor.defaultedTurnTimeoutSecondsForTesting == 300)
    }

    @Test func appServerExecutorTurnTimeoutOverrideArmsInjectedSleep() async throws {
        let armed = ArmedTimeoutSecondsBox()
        let hangGate = SleepGate()
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            turnTimeoutSeconds: 10,
            timeoutSleep: { seconds in
                await armed.recordFirst(seconds)
                try await hangGate.wait()
            },
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let result = await executor.runTurn(
            prompt: "hello",
            cwd: "/Users/example",
            turnTimeoutOverrideSeconds: 42
        )

        #expect(result.status == .succeeded)
        #expect(await armed.value == 42)
    }

    @Test func appServerExecutorNilTurnTimeoutOverrideUsesInstanceTimeout() async throws {
        let armed = ArmedTimeoutSecondsBox()
        let hangGate = SleepGate()
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            turnTimeoutSeconds: 10,
            timeoutSleep: { seconds in
                await armed.recordFirst(seconds)
                try await hangGate.wait()
            },
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let result = await executor.runTurn(
            prompt: "hello",
            cwd: "/Users/example"
        )

        #expect(result.status == .succeeded)
        #expect(await armed.value == 10)
    }

    @Test func appServerExecutorAnswersMcpElicitationApprovalWithZeroID() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"id":0,"method":"mcpServer/elicitation/request","params":{"threadId":"thread-1","turnId":"turn-1","serverName":"example-server","mode":"form","_meta":null,"message":"Allow Codex to use Google Chrome?","requestedSchema":{"type":"object","properties":{}}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Approved and done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: true
        )

        let result = await executor.runDesktopAction(prompt: "inspect Chrome", cwd: "/Users/example")

        #expect(result.status == .succeeded)
        #expect(result.summary == "Approved and done")
        #expect(await transport.sentLines.contains { line in
            line.contains(#""id":0"#)
                && line.contains(#""action":"accept""#)
                && line.contains(#""content":{}"#)
        })
    }

    /// These requests would let the turn act outside its sandbox, so no turn
    /// accepts them, and the turn goes on.
    @Test(arguments: [
        #"{"id":46,"method":"item/permissions/requestApproval","params":{"threadId":"thread-1","turnId":"turn-1","itemId":"item-3","startedAtMs":1779912000000,"cwd":"/Users/example","reason":"Need network access.","permissions":{"network":{"enabled":true},"fileSystem":null}}}"#,
        #"{"id":46,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"turn-1","itemId":"item-3","command":"rm -rf build","reason":"cleanup"}}"#,
        #"{"id":46,"method":"item/fileChange/requestApproval","params":{"threadId":"thread-1","turnId":"turn-1","itemId":"item-3","reason":"Need to edit files."}}"#
    ])
    func appServerExecutorDeclinesRequestsToLeaveTheSandbox(_ request: String) async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            request,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Done without it"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(makeTransport: { transport }, acceptsToolPrompts: true)

        let result = await executor.runDesktopAction(prompt: "open a URL", cwd: "/Users/example")

        #expect(result.status == .succeeded)
        #expect(result.summary == "Done without it")
        let sent = try await transport.sentLines.map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let response = try #require(sent.first { $0["id"] as? Int == 46 }?["result"] as? [String: Any])
        if let permissions = response["permissions"] as? [String: Any] {
            #expect(permissions.isEmpty)
        } else {
            // 'cancel' would also interrupt the turn.
            #expect(response["decision"] as? String == "decline")
        }
    }

    @Test func executorForTurnsWithoutToolsDeclinesToolPrompts() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"id":47,"method":"mcpServer/elicitation/request","params":{"threadId":"thread-1","turnId":"turn-1","serverName":"example-server","mode":"form","_meta":null,"message":"Allow Codex to use Google Chrome?","requestedSchema":{"type":"object","properties":{}}}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(makeTransport: { transport }, acceptsToolPrompts: false)

        _ = await executor.runDesktopAction(prompt: "clean up this text", cwd: "/Users/example")

        #expect(await transport.sentLines.contains { $0.contains(#""id":47"#) && $0.contains(#""action":"decline""#) })
    }

    @Test func appServerExecutorReportsFailedMcpToolCallEvenWhenTurnCompletes() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-1","turnId":"turn-1","item":{"id":"item-1","type":"mcpToolCall","status":"failed","server":"example-server","tool":"get_app_state","result":{"content":[{"type":"text","text":"Example server error"}],"isError":true}}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"I could not read the Google Chrome window."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: true
        )

        let result = await executor.runDesktopAction(prompt: "inspect Chrome", cwd: "/Users/example")

        #expect(result.status == .failed)
        #expect(result.summary == "I could not read the Google Chrome window.")
    }

    @Test func appServerProtocolParsesGeneratedTurnCompletedShape() throws {
        let line = """
        {"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","items":[],"itemsView":"all","status":"failed","error":null,"startedAt":null,"completedAt":null,"durationMs":null}}}
        """

        let event = try CodexAppServerProtocol.parseInboundLine(line)

        #expect(event == .turnCompleted(status: "failed"))
    }

    @Test func appServerProtocolParsesWaitingOnApprovalStatus() throws {
        let line = """
        {"method":"thread/status/changed","params":{"threadId":"thread-1","status":{"type":"active","activeFlags":["waitingOnApproval"]}}}
        """

        let event = try CodexAppServerProtocol.parseInboundLine(line)

        #expect(event == .threadWaitingOnApproval(true))
    }

    @Test func appServerProtocolFailsFastForUnsupportedServerRequests() throws {
        let line = """
        {"id":45,"method":"item/unknown/request","params":{"threadId":"thread-1","turnId":"turn-1"}}
        """

        let event = try CodexAppServerProtocol.parseInboundLine(line)

        #expect(event == .unsupportedServerRequest(requestID: 45, method: "item/unknown/request"))
    }

    @Test func appServerExecutorStartsThreadAndTurn() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let result = await executor.runDesktopAction(prompt: "open TextEdit", cwd: "/Users/example")

        #expect(result.status == .succeeded)
        #expect(result.summary == "Done")
        #expect(await transport.sentMethods == ["initialize", "initialized", "thread/start", "turn/start"])
    }

    @Test func threadStartCarriesResolvedConfigOverrides() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            configOverridesResolver: {
                [
                    "mcp_servers": [
                        "computer-use": ["enabled": true]
                    ]
                ]
            },
            acceptsToolPrompts: false
        )

        _ = await executor.runDesktopAction(
            prompt: "open TextEdit",
            cwd: "/tmp",
            extraInput: [.skill(name: "computer-use", path: "/abs/SKILL.md")]
        )

        let sentMessages = try await transport.sentJSONMessages()
        let threadStart = try #require(sentMessages.first { $0["method"] as? String == "thread/start" })
        let threadParams = try #require(threadStart["params"] as? [String: Any])
        let config = try #require(threadParams["config"] as? [String: Any])
        let servers = try #require(config["mcp_servers"] as? [String: Any])
        let computerUse = try #require(servers["computer-use"] as? [String: Any])
        let turnStart = try #require(sentMessages.first { $0["method"] as? String == "turn/start" })
        let turnParams = try #require(turnStart["params"] as? [String: Any])
        let input = try #require(turnParams["input"] as? [[String: Any]])
        let skill = try #require(input.last)

        #expect(computerUse["enabled"] as? Bool == true)
        #expect(skill["type"] as? String == "skill")
        #expect(skill["name"] as? String == "computer-use")
        #expect(skill["path"] as? String == "/abs/SKILL.md")
    }

    @Test func appServerDesktopActionTurnStartUsesReadOnlySandbox() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let result = await executor.runDesktopAction(prompt: "open TextEdit", cwd: "/Users/example")
        let sentMessages = try await transport.sentJSONMessages()
        let turnStart = try #require(sentMessages.first { $0["method"] as? String == "turn/start" })
        let params = try #require(turnStart["params"] as? [String: Any])
        let sandboxPolicy = try #require(params["sandboxPolicy"] as? [String: Any])

        #expect(result.status == .succeeded)
        #expect(result.summary == "Done")
        #expect(sandboxPolicy["type"] as? String == "readOnly")
    }

    @Test func appServerSessionReusesTransportAcrossTurns() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"First"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Second"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factoryCallCount = AsyncCounter()
        let executor = CodexAppServerExecutor(
            makeTransport: {
                await factoryCallCount.increment()
                return transport
            },
            acceptsToolPrompts: false
        )

        let first = await executor.runDesktopAction(prompt: "first", cwd: "/Users/example")
        let didTerminateAfterFirstTurn = await transport.didTerminate
        let second = await executor.runDesktopAction(prompt: "second", cwd: "/Users/example")

        #expect(first.status == .succeeded)
        #expect(first.summary == "First")
        #expect(second.status == .succeeded)
        #expect(second.summary == "Second")
        #expect(await factoryCallCount.value == 1)
        #expect(!didTerminateAfterFirstTurn)
        let sentMessages = try await transport.sentJSONMessages()
        let turnStarts = sentMessages.filter { $0["method"] as? String == "turn/start" }
        #expect(turnStarts.map { $0["id"] as? Int } == [3, 4])
    }

    @Test func appServerDeveloperInstructionsResolveOnlyForNewSession() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"First"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Second"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let resolverCallCount = LaunchCounter()
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            developerInstructionsResolver: { cwd in
                resolverCallCount.increment()
                return "Remember this workspace: \(cwd)"
            },
            acceptsToolPrompts: false
        )

        _ = await executor.runTurn(prompt: "first", cwd: "/Users/example")
        _ = await executor.runTurn(prompt: "second", cwd: "/Users/example")

        let sentMessages = try await transport.sentJSONMessages()
        let threadStarts = sentMessages.filter { $0["method"] as? String == "thread/start" }
        let threadStart = try #require(threadStarts.first)
        let params = try #require(threadStart["params"] as? [String: Any])
        #expect(threadStarts.count == 1)
        #expect(params["developerInstructions"] as? String == "Remember this workspace: /Users/example")
        #expect(resolverCallCount.value == 1)
    }

    @Test func appServerSessionStartsNewThreadWhenCwdChanges() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"First"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#,
            #"{"id":4,"result":{"thread":{"id":"thread-2"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Second"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let executor = CodexAppServerExecutor(
            makeTransport: { try await factory.next() },
            acceptsToolPrompts: false
        )

        let first = await executor.runDesktopAction(prompt: "first", cwd: "/Users/example/one")
        let didTerminateAfterFirstTurn = await transport.didTerminate
        let second = await executor.runDesktopAction(prompt: "second", cwd: "/Users/example/two")

        #expect(first.status == .succeeded)
        #expect(second.status == .succeeded)
        #expect(await factory.callCount == 1)
        #expect(!didTerminateAfterFirstTurn)
        #expect(!(await transport.didTerminate))
        let sentMessages = try await transport.sentJSONMessages()
        let threadStarts = sentMessages.filter { $0["method"] as? String == "thread/start" }
        #expect(threadStarts.map { $0["id"] as? Int } == [2, 4])
        let firstParams = try #require(threadStarts[0]["params"] as? [String: Any])
        let secondParams = try #require(threadStarts[1]["params"] as? [String: Any])
        #expect(firstParams["cwd"] as? String == "/Users/example/one")
        #expect(secondParams["cwd"] as? String == "/Users/example/two")
    }

    @Test func appServerCanonicalNilTargetStartsThreadAndCallbacksActualID() async throws {
        let startedThreadIDs = StringRecorder()
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-from-server"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let result = await executor.runTurn(
            prompt: CodexTurnPrompt(userText: "open TextEdit"),
            target: CodexAppServerThreadTarget(
                threadID: nil,
                cwd: "/Users/example",
                developerInstructions: nil
            ),
            dynamicTools: [],
            onThreadStarted: { threadID in
                startedThreadIDs.record(threadID)
            }
        ).result

        #expect(result.status == .succeeded)
        #expect(result.summary == "Done")
        #expect(startedThreadIDs.values == ["thread-from-server"])
        #expect(await transport.sentMethods == ["initialize", "initialized", "thread/start", "turn/start"])
        let sentMessages = try await transport.sentJSONMessages()
        let threadStart = try #require(sentMessages.first { $0["method"] as? String == "thread/start" })
        #expect(threadStart["id"] as? Int == 2)
    }

    @Test func appServerStoredThreadTargetResumesThenStartsTurn() async throws {
        let dynamicTool = CodexAppServerDynamicToolSpec(
            name: "foreground_app",
            namespace: "lorelei",
            description: "Bring an app onscreen.",
            inputSchema: .object(["type": .string("object")])
        )
        let startedThreadIDs = StringRecorder()
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-stored"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Resumed"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let result = await executor.runTurn(
            prompt: CodexTurnPrompt(userText: "continue"),
            target: CodexAppServerThreadTarget(
                threadID: "thread-stored",
                cwd: "/Users/example",
                developerInstructions: "Follow app-specific guidance."
            ),
            dynamicTools: [dynamicTool],
            onThreadStarted: { threadID in
                startedThreadIDs.record(threadID)
            }
        ).result

        #expect(result.status == .succeeded)
        #expect(result.summary == "Resumed")
        #expect(startedThreadIDs.values == ["thread-stored"])
        #expect(await transport.sentMethods == ["initialize", "initialized", "thread/resume", "turn/start"])
        let sentMessages = try await transport.sentJSONMessages()
        let resume = try #require(sentMessages.first { $0["method"] as? String == "thread/resume" })
        #expect(resume["id"] as? Int == 2)
        let params = try #require(resume["params"] as? [String: Any])
        #expect(params["threadId"] as? String == "thread-stored")
        #expect(params["cwd"] as? String == "/Users/example")
        #expect(params["developerInstructions"] as? String == "Follow app-specific guidance.")
        #expect(params["dynamicTools"] == nil)
    }

    @Test func appServerLoadConversationReadsUserAndAssistantHistoryInOrder() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1","turns":[{"id":"turn-1","status":"completed","items":[{"id":"item-1","type":"userMessage","content":[{"type":"text","text":"open TextEdit"}]},{"id":"item-2","type":"agentMessage","text":"Opened TextEdit."}]},{"id":"turn-2","status":"completed","items":[{"id":"item-3","type":"userMessage","content":[{"type":"text","text":"then Chrome"}]},{"id":"item-4","type":"agentMessage","text":"Opened Chrome."}]}]}}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let entries = try await executor.loadConversation(
            target: CodexAppServerThreadTarget(
                threadID: "thread-1",
                cwd: "/Users/example",
                developerInstructions: nil
            )
        )

        #expect(entries == [
            CodexPersistedConversationEntry(role: .user, text: "open TextEdit"),
            CodexPersistedConversationEntry(role: .assistant, text: "Opened TextEdit."),
            CodexPersistedConversationEntry(role: .user, text: "then Chrome"),
            CodexPersistedConversationEntry(role: .assistant, text: "Opened Chrome.")
        ])
        #expect(await transport.sentMethods == ["initialize", "initialized", "thread/read"])
        let sentMessages = try await transport.sentJSONMessages()
        let read = try #require(sentMessages.first { $0["method"] as? String == "thread/read" })
        #expect(read["id"] as? Int == 2)
        let params = try #require(read["params"] as? [String: Any])
        #expect(params["threadId"] as? String == "thread-1")
        #expect(params["includeTurns"] as? Bool == true)
    }

    @Test func conversationReadIgnoresALateErrorAnsweringAnotherRequest() async throws {
        // A repeated turn/interrupt after Stop can be answered with an error
        // while the next restore's thread/read is waiting on the same
        // connection. That answer is not about the read.
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":41,"error":{"code":-32600,"message":"no active turn"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1","turns":[{"id":"turn-1","status":"completed","items":[{"id":"item-1","type":"userMessage","content":[{"type":"text","text":"open TextEdit"}]},{"id":"item-2","type":"agentMessage","text":"Opened TextEdit."}]}]}}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let entries = try await executor.loadConversation(
            target: CodexAppServerThreadTarget(
                threadID: "thread-1",
                cwd: "/Users/example",
                developerInstructions: nil
            )
        )

        #expect(entries == [
            CodexPersistedConversationEntry(role: .user, text: "open TextEdit"),
            CodexPersistedConversationEntry(role: .assistant, text: "Opened TextEdit.")
        ])
    }

    /// Codex's answers to thread/resume as codex-cli 0.178.0 sends them.
    /// Only the two that name no resumable thread count as a lost thread.
    @Test(arguments: [
        (-32600, "no rollout found for thread id 019b0000-0000-7000-8000-000000000000", true),
        (-32600, "invalid session id: invalid character: expected an optional prefix of `urn:uuid:`", true),
        (-32600, "thread 019b0000 is closing; retry thread/resume after the thread is closed", false),
        (-32603, "no rollout found for thread id 019b0000-0000-7000-8000-000000000000", false),
        (-32603, "error resuming thread: disk I/O error", false)
    ] as [(Int, String, Bool)])
    func resumeErrorCountsAsALostThreadOnlyWhenCodexSaysSo(code: Int, message: String, isGone: Bool) {
        #expect(CodexAppServerSessionStore.saysThreadIsGone(code: code, message: message) == isGone)
        #expect(!CodexAppServerSessionStore.saysThreadIsGone(code: nil, message: message))
    }

    @Test func appServerResumeJSONRPCErrorKeepsConnectionForNewStart() async throws {
        let startedThreadIDs = StringRecorder()
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"error":{"code":-32600,"message":"no rollout found for thread id thread-missing"}}"#,
            #"{"id":3,"result":{"thread":{"id":"thread-new"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Recovered"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let executor = CodexAppServerExecutor(
            makeTransport: { try await factory.next() },
            acceptsToolPrompts: false
        )

        let failedOutcome = await executor.runTurn(
            prompt: CodexTurnPrompt(userText: "resume missing"),
            target: CodexAppServerThreadTarget(
                threadID: "thread-missing",
                cwd: "/Users/example",
                developerInstructions: nil
            ),
            dynamicTools: [],
            onThreadStarted: { threadID in
                startedThreadIDs.record(threadID)
            }
        )
        guard case .storedThreadUnavailable(let failed) = failedOutcome else {
            Issue.record("Expected a rejected stored thread, got \(failedOutcome)")
            return
        }
        let didTerminateAfterResumeError = await transport.didTerminate
        let recovered = await executor.runTurn(
            prompt: CodexTurnPrompt(userText: "start fresh"),
            target: CodexAppServerThreadTarget(
                threadID: nil,
                cwd: "/Users/example",
                developerInstructions: nil
            ),
            dynamicTools: [],
            onThreadStarted: { threadID in
                startedThreadIDs.record(threadID)
            }
        ).result

        #expect(failed.status == .failed)
        #expect(failed.summary.contains("no rollout found"))
        #expect(startedThreadIDs.values == ["thread-new"])
        #expect(recovered.status == .succeeded)
        #expect(recovered.summary == "Recovered")
        #expect(await factory.callCount == 1)
        #expect(!didTerminateAfterResumeError)
        #expect(!(await transport.didTerminate))
        let sentMessages = try await transport.sentJSONMessages()
        let resume = try #require(sentMessages.first { $0["method"] as? String == "thread/resume" })
        let start = try #require(sentMessages.first { $0["method"] as? String == "thread/start" })
        #expect(resume["id"] as? Int == 2)
        #expect(start["id"] as? Int == 3)
    }

    @Test func idLessErrorDuringResumeDoesNotCountAsUnavailableStoredThread() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"method":"error","params":{"error":{"message":"Reconnecting... 1/5"}}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let outcome = await executor.runTurn(
            prompt: CodexTurnPrompt(userText: "continue"),
            target: CodexAppServerThreadTarget(
                threadID: "thread-stored",
                cwd: "/Users/example",
                developerInstructions: nil
            ),
            dynamicTools: []
        )

        guard case .finished(let result) = outcome else {
            Issue.record("A transient error must not mark the stored thread unavailable: \(outcome)")
            return
        }
        #expect(result.status == .failed)
    }

    @Test func errorAnsweringThreadStartIsNotAnUnavailableStoredThread() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"error":{"message":"cwd not allowed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let outcome = await executor.runTurn(
            prompt: CodexTurnPrompt(userText: "start"),
            target: CodexAppServerThreadTarget(threadID: nil, cwd: "/Users/example", developerInstructions: nil),
            dynamicTools: []
        )

        guard case .finished(let result) = outcome else {
            Issue.record("thread/start errors have no stored thread to drop: \(outcome)")
            return
        }
        #expect(result.summary.contains("cwd not allowed"))
    }

    @Test func appServerReadJSONRPCErrorKeepsConnection() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"error":{"message":"Thread read failed"}}"#,
            #"{"id":3,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Still connected"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let executor = CodexAppServerExecutor(
            makeTransport: { try await factory.next() },
            acceptsToolPrompts: false
        )

        var loadError: Error?
        do {
            _ = try await executor.loadConversation(
                target: CodexAppServerThreadTarget(
                    threadID: "thread-1",
                    cwd: "/Users/example",
                    developerInstructions: nil
                )
            )
        } catch {
            loadError = error
        }
        let didTerminateAfterReadError = await transport.didTerminate
        let recovered = await executor.runDesktopAction(prompt: "continue", cwd: "/Users/example")

        #expect(loadError != nil)
        #expect(loadError?.localizedDescription.contains("Thread read failed") == true)
        #expect(!didTerminateAfterReadError)
        #expect(!(await transport.didTerminate))
        #expect(await factory.callCount == 1)
        #expect(recovered.status == .succeeded)
        #expect(recovered.summary == "Still connected")
        let sentMessages = try await transport.sentJSONMessages()
        let read = try #require(sentMessages.first { $0["method"] as? String == "thread/read" })
        #expect(read["id"] as? Int == 2)
    }

    @Test func appServerSessionRetriesOnceOnDeadTransport() async throws {
        let deadTransport = ThrowingSendCodexAppServerTransport()
        let healthyTransport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-2"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Recovered"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [deadTransport, healthyTransport])
        let executor = CodexAppServerExecutor(
            makeTransport: { try await factory.next() },
            acceptsToolPrompts: false
        )

        let result = await executor.runDesktopAction(prompt: "recover", cwd: "/Users/example")

        #expect(result.status == .succeeded)
        #expect(result.summary == "Recovered")
        #expect(await factory.callCount == 2)
        #expect(await deadTransport.didTerminate)
    }

    @Test func appServerStopInvalidatesSession() async throws {
        let firstTransport = HangingAfterLinesCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#
        ])
        let secondTransport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-2"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Fresh"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [firstTransport, secondTransport])
        let executor = CodexAppServerExecutor(
            // Generous, not knife-edge: the timer must lose the race against
            // consuming the scripted session/turn lines, or the turn never
            // starts and the timeout-shape contract cannot hold. 1.0s still
            // flaked on cold first runs of the full suite, so this uses 2.0s.
            turnTimeoutSeconds: 2.0,
            makeTransport: { try await factory.next() },
            acceptsToolPrompts: false
        )

        let stopped = await executor.runDesktopAction(prompt: "stop", cwd: "/Users/example")
        let fresh = await executor.runDesktopAction(prompt: "fresh", cwd: "/Users/example")

        #expect(stopped.status == .failed)
        #expect(stopped.summary.contains("Codex App Server command timed out."))
        #expect(fresh.status == .succeeded)
        #expect(fresh.summary == "Fresh")
        #expect(await factory.callCount == 2)
    }

    @Test func appServerExecutorAnswersToolUserInputApproval() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"id":44,"method":"item/tool/requestUserInput","params":{"threadId":"thread-1","turnId":"turn-1","itemId":"item-1","questions":[{"id":"approval","header":"Computer Use","question":"Allow control?","isOther":false,"isSecret":false,"options":[{"label":"Accept","description":"Allow."},{"label":"Decline","description":"Stop."}]}]}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Approved and done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: true
        )

        let result = await executor.runDesktopAction(prompt: "click submit", cwd: "/Users/example")

        #expect(result.status == .succeeded)
        #expect(result.summary == "Approved and done")
        #expect(await transport.sentLines.contains { $0.contains(#""id":44"#) && $0.contains(#""Accept"#) })
    }

    @Test func appServerExecutorTimesOutSilentServer() async throws {
        let transport = HangingCodexAppServerTransport()
        let executor = CodexAppServerExecutor(
            // Generous, not knife-edge: the timer must lose the race against
            // consuming the scripted session/turn lines, or the turn never
            // starts and the timeout-shape contract cannot hold. 1.0s still
            // flaked on cold first runs of the full suite, so this uses 2.0s.
            turnTimeoutSeconds: 2.0,
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let result = await executor.runDesktopAction(prompt: "open TextEdit", cwd: "/Users/example")

        #expect(result.summary.contains("Codex App Server command timed out."))
        #expect(result.status == .failed)
        #expect(await transport.didTerminate)
    }

    @Test func appServerExecutorIncludesProtocolTraceWhenTimeoutHappensAfterThreadStart() async throws {
        let timeoutGate = SleepGate()
        let transport = HangingAfterLinesCodexAppServerTransport(
            lines: [
                #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
                #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#
            ],
            onSend: { line in
                // Release only after turn/start is outbound. Releasing on the
                // drained setup lines can still race ahead of that request, and
                // the timeout-shape contract needs it in the protocol trace.
                // No turn/started arrives here, so the timeout path invalidates
                // without a second interrupt-grace sleep.
                guard let data = line.data(using: .utf8),
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      root["method"] as? String == "turn/start" else {
                    return
                }
                Task { await timeoutGate.release() }
            }
        )
        let executor = CodexAppServerExecutor(
            turnTimeoutSeconds: 2.0,
            timeoutSleep: { _ in try await timeoutGate.wait() },
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let result = await executor.runDesktopAction(prompt: "open Chrome", cwd: "/Users/example")

        #expect(result.status == .failed)
        #expect(result.summary.contains("Codex App Server command timed out."))
        #expect(result.summary.contains("Trace:"))
        #expect(result.summary.contains("outbound initialize#1"))
        #expect(result.summary.contains("inbound threadStarted#2:thread-1"))
        #expect(result.summary.contains("outbound turn/start#3"))
    }

    @Test func appServerExecutorReportsTimeoutWhenTransportReadThrowsAfterTermination() async throws {
        let transport = ThrowingAfterTerminateCodexAppServerTransport()
        let executor = CodexAppServerExecutor(
            // Generous, not knife-edge: the timer must lose the race against
            // consuming the scripted session/turn lines, or the turn never
            // starts and the timeout-shape contract cannot hold. 1.0s still
            // flaked on cold first runs of the full suite, so this uses 2.0s.
            turnTimeoutSeconds: 2.0,
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let result = await executor.runDesktopAction(prompt: "open TextEdit", cwd: "/Users/example")

        #expect(result.summary.contains("Codex App Server command timed out."))
        #expect(result.status == .failed)
        #expect(await transport.didTerminate)
    }

    @Test func appServerExecutorReportsUndeliveredApprovalRequestOnTimeout() async throws {
        // Deterministic, not wall-clock: this test needs THREE scripted lines
        // - including the waitingOnApproval status the hint depends on -
        // consumed AND parsed before the timeout fires. It flaked at 1.0s,
        // 2.0s, and 3.0s real timers under loaded runners, so the timer is
        // now a SleepGate released only after the transport drains, plus the
        // same 50ms drained-vs-parsed margin the interrupt test uses.
        let timeoutGate = SleepGate()
        let transport = HangingAfterLinesCodexAppServerTransport(
            lines: [
                #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
                #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
                #"{"method":"thread/status/changed","params":{"threadId":"thread-1","status":{"type":"active","activeFlags":["waitingOnApproval"]}}}"#
            ],
            onInitialLinesDrained: {
                Task {
                    try? await Task.sleep(for: .milliseconds(50))
                    await timeoutGate.release()
                }
            }
        )
        let executor = CodexAppServerExecutor(
            turnTimeoutSeconds: 3.0,
            timeoutSleep: { _ in try await timeoutGate.wait() },
            makeTransport: { transport },
            acceptsToolPrompts: false
        )

        let result = await executor.runDesktopAction(prompt: "inspect TextEdit", cwd: "/Users/example")

        #expect(result.summary.contains("Codex App Server is waiting for approval, but no approval request was delivered."))
        #expect(result.status == .failed)
        #expect(await transport.didTerminate)
    }

    @Test func appServerExecutorTimeoutInterruptsBeforeTerminating() async throws {
        let timeoutGate = SleepGate()
        let completingTransport = InterruptCompletingCodexAppServerTransport(
            initialLines: [
                #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
                #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
                #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-9","items":[],"status":"inProgress"}}}"#
            ],
            interruptCompletionLines: [
                #"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-9","items":[],"status":"interrupted"}}}"#
            ],
            onInitialLinesDrained: {
                // Drain fires before the executor parses turn/started and
                // setActiveTurn. Under parallel-suite load a same-tick
                // release lets the timeout path observe a nil activeTurn and
                // invalidate without sending turn/interrupt.
                Task {
                    try? await Task.sleep(for: .milliseconds(50))
                    await timeoutGate.release()
                }
            }
        )
        let completingExecutor = CodexAppServerExecutor(
            turnTimeoutSeconds: 2.0,
            timeoutInterruptGraceSeconds: 1.0,
            timeoutSleep: { _ in try await timeoutGate.wait() },
            makeTransport: { completingTransport },
            acceptsToolPrompts: false
        )

        let completingResult = await completingExecutor.runDesktopAction(prompt: "open TextEdit", cwd: "/Users/example")
        let completingMessages = try await completingTransport.sentJSONMessages()
        let interrupt = try #require(completingMessages.first { $0["method"] as? String == "turn/interrupt" })
        let interruptParams = try #require(interrupt["params"] as? [String: Any])

        #expect(completingResult.status == .failed)
        #expect(completingResult.summary.contains("Codex App Server command timed out."))
        #expect(interruptParams["threadId"] as? String == "thread-1")
        #expect(interruptParams["turnId"] as? String == "turn-9")
        #expect(!(await completingTransport.didTerminate))

        let silentTimeoutGate = SleepGate()
        let silentTransport = HangingAfterLinesCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-9","items":[],"status":"inProgress"}}}"#
        ], onInitialLinesDrained: {
            Task {
                try? await Task.sleep(for: .milliseconds(50))
                await silentTimeoutGate.release()
                await silentTimeoutGate.release()
            }
        })
        let silentExecutor = CodexAppServerExecutor(
            turnTimeoutSeconds: 2.0,
            timeoutInterruptGraceSeconds: 0.05,
            timeoutSleep: { _ in try await silentTimeoutGate.wait() },
            makeTransport: { silentTransport },
            acceptsToolPrompts: false
        )

        let silentResult = await silentExecutor.runDesktopAction(prompt: "open TextEdit", cwd: "/Users/example")
        let silentMessages = try await silentTransport.sentJSONMessages()

        #expect(silentResult.status == .failed)
        #expect(silentResult.summary.contains("Codex App Server command timed out."))
        #expect(silentMessages.contains { $0["method"] as? String == "turn/interrupt" })
        #expect(await silentTransport.didTerminate)
    }

    @Test func appServerExecutorRegistersAndAnswersDynamicToolCalls() async throws {
        let dynamicTool = CodexAppServerDynamicToolSpec(
            name: "foreground_app",
            namespace: "lorelei",
            description: "Bring an app onscreen.",
            inputSchema: .object(["type": .string("object")])
        )
        let dynamicToolRequestRecorder = StringRecorder()
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"id":47,"method":"item/tool/call","params":{"threadId":"thread-1","turnId":"turn-1","callId":"call-1","namespace":"lorelei","tool":"foreground_app","arguments":{"bundleIdentifier":"com.google.Chrome"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Foregrounded and done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            dynamicToolSpecsResolver: { [dynamicTool] },
            dynamicToolHandler: { request, _ in
                dynamicToolRequestRecorder.record(request.tool)
                return CodexAppServerDynamicToolCallResult(
                    success: true,
                    contentText: "Google Chrome is onscreen."
                )
            },
            acceptsToolPrompts: false
        )

        let result = await executor.runDesktopAction(prompt: "foreground Chrome", cwd: "/Users/example")

        #expect(result.summary == "Foregrounded and done")
        #expect(dynamicToolRequestRecorder.values == ["foreground_app"])
        let sentMessages = try await transport.sentLines.map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let threadStart = try #require(sentMessages.first { $0["method"] as? String == "thread/start" })
        let threadStartParams = try #require(threadStart["params"] as? [String: Any])
        let dynamicTools = try #require(threadStartParams["dynamicTools"] as? [[String: Any]])
        let firstDynamicTool = try #require(dynamicTools.first)
        #expect(firstDynamicTool["name"] as? String == "foreground_app")

        let dynamicToolResponse = try #require(sentMessages.first { $0["id"] as? Int == 47 })
        let responseResult = try #require(dynamicToolResponse["result"] as? [String: Any])
        #expect(responseResult["success"] as? Bool == true)
        #expect((responseResult["contentItems"] as? [[String: Any]])?.first?["text"] as? String == "Google Chrome is onscreen.")
    }

    @Test func appServerExecutorRecordsProtocolAndDynamicToolTraceEvents() async throws {
        let dynamicTool = CodexAppServerDynamicToolSpec(
            name: "foreground_app",
            namespace: "lorelei",
            description: "Bring an app onscreen.",
            inputSchema: .object(["type": .string("object")])
        )
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"id":47,"method":"item/tool/call","params":{"threadId":"thread-1","turnId":"turn-1","callId":"call-1","namespace":"lorelei","tool":"foreground_app","arguments":{"bundleIdentifier":"com.google.Chrome"}}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let recorder = AppServerTraceRecorder()
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            dynamicToolSpecsResolver: { [dynamicTool] },
            dynamicToolHandler: { _, _ in
                CodexAppServerDynamicToolCallResult(
                    success: true,
                    contentText: "Google Chrome is onscreen."
                )
            },
            traceHandler: { event in
                recorder.record(event)
            },
            acceptsToolPrompts: false
        )

        _ = await executor.runDesktopAction(prompt: "foreground Chrome", cwd: "/Users/example")

        let eventLines = Set(recorder.eventLines)
        #expect(eventLines.contains("outbound initialize#1"))
        #expect(eventLines.contains("inbound response#1"))
        #expect(eventLines.contains("inbound dynamicToolCall#47:lorelei.foreground_app"))
        #expect(eventLines.contains("dynamicToolStarted 47:lorelei.foreground_app"))
        #expect(eventLines.contains("dynamicToolCompleted 47:lorelei.foreground_app:success=true"))
        #expect(eventLines.contains("outbound response#47"))
    }

    @Test func executorReportsProgressForDeltasAndToolCalls() async throws {
        let dynamicTool = CodexAppServerDynamicToolSpec(
            name: "desktop_snapshot",
            namespace: "lorelei",
            description: "Read the desktop.",
            inputSchema: .object(["type": .string("object")])
        )
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Hel"}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"lo"}}"#,
            #"{"id":47,"method":"item/tool/call","params":{"threadId":"thread-1","turnId":"turn-1","callId":"call-1","namespace":"lorelei","tool":"desktop_snapshot","arguments":{}}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let recorder = AppServerProgressRecorder()
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            dynamicToolSpecsResolver: { [dynamicTool] },
            dynamicToolHandler: { _, _ in
                CodexAppServerDynamicToolCallResult(success: true, contentText: "snapshot")
            },
            progressHandler: { progress in
                recorder.record(progress)
            },
            acceptsToolPrompts: false
        )

        _ = await executor.runDesktopAction(prompt: "inspect desktop", cwd: "/Users/example")

        #expect(recorder.progress == [
            .agentMessageDelta("Hel"),
            .agentMessageDelta("lo"),
            .toolCallStarted(name: "lorelei.desktop_snapshot"),
            .toolCallCompleted(name: "lorelei.desktop_snapshot", success: true),
            .turnEnded
        ])
    }

    @Test func appServerExecutorReportsTurnStartedAndEnded() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-9","items":[],"status":"inProgress"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Hel"}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"lo"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let recorder = AppServerProgressRecorder()
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            progressHandler: { progress in
                recorder.record(progress)
            },
            acceptsToolPrompts: false
        )

        let result = await executor.runDesktopAction(prompt: "inspect desktop", cwd: "/Users/example")

        #expect(result.status == .succeeded)
        #expect(recorder.progress == [
            .turnStarted(threadID: "thread-1", turnID: "turn-9"),
            .agentMessageDelta("Hel"),
            .agentMessageDelta("lo"),
            .turnEnded
        ])
    }

    // MARK: - Turn binding, gate, and conversation read bounds

    @Test func lateApprovalAndToolCallFromAbandonedTurnAreRefused() async throws {
        let transport = BlockingCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1","items":[],"status":"inProgress"}}}"#
        ])
        let toolCalls = StringRecorder()
        let progress = AppServerProgressRecorder()
        let ownership = TurnOwnership()
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            dynamicToolHandler: { request, _ in
                toolCalls.record(request.tool)
                return CodexAppServerDynamicToolCallResult(success: true, contentText: "ran")
            },
            acceptsToolPrompts: true
        )

        let turn = Task { @MainActor in
            await executor.runTurn(
                prompt: CodexTurnPrompt(userText: "old turn"),
                target: CodexAppServerThreadTarget(threadID: nil, cwd: "/Users/example", developerInstructions: nil),
                dynamicTools: [],
                binding: CodexAppServerTurnBinding(
                    isCurrent: { ownership.isCurrent },
                    onProgress: { progress.record($0) }
                )
            ).result
        }
        for _ in 0..<200 where !progress.progress.contains(.turnStarted(threadID: "thread-1", turnID: "turn-1")) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(progress.progress == [.turnStarted(threadID: "thread-1", turnID: "turn-1")])

        // The user leaves the turn (session switch); then the old turn's
        // requests arrive.
        ownership.isCurrent = false
        await transport.enqueue(#"{"id":61,"method":"mcpServer/elicitation/request","params":{"threadId":"thread-1","turnId":"turn-1","serverName":"example-server","mode":"form","_meta":null,"message":"Allow Codex to use Google Chrome?","requestedSchema":{"type":"object","properties":{}}}}"#)
        await transport.enqueue(#"{"id":62,"method":"item/tool/call","params":{"threadId":"thread-1","turnId":"turn-1","callId":"call-1","namespace":"lorelei","tool":"desktop_action","arguments":{}}}"#)
        await transport.enqueue(#"{"method":"item/agentMessage/delta","params":{"delta":"late"}}"#)
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"interrupted"}}"#)
        _ = await turn.value

        #expect(toolCalls.values.isEmpty)
        #expect(progress.progress == [.turnStarted(threadID: "thread-1", turnID: "turn-1")])
        let sent = try await transport.sentLines.map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let approvalResponse = try #require(sent.first { $0["id"] as? Int == 61 })
        #expect((approvalResponse["result"] as? [String: Any])?["action"] as? String == "decline")
        let toolResponse = try #require(sent.first { $0["id"] as? Int == 62 })
        let toolResult = try #require(toolResponse["result"] as? [String: Any])
        #expect(toolResult["success"] as? Bool == false)
        #expect(
            (toolResult["contentItems"] as? [[String: Any]])?.first?["text"] as? String
                == CodexAppServerExecutor.abandonedTurnToolResultText
        )
    }

    @Test func cancelledTurnRefusesToolCallWithoutReachingTheHandler() async throws {
        let transport = BlockingCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1","items":[],"status":"inProgress"}}}"#
        ])
        let handlerCalls = StringRecorder()
        let progress = AppServerProgressRecorder()
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            dynamicToolHandler: { request, _ in
                handlerCalls.record("tool:\(request.tool)")
                return CodexAppServerDynamicToolCallResult(success: true, contentText: "ran")
            },
            acceptsToolPrompts: true
        )

        let turn = Task { @MainActor in
            await executor.runTurn(
                prompt: CodexTurnPrompt(userText: "old turn"),
                target: CodexAppServerThreadTarget(threadID: nil, cwd: "/Users/example", developerInstructions: nil),
                dynamicTools: [],
                binding: CodexAppServerTurnBinding(isCurrent: { true }, onProgress: { progress.record($0) })
            ).result
        }
        for _ in 0..<200 where progress.progress.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        turn.cancel()
        await transport.enqueue(#"{"id":62,"method":"item/tool/call","params":{"threadId":"thread-1","turnId":"turn-1","callId":"call-1","namespace":"lorelei","tool":"desktop_action","arguments":{}}}"#)
        let result = await turn.value

        #expect(result.status == .cancelled)
        #expect(handlerCalls.values.isEmpty)
        let sent = try await transport.sentLines.map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let toolResponse = try #require(sent.first { $0["id"] as? Int == 62 })
        #expect((toolResponse["result"] as? [String: Any])?["success"] as? Bool == false)
    }

    /// A tool call can outlive its turn while it runs. The check the
    /// executor hands the tool follows the turn's binding live, so the tool
    /// sees the turn go away before its next desktop change.
    @Test func dynamicToolSeesItsTurnAbandonedWhileItRuns() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1","items":[],"status":"inProgress"}}}"#,
            #"{"id":62,"method":"item/tool/call","params":{"threadId":"thread-1","turnId":"turn-1","callId":"call-1","namespace":"lorelei","tool":"desktop_action","arguments":{}}}"#,
            #"{"method":"turn/completed","params":{"status":"interrupted"}}"#
        ])
        let ownership = TurnOwnership()
        let answers = StringRecorder()
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            dynamicToolHandler: { _, isTurnCurrent in
                answers.record("\(isTurnCurrent())")
                ownership.isCurrent = false
                answers.record("\(isTurnCurrent())")
                return CodexAppServerDynamicToolCallResult(success: false, contentText: "abandoned")
            },
            acceptsToolPrompts: false
        )

        _ = await executor.runTurn(
            prompt: CodexTurnPrompt(userText: "press it"),
            target: CodexAppServerThreadTarget(threadID: nil, cwd: "/Users/example", developerInstructions: nil),
            dynamicTools: [],
            binding: CodexAppServerTurnBinding(isCurrent: { ownership.isCurrent })
        )

        #expect(answers.values == ["true", "false"])
    }

    /// The turn is abandoned (Stop, a new turn, a session switch) while its
    /// thread is selected. Its prompt must never reach the thread, and the
    /// healthy connection stays for the next turn.
    @Test func turnAbandonedBeforeTurnStartNeverSendsItsPrompt() async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let ownership = TurnOwnership()
        let executor = CodexAppServerExecutor(
            makeTransport: { try await factory.next() },
            acceptsToolPrompts: false
        )

        let outcome = await executor.runTurn(
            prompt: CodexTurnPrompt(userText: "delete the build folder"),
            target: CodexAppServerThreadTarget(threadID: nil, cwd: "/Users/example", developerInstructions: nil),
            dynamicTools: [],
            binding: CodexAppServerTurnBinding(isCurrent: { ownership.isCurrent }),
            onThreadStarted: { _ in ownership.isCurrent = false }
        )

        #expect(outcome.result.status == .cancelled)
        #expect(!(await transport.sentMethods.contains("turn/start")))
        #expect(!(await transport.didTerminate))
        #expect(await factory.callCount == 1)
    }

    /// The first attempt dies before any turn event, and by then the turn
    /// was abandoned. The dead-session retry must not start a new codex and
    /// run the abandoned prompt again.
    @Test func deadSessionRetrySkipsAnAbandonedTurn() async throws {
        let abandoned = LockedFlag(false)
        let dying = FakeCodexAppServerTransport(
            lines: [
                #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
                #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#
            ],
            onSend: { line in
                if line.contains(#""method":"turn\/start""#) {
                    abandoned.value = true
                }
            }
        )
        let fresh = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-2"}}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [dying, fresh])
        let executor = CodexAppServerExecutor(
            makeTransport: { try await factory.next() },
            acceptsToolPrompts: false
        )

        let outcome = await executor.runTurn(
            prompt: CodexTurnPrompt(userText: "delete the build folder"),
            target: CodexAppServerThreadTarget(threadID: nil, cwd: "/Users/example", developerInstructions: nil),
            dynamicTools: [],
            binding: CodexAppServerTurnBinding(isCurrent: { !abandoned.value })
        )

        #expect(outcome.result.status == .cancelled)
        #expect(await factory.callCount == 1)
        #expect(await fresh.sentMethods.isEmpty)
        #expect(await dying.sentMethods.filter { $0 == "turn/start" }.count == 1)
    }

    /// Request IDs restart with every codex. A steer or interrupt that was
    /// never answered on an earlier connection must not make the next
    /// connection's error for the same ID look like its answer: the turn
    /// fails on that error instead of ignoring it.
    @Test(arguments: [false, true])
    func unansweredRequestFromAnEarlierConnectionDoesNotSwallowAnError(steer: Bool) async throws {
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"id":3,"error":{"message":"turn rejected"}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )
        // Reserved before this connection existed (IDs 1 to 3), never answered.
        for _ in 0..<3 {
            if steer {
                _ = await executor.reserveSteerRequestID()
            } else {
                _ = await executor.reserveInterruptRequestID()
            }
        }

        let outcome = await executor.runTurn(
            prompt: CodexTurnPrompt(userText: "hello"),
            target: CodexAppServerThreadTarget(threadID: nil, cwd: "/Users/example", developerInstructions: nil),
            dynamicTools: []
        )

        #expect(outcome.result.status == .failed)
        #expect(outcome.result.summary == "Codex App Server error: turn rejected")
    }

    @Test func turnWaitingForTheGateCanBeCancelled() async throws {
        let transport = BlockingCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#
        ])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )
        let target = CodexAppServerThreadTarget(threadID: nil, cwd: "/Users/example", developerInstructions: nil)

        let holder = Task { @MainActor in
            await executor.runTurn(prompt: CodexTurnPrompt(userText: "holds the gate"), target: target, dynamicTools: []).result
        }
        func turnStartCount() async -> Int {
            await transport.sentLines.filter { $0.contains(#""method":"turn\/start""#) }.count
        }
        for _ in 0..<200 where await turnStartCount() == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiter = Task { @MainActor in
            await executor.runTurn(prompt: CodexTurnPrompt(userText: "waits for the gate"), target: target, dynamicTools: []).result
        }
        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        let waiterResult = await waiter.value

        #expect(waiterResult.status == .cancelled)
        #expect(await turnStartCount() == 1)

        // The holder still owns the gate and finishes normally; the gate is
        // then free for the next turn.
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"completed"}}"#)
        #expect(await holder.value.status == .succeeded)
        await transport.enqueue(#"{"id":4,"result":{"thread":{"id":"thread-2"}}}"#)
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"completed"}}"#)
        let next = await executor.runTurn(prompt: CodexTurnPrompt(userText: "next"), target: target, dynamicTools: []).result
        #expect(next.status == .succeeded)
    }

    @Test func silentConversationReadTimesOutAndReleasesTheGate() async throws {
        let silent = HangingAfterLinesCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#
        ])
        let fresh = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-stored"}}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [silent, fresh])
        let readTimeout = SleepGate()
        let armedTimeouts = ArmedTimeoutSecondsBox()
        let executor = CodexAppServerExecutor(
            conversationReadTimeoutSeconds: 7,
            timeoutSleep: { seconds in
                await armedTimeouts.recordFirst(seconds)
                if seconds == 7 {
                    try await readTimeout.wait()
                } else {
                    try await Task.sleep(for: .seconds(seconds))
                }
            },
            makeTransport: { try await factory.next() },
            acceptsToolPrompts: false
        )
        let target = CodexAppServerThreadTarget(threadID: "thread-stored", cwd: "/Users/example", developerInstructions: nil)

        let read = Task { @MainActor in
            try await executor.loadConversation(target: target)
        }
        let queuedTurn = Task { @MainActor in
            await executor.runTurn(prompt: CodexTurnPrompt(userText: "after the read"), target: target, dynamicTools: []).result
        }
        for _ in 0..<200 where !((try? await silent.sentJSONMessages()) ?? []).contains(where: { $0["method"] as? String == "thread/read" }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        await readTimeout.release()

        await #expect(throws: (any Error).self) {
            try await read.value
        }
        #expect(await armedTimeouts.value == 7)
        #expect(await silent.didTerminate)
        let turnResult = await queuedTurn.value
        #expect(turnResult.status == .succeeded)
        #expect(await factory.callCount == 2)
    }

    /// The read's timer fires late, after the read returned and a turn took
    /// over the connection. It must not cut the turn's connection.
    @Test func lateConversationReadTimeoutLeavesTheNextTurnAlone() async throws {
        let transport = BlockingCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1","turns":[]}}}"#,
            #"{"id":3,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1","items":[],"status":"inProgress"}}}"#
        ])
        let readTimeout = UncancellableGate()
        let readTimeoutActed = UncancellableGate()
        let progress = AppServerProgressRecorder()
        let executor = CodexAppServerExecutor(
            conversationReadTimeoutSeconds: 7,
            timeoutSleep: { seconds in
                if seconds == 7 {
                    await readTimeout.wait()
                } else {
                    try await Task.sleep(for: .seconds(seconds))
                }
            },
            makeTransport: { transport },
            onConversationReadTimeoutActed: { await readTimeoutActed.release() },
            acceptsToolPrompts: false
        )
        let target = CodexAppServerThreadTarget(threadID: "thread-1", cwd: "/Users/example", developerInstructions: nil)

        _ = try await executor.loadConversation(target: target)
        let turn = Task { @MainActor in
            await executor.runTurn(
                prompt: CodexTurnPrompt(userText: "hello"),
                target: target,
                dynamicTools: [],
                binding: CodexAppServerTurnBinding(isCurrent: { true }, onProgress: { progress.record($0) })
            ).result
        }
        for _ in 0..<200 where !progress.progress.contains(.turnStarted(threadID: "thread-1", turnID: "turn-1")) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(progress.progress.contains(.turnStarted(threadID: "thread-1", turnID: "turn-1")))

        await readTimeout.release()
        // The late timeout has done whatever it does before the turn ends.
        await readTimeoutActed.wait()
        await transport.enqueue(#"{"method":"item/agentMessage/delta","params":{"delta":"Hi"}}"#)
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"completed"}}"#)
        let result = await turn.value

        #expect(result.status == .succeeded)
        #expect(result.summary == "Hi")
        #expect(!(await transport.didTerminate))
    }

    /// The read's timer fires while its transport is still starting. The
    /// read must end as timed out once the transport exists, without using
    /// it.
    @Test func conversationReadTimeoutBeforeTheTransportExistsEndsTheRead() async throws {
        let transport = RespondingCodexAppServerTransport(
            threadReadResult: #"{"thread":{"id":"thread-1","turns":[]}}"#,
            replyText: "unused"
        )
        let transportStart = UncancellableGate()
        let readTimeout = UncancellableGate()
        let readTimeoutActed = UncancellableGate()
        let factoryCalls = AsyncCounter()
        let executor = CodexAppServerExecutor(
            conversationReadTimeoutSeconds: 7,
            timeoutSleep: { _ in await readTimeout.wait() },
            makeTransport: {
                await factoryCalls.increment()
                await transportStart.wait()
                return transport
            },
            onConversationReadTimeoutActed: { await readTimeoutActed.release() },
            acceptsToolPrompts: false
        )
        let target = CodexAppServerThreadTarget(threadID: "thread-1", cwd: "/Users/example", developerInstructions: nil)

        let read = Task { @MainActor in
            try await executor.loadConversation(target: target)
        }
        for _ in 0..<200 where await factoryCalls.value == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        await readTimeout.release()
        // The transport appears only after the timeout has acted.
        await readTimeoutActed.wait()
        await transportStart.release()

        await #expect(throws: CodexAppServerConversationReadError.timedOut) {
            try await read.value
        }
        #expect(await !transport.sentMethods.contains("thread/read"))
        #expect(await transport.didTerminate)
    }

    /// Lorelei cuts the read's connection while codex has not answered
    /// initialize yet. That is an interrupted read, not a broken thread.
    @Test func conversationReadCutDuringTheHandshakeIsInterrupted() async throws {
        let transport = HangingAfterLinesCodexAppServerTransport(lines: [])
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )
        let target = CodexAppServerThreadTarget(threadID: "thread-1", cwd: "/Users/example", developerInstructions: nil)

        let read = Task { @MainActor in
            try await executor.loadConversation(target: target)
        }
        for _ in 0..<200 where !((try? await transport.sentJSONMessages()) ?? []).contains(where: { $0["method"] as? String == "initialize" }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        await executor.invalidateSession()

        await #expect(throws: CodexAppServerConversationReadError.interrupted) {
            try await read.value
        }
        #expect(await transport.didTerminate)
    }

    /// The bug this guards: a conversation read that starts while a turn is
    /// already running (a restore queued behind it) used to advance a
    /// shared generation, and every later progress event of the running
    /// turn was dropped as stale. Here the read is requested after the turn
    /// holds the connection and before the turn's text arrives.
    @Test func conversationReadDoesNotSilenceTheNextTurnsProgress() async throws {
        let transport = BlockingCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1","items":[],"status":"inProgress"}}}"#
        ])
        let progress = AppServerProgressRecorder()
        let executor = CodexAppServerExecutor(
            makeTransport: { transport },
            acceptsToolPrompts: false
        )
        let target = CodexAppServerThreadTarget(threadID: "thread-1", cwd: "/Users/example", developerInstructions: nil)

        let turn = Task { @MainActor in
            await executor.runTurn(
                prompt: CodexTurnPrompt(userText: "hello"),
                target: target,
                dynamicTools: [],
                binding: CodexAppServerTurnBinding(isCurrent: { true }, onProgress: { progress.record($0) })
            ).result
        }
        for _ in 0..<200 where !progress.progress.contains(.turnStarted(threadID: "thread-1", turnID: "turn-1")) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(progress.progress == [.turnStarted(threadID: "thread-1", turnID: "turn-1")])

        // The read queues behind the running turn. The pause only gives a
        // regression time to act; the fix does not depend on it.
        let read = Task { @MainActor in
            try await executor.loadConversation(target: target)
        }
        try await Task.sleep(for: .milliseconds(100))
        await transport.enqueue(#"{"method":"item/agentMessage/delta","params":{"delta":"Hi"}}"#)
        await transport.enqueue(#"{"method":"turn/completed","params":{"status":"completed"}}"#)
        #expect(await turn.value.status == .succeeded)
        await transport.enqueue(#"{"id":4,"result":{"thread":{"id":"thread-1","turns":[]}}}"#)
        _ = try await read.value

        #expect(progress.progress == [
            .turnStarted(threadID: "thread-1", turnID: "turn-1"),
            .agentMessageDelta("Hi"),
            .turnEnded
        ])
        let sentMethods = await transport.sentLines.compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["method"] as? String
        }
        #expect(sentMethods == ["initialize", "initialized", "thread/resume", "turn/start", "thread/read"])
    }
}

@MainActor
final class TurnOwnership {
    var isCurrent = true
}

actor ArmedTimeoutSecondsBox {
    private(set) var value: TimeInterval?

    func recordFirst(_ seconds: TimeInterval) {
        if value == nil {
            value = seconds
        }
    }
}
