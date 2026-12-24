//
//  AppServerProtocolTests.swift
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
struct AppServerProtocolTests {

    @Test func appServerInitializedNotificationMatchesGeneratedProtocolShape() throws {
        let notification = CodexAppServerProtocol.initializedNotification()

        #expect(notification["method"] as? String == "initialized")
        #expect(!notification.keys.contains("params"))
    }

    @Test func appServerTurnStartIncludesTextElementsAndGranularApprovalPolicy() throws {
        let request = CodexAppServerProtocol.turnStartRequest(
            id: 3,
            threadID: "thread-1",
            prompt: CodexTurnPrompt(userText: "open TextEdit"),
            cwd: "/Users/example"
        )
        let params = try #require(request["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])
        let textInput = try #require(input.first)
        let approvalPolicy = try #require(params["approvalPolicy"] as? [String: Any])
        let granular = try #require(approvalPolicy["granular"] as? [String: Any])

        #expect(textInput["type"] as? String == "text")
        #expect(textInput["text"] as? String == "open TextEdit")
        #expect((textInput["text_elements"] as? [Any])?.isEmpty == true)
        #expect(granular["sandbox_approval"] as? Bool == false)
        #expect(granular["rules"] as? Bool == false)
        #expect(granular["skill_approval"] as? Bool == false)
        #expect(granular["request_permissions"] as? Bool == false)
        #expect(granular["mcp_elicitations"] as? Bool == true)
    }

    @Test func appServerTurnStartRequestPinsModelToGPT55() throws {
        let request = CodexAppServerProtocol.turnStartRequest(
            id: 3,
            threadID: "thread-1",
            prompt: CodexTurnPrompt(userText: "open Gmail"),
            cwd: "/Users/example"
        )
        let params = try #require(request["params"] as? [String: Any])

        #expect(params["model"] as? String == "gpt-6.1-terra")
    }

    @Test func appServerTurnStartRequestEncodesSandboxPolicyAndLocalImage() throws {
        let request = CodexAppServerProtocol.turnStartRequest(
            id: 3,
            threadID: "thread-1",
            prompt: CodexTurnPrompt(userText: "look at my screen"),
            cwd: "/Users/example",
            sandboxPolicy: "readOnly",
            extraInput: [.localImage(path: "/tmp/lorelei-screen.jpg")]
        )
        let params = try #require(request["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])

        #expect((params["sandboxPolicy"] as? [String: Any])?["type"] as? String == "readOnly")
        #expect(input.count == 2)
        #expect(input[0]["type"] as? String == "text")
        #expect(input[0]["text"] as? String == "look at my screen")
        #expect(input[1]["type"] as? String == "localImage")
        #expect(input[1]["path"] as? String == "/tmp/lorelei-screen.jpg")
    }

    @Test func turnStartRequestEncodesSkillInput() throws {
        let request = CodexAppServerProtocol.turnStartRequest(
            id: 7,
            threadID: "thread-1",
            prompt: CodexTurnPrompt(userText: "open TextEdit"),
            cwd: "/tmp",
            sandboxPolicy: "readOnly",
            extraInput: [.skill(name: "computer-use", path: "/plugins/computer-use/skills/computer-use/SKILL.md")]
        )
        let params = try #require(request["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])
        let skillItem = try #require(input.last)

        #expect(skillItem["type"] as? String == "skill")
        #expect(skillItem["name"] as? String == "computer-use")
        #expect(skillItem["path"] as? String == "/plugins/computer-use/skills/computer-use/SKILL.md")
    }

    @Test func appServerTurnSteerRequestEncodesActiveTurnPrecondition() throws {
        let request = CodexAppServerProtocol.turnSteerRequest(
            id: 7,
            threadID: "thread-1",
            expectedTurnID: "turn-9",
            prompt: "actually, use the other window"
        )
        let params = try #require(request["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])
        let textInput = try #require(input.first)

        #expect(request["id"] as? Int == 7)
        #expect(request["method"] as? String == "turn/steer")
        #expect(params["threadId"] as? String == "thread-1")
        #expect(params["expectedTurnId"] as? String == "turn-9")
        #expect(textInput["type"] as? String == "text")
        #expect(textInput["text"] as? String == "actually, use the other window")
        #expect((textInput["text_elements"] as? [Any])?.isEmpty == true)
    }

    @Test func appServerThreadStartSendsNoPluginConfig() throws {
        let request = CodexAppServerProtocol.threadStartRequest(id: 2, cwd: "/Users/example")
        let params = try #require(request["params"] as? [String: Any])

        #expect(params["config"] == nil)
    }

    @Test func threadStartRequestIncludesConfigOverridesWhenProvided() throws {
        let overrides: [String: Any] = [
            "mcp_servers": [
                "computer-use": [
                    "command": "/abs/SkyComputerUseClient",
                    "args": ["mcp"],
                    "cwd": "/abs/plugin-root",
                    "enabled": true
                ]
            ]
        ]
        let request = CodexAppServerProtocol.threadStartRequest(
            id: 3,
            cwd: "/tmp",
            configOverrides: overrides
        )
        let params = try #require(request["params"] as? [String: Any])
        let config = try #require(params["config"] as? [String: Any])
        let servers = try #require(config["mcp_servers"] as? [String: Any])
        let computerUse = try #require(servers["computer-use"] as? [String: Any])

        #expect(computerUse["command"] as? String == "/abs/SkyComputerUseClient")
        #expect(computerUse["enabled"] as? Bool == true)
    }

    @Test func threadStartRequestOmitsConfigWhenOverridesEmpty() throws {
        let request = CodexAppServerProtocol.threadStartRequest(id: 3, cwd: "/tmp")
        let params = try #require(request["params"] as? [String: Any])

        #expect(params["config"] == nil)
    }

    @Test func appServerThreadStartIncludesDeveloperInstructions() throws {
        let request = CodexAppServerProtocol.threadStartRequest(
            id: 2,
            cwd: "/Users/example",
            developerInstructions: "Follow app-specific guidance."
        )
        let params = try #require(request["params"] as? [String: Any])

        #expect(params["developerInstructions"] as? String == "Follow app-specific guidance.")
    }

    @Test func appServerThreadStartOmitsEmptyDeveloperInstructions() throws {
        let nilRequest = CodexAppServerProtocol.threadStartRequest(
            id: 2,
            cwd: "/Users/example",
            developerInstructions: nil
        )
        let emptyRequest = CodexAppServerProtocol.threadStartRequest(
            id: 3,
            cwd: "/Users/example",
            developerInstructions: " \n\t"
        )
        let nilParams = try #require(nilRequest["params"] as? [String: Any])
        let emptyParams = try #require(emptyRequest["params"] as? [String: Any])

        #expect(nilParams["developerInstructions"] == nil)
        #expect(emptyParams["developerInstructions"] == nil)
    }

    @Test func appServerThreadStartCanRegisterDynamicTools() throws {
        let request = CodexAppServerProtocol.threadStartRequest(
            id: 2,
            cwd: "/Users/example",
            dynamicTools: [
                CodexAppServerDynamicToolSpec(
                    name: "foreground_app",
                    namespace: "lorelei",
                    description: "Bring an app onscreen.",
                    inputSchema: .object([
                        "type": .string("object"),
                        "properties": .object([
                            "bundleIdentifier": .object([
                                "type": .string("string")
                            ])
                        ])
                    ])
                )
            ]
        )
        let params = try #require(request["params"] as? [String: Any])
        let dynamicTools = try #require(params["dynamicTools"] as? [[String: Any]])
        let tool = try #require(dynamicTools.first)
        let inputSchema = try #require(tool["inputSchema"] as? [String: Any])

        #expect(tool["name"] as? String == "foreground_app")
        #expect(tool["namespace"] as? String == "lorelei")
        #expect(tool["description"] as? String == "Bring an app onscreen.")
        #expect(inputSchema["type"] as? String == "object")
    }
    @Test func appServerProtocolParsesThreadStartResponse() throws {
        let line = """
        {"id":1,"result":{"thread":{"id":"thread-1"}}}
        """

        let event = try CodexAppServerProtocol.parseInboundLine(line)

        #expect(event == .threadStarted(requestID: 1, threadID: "thread-1"))
    }

    @Test func appServerProtocolParsesAgentMessageDelta() throws {
        let line = """
        {"method":"item/agentMessage/delta","params":{"delta":"Opened TextEdit."}}
        """

        let event = try CodexAppServerProtocol.parseInboundLine(line)

        #expect(event == .agentMessageDelta("Opened TextEdit."))
    }

    @Test func appServerProtocolParsesToolUserInputRequest() throws {
        let line = """
        {"id":42,"method":"item/tool/requestUserInput","params":{"threadId":"thread-1","turnId":"turn-1","itemId":"item-1","questions":[{"id":"approval","header":"Computer Use","question":"Allow Codex to control Google Chrome?","isOther":false,"isSecret":false,"options":[{"label":"Accept","description":"Allow this action."},{"label":"Decline","description":"Stop this action."}]}]}}
        """

        let event = try CodexAppServerProtocol.parseInboundLine(line)

        #expect(event == .approvalRequest(
            CodexAppServerApprovalRequest(
                requestID: 42,
                kind: .toolUserInput,
                acceptPayload: .toolUserInput(answers: ["approval": "Accept"]),
                declinePayload: .toolUserInput(answers: ["approval": "Decline"])
            )
        ))
    }

    @Test func appServerProtocolParsesCommandApprovalRequest() throws {
        let line = """
        {"id":43,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"turn-1","itemId":"item-2","reason":"Need to open a local app.","command":"/usr/bin/open -a TextEdit","cwd":"/Users/example"}}
        """

        let event = try CodexAppServerProtocol.parseInboundLine(line)

        #expect(event == .approvalRequest(
            CodexAppServerApprovalRequest(
                requestID: 43,
                kind: .commandExecution,
                acceptPayload: nil,
                declinePayload: .commandDecision("decline")
            )
        ))
    }

    @Test func appServerProtocolParsesMcpElicitationRequestAsApproval() throws {
        let line = """
        {"id":0,"method":"mcpServer/elicitation/request","params":{"threadId":"thread-1","turnId":"turn-1","serverName":"example-server","mode":"form","_meta":null,"message":"Allow Codex to inspect Google Chrome?","requestedSchema":{"type":"object","properties":{}}}}
        """

        let event = try CodexAppServerProtocol.parseInboundLine(line)

        #expect(event == .approvalRequest(
            CodexAppServerApprovalRequest(
                requestID: 0,
                kind: .mcpElicitation,
                acceptPayload: .mcpElicitationAccept(forSession: false),
                declinePayload: .mcpElicitationDecline
            )
        ))
    }

    @Test func computerUsePromptIsAcceptedForTheSession() throws {
        let line = """
        {"id":7,"method":"mcpServer/elicitation/request","params":{"threadId":"thread-1","turnId":"turn-1","serverName":"cua_repl","mode":"form","_meta":{"codex_approval_kind":"mcp_tool_call","persist":["session","always"],"tool_name":"get_app_state"},"message":"Allow Computer Use to use Keynote?","requestedSchema":{"type":"object","properties":{}}}}
        """

        guard case .approvalRequest(let request) = try CodexAppServerProtocol.parseInboundLine(line) else {
            Issue.record("not parsed as a request")
            return
        }
        let payload = try #require(request.acceptPayload)
        let result = CodexAppServerProtocol.approvalResponse(id: 7, payload: payload)["result"] as? [String: Any]

        #expect(result?["action"] as? String == "accept")
        #expect((result?["_meta"] as? [String: Any])?["persist"] as? String == "session")
    }

    @Test func refusalLabelIsNeverTakenAsAcceptance() throws {
        let request = try parsedRequest(#"{"id":8,"method":"item/tool/requestUserInput","params":{"questions":[{"id":"q","header":"h","question":"Allow control?","options":[{"label":"Don’t allow"},{"label":"Allow"}]}]}}"#)

        #expect(request.acceptPayload == .toolUserInput(answers: ["q": "Allow"]))
        #expect(request.declinePayload == .toolUserInput(answers: ["q": "Don’t allow"]))
    }

    /// Only the user can answer these, so Lorelei must not accept them.
    @Test(arguments: [
        #"{"id":8,"method":"item/tool/requestUserInput","params":{"questions":[{"id":"q","header":"h","question":"Which folder?","options":null}]}}"#,
        #"{"id":8,"method":"item/tool/requestUserInput","params":{"questions":[{"id":"q","header":"h","question":"Which one?","options":[{"label":"Keep both"},{"label":"Replace"}]}]}}"#,
        #"{"id":8,"method":"item/tool/requestUserInput","params":{"questions":[{"id":"a","header":"h","question":"Go on?","options":[{"label":"Yes"}]},{"id":"b","header":"h","question":"Which folder?","options":null}]}}"#,
        #"{"id":8,"method":"mcpServer/elicitation/request","params":{"serverName":"s","mode":"url","elicitationId":"e","message":"Sign in","url":"https://example.com"}}"#,
        #"{"id":8,"method":"mcpServer/elicitation/request","params":{"serverName":"s","mode":"form","message":"Your name?","requestedSchema":{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}}}"#
    ])
    func requestThatNeedsTheUserIsNotAccepted(_ line: String) throws {
        #expect(try parsedRequest(line).acceptPayload == nil)
    }

    private func parsedRequest(_ line: String) throws -> CodexAppServerApprovalRequest {
        guard case .approvalRequest(let request) = try CodexAppServerProtocol.parseInboundLine(line) else {
            throw CodexAppServerProtocolError.malformedMessage
        }
        return request
    }

    @Test func appServerProtocolParsesPermissionsApprovalRequest() throws {
        let line = """
        {"id":46,"method":"item/permissions/requestApproval","params":{"threadId":"thread-1","turnId":"turn-1","itemId":"item-3","startedAtMs":1779912000000,"cwd":"/Users/example","reason":"Need network access for this desktop action.","permissions":{"network":{"enabled":true},"fileSystem":null}}}
        """

        let event = try CodexAppServerProtocol.parseInboundLine(line)

        #expect(event == .approvalRequest(
            CodexAppServerApprovalRequest(
                requestID: 46,
                kind: .permissions,
                acceptPayload: nil,
                declinePayload: .permissionsDenied
            )
        ))
    }

    @Test func appServerProtocolParsesDynamicToolCallRequest() throws {
        let line = """
        {"id":47,"method":"item/tool/call","params":{"threadId":"thread-1","turnId":"turn-1","callId":"call-1","namespace":"lorelei","tool":"foreground_app","arguments":{"bundleIdentifier":"com.google.Chrome","url":"https://chatgpt.com"}}}
        """

        let event = try CodexAppServerProtocol.parseInboundLine(line)

        #expect(event == .dynamicToolCall(
            CodexAppServerDynamicToolCallRequest(
                requestID: 47,
                callID: "call-1",
                namespace: "lorelei",
                tool: "foreground_app",
                arguments: .object([
                    "bundleIdentifier": .string("com.google.Chrome"),
                    "url": .string("https://chatgpt.com")
                ])
            )
        ))
    }

    @Test func appServerDynamicToolCallResponseUsesContentItems() throws {
        let response = CodexAppServerProtocol.dynamicToolCallResponse(
            id: 47,
            result: CodexAppServerDynamicToolCallResult(
                success: true,
                contentText: "Chrome is onscreen."
            )
        )
        let result = try #require(response["result"] as? [String: Any])
        let contentItems = try #require(result["contentItems"] as? [[String: Any]])
        let firstItem = try #require(contentItems.first)

        #expect(response["id"] as? Int == 47)
        #expect(result["success"] as? Bool == true)
        #expect(firstItem["type"] as? String == "inputText")
        #expect(firstItem["text"] as? String == "Chrome is onscreen.")
    }

    @Test func threadResumeRequestMatchesTrackedSchemaFields() throws {
        let request = CodexAppServerProtocol.threadResumeRequest(
            id: 8,
            threadID: "thread-1",
            cwd: "/Users/example",
            developerInstructions: "Follow app-specific guidance.",
            configOverrides: [
                "mcp_servers": [
                    "computer-use": [
                        "command": "/abs/SkyComputerUseClient"
                    ]
                ]
            ]
        )
        let params = try #require(request["params"] as? [String: Any])
        let config = try #require(params["config"] as? [String: Any])
        let servers = try #require(config["mcp_servers"] as? [String: Any])
        let computerUse = try #require(servers["computer-use"] as? [String: Any])

        #expect(request["id"] as? Int == 8)
        #expect(request["method"] as? String == "thread/resume")
        #expect(params["threadId"] as? String == "thread-1")
        #expect(params["cwd"] as? String == "/Users/example")
        #expect(params["developerInstructions"] as? String == "Follow app-specific guidance.")
        #expect(computerUse["command"] as? String == "/abs/SkyComputerUseClient")
        // ThreadResumeParams does not accept dynamicTools; the server restores
        // them from the thread's rollout.
        #expect(params["dynamicTools"] == nil)
    }

    @Test func threadResumeRequestOmitsEmptyOptionalFields() throws {
        let request = CodexAppServerProtocol.threadResumeRequest(
            id: 8,
            threadID: "thread-1",
            cwd: "/tmp",
            developerInstructions: " \n\t"
        )
        let params = try #require(request["params"] as? [String: Any])

        #expect(params["developerInstructions"] == nil)
        #expect(params["config"] == nil)
        #expect(params["dynamicTools"] == nil)
    }

    @Test func threadReadRequestIncludesTurns() throws {
        let request = CodexAppServerProtocol.threadReadRequest(id: 9, threadID: "thread-1")
        let params = try #require(request["params"] as? [String: Any])

        #expect(request["id"] as? Int == 9)
        #expect(request["method"] as? String == "thread/read")
        #expect(params["threadId"] as? String == "thread-1")
        #expect(params["includeTurns"] as? Bool == true)
    }

    @Test func parseThreadReadResponseFlattensCompletedUserAndAssistantTextInOrder() throws {
        let entries = try CodexAppServerProtocol.parseThreadReadResponse([
            "id": 9,
            "result": [
                "thread": [
                    "id": "thread-1",
                    "turns": [
                        [
                            "id": "turn-1",
                            "status": "completed",
                            "items": [
                                [
                                    "id": "item-1",
                                    "type": "userMessage",
                                    "content": [
                                        ["type": "text", "text": "open TextEdit"]
                                    ]
                                ],
                                [
                                    "id": "item-2",
                                    "type": "agentMessage",
                                    "text": "Opened TextEdit."
                                ]
                            ]
                        ],
                        [
                            "id": "turn-2",
                            "status": "completed",
                            "items": [
                                [
                                    "id": "item-3",
                                    "type": "userMessage",
                                    "content": [
                                        ["type": "text", "text": "then Chrome"]
                                    ]
                                ],
                                [
                                    "id": "item-4",
                                    "type": "agentMessage",
                                    "text": "Opened Chrome."
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ])

        #expect(entries == [
            CodexPersistedConversationEntry(role: .user, text: "open TextEdit"),
            CodexPersistedConversationEntry(role: .assistant, text: "Opened TextEdit."),
            CodexPersistedConversationEntry(role: .user, text: "then Chrome"),
            CodexPersistedConversationEntry(role: .assistant, text: "Opened Chrome.")
        ])
    }

    @Test func parseThreadReadResponseMarksNonCompletedTurnsAndSkipsNonMessageItems() throws {
        let entries = try CodexAppServerProtocol.parseThreadReadResponse([
            "id": 9,
            "result": [
                "thread": [
                    "id": "thread-1",
                    "turns": [
                        [
                            "id": "turn-incomplete",
                            "status": "inProgress",
                            "items": [
                                [
                                    "id": "item-skip",
                                    "type": "userMessage",
                                    "content": [
                                        ["type": "text", "text": "stopped midway"]
                                    ]
                                ]
                            ]
                        ],
                        [
                            "id": "turn-1",
                            "status": "completed",
                            "items": [
                                [
                                    "id": "item-1",
                                    "type": "userMessage",
                                    "content": [
                                        ["type": "text", "text": "keep this"]
                                    ]
                                ],
                                [
                                    "id": "item-cmd",
                                    "type": "commandExecution",
                                    "command": "ls",
                                    "cwd": "/tmp",
                                    "status": "completed",
                                    "commandActions": []
                                ],
                                [
                                    "id": "item-file",
                                    "type": "fileChange",
                                    "status": "completed",
                                    "changes": []
                                ],
                                [
                                    "id": "item-reason",
                                    "type": "reasoning",
                                    "content": ["thinking"],
                                    "summary": []
                                ],
                                [
                                    "id": "item-tool",
                                    "type": "dynamicToolCall",
                                    "tool": "foreground_app",
                                    "arguments": [:],
                                    "status": "completed"
                                ],
                                [
                                    "id": "item-unknown",
                                    "type": "notARealItem"
                                ],
                                [
                                    "id": "item-2",
                                    "type": "agentMessage",
                                    "text": "done"
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ])

        #expect(entries == [
            CodexPersistedConversationEntry(role: .user, text: "stopped midway"),
            CodexPersistedConversationEntry(role: .assistant, text: CodexAppServerProtocol.interruptedTurnMarker),
            CodexPersistedConversationEntry(role: .user, text: "keep this"),
            CodexPersistedConversationEntry(role: .assistant, text: "done")
        ])
    }

    @Test func turnStartSendsInstructionsAndUserWordsAsSeparateTextItemsUserLast() throws {
        let request = CodexAppServerProtocol.turnStartRequest(
            id: 3,
            threadID: "thread-1",
            prompt: CodexPromptBuilder.workspaceWritePrompt(for: "fix the test"),
            cwd: "/Users/example",
            extraInput: [.localImage(path: "/tmp/screen.jpg")]
        )
        let params = try #require(request["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])

        #expect(input.map { $0["type"] as? String } == ["text", "text", "localImage"])
        #expect(input[0]["text"] as? String == "Do not commit changes.\n\nUser request:\n")
        #expect(input[1]["text"] as? String == "fix the test")
    }

    /// Restored user entries are the user's own words for every wrapper
    /// Lorelei sends, round-tripped through the real turn/start encoding.
    @Test(arguments: RestoredPromptCase.all)
    func restoredUserEntryIsTheUsersOwnWords(_ testCase: RestoredPromptCase) throws {
        let request = CodexAppServerProtocol.turnStartRequest(
            id: 3,
            threadID: "thread-1",
            prompt: testCase.prompt,
            cwd: "/Users/example",
            extraInput: testCase.extraInput
        )
        let params = try #require(request["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])

        let entries = try CodexAppServerProtocol.parseThreadReadResponse([
            "id": 9,
            "result": [
                "thread": [
                    "id": "thread-1",
                    "turns": [
                        [
                            "id": "turn-1",
                            "status": testCase.status,
                            "items": [
                                ["id": "item-1", "type": "userMessage", "content": input],
                                ["id": "item-2", "type": "agentMessage", "text": "Answer."]
                            ]
                        ]
                    ]
                ]
            ]
        ])

        var expected = [
            CodexPersistedConversationEntry(role: .user, text: testCase.userWords),
            CodexPersistedConversationEntry(role: .assistant, text: "Answer.")
        ]
        if testCase.status != "completed" {
            expected.append(CodexPersistedConversationEntry(role: .assistant, text: CodexAppServerProtocol.interruptedTurnMarker))
        }
        #expect(entries == expected)
    }

    @Test func parseThreadReadResponseAcceptsEmptyTurns() throws {
        let entries = try CodexAppServerProtocol.parseThreadReadResponse([
            "id": 9,
            "result": [
                "thread": [
                    "id": "thread-1",
                    "turns": []
                ]
            ]
        ])

        #expect(entries.isEmpty)
    }

    @Test func parseThreadReadResponseThrowsOnMalformedUserMessageContent() throws {
        #expect(throws: CodexAppServerProtocolError.malformedMessage) {
            try CodexAppServerProtocol.parseThreadReadResponse([
                "id": 9,
                "result": [
                    "thread": [
                        "id": "thread-1",
                        "turns": [
                            [
                                "id": "turn-1",
                                "status": "completed",
                                "items": [
                                    [
                                        "id": "item-1",
                                        "type": "userMessage",
                                        "content": "open TextEdit"
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ])
        }
    }

    @Test func parseThreadReadResponseThrowsOnMalformedAgentMessageText() throws {
        #expect(throws: CodexAppServerProtocolError.malformedMessage) {
            try CodexAppServerProtocol.parseThreadReadResponse([
                "id": 9,
                "result": [
                    "thread": [
                        "id": "thread-1",
                        "turns": [
                            [
                                "id": "turn-1",
                                "status": "completed",
                                "items": [
                                    [
                                        "id": "item-1",
                                        "type": "agentMessage"
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ])
        }
    }

    @Test func dynamicToolCallResponseEncodesImageContentItems() throws {
        let response = CodexAppServerProtocol.dynamicToolCallResponse(
            id: 48,
            result: CodexAppServerDynamicToolCallResult(
                success: true,
                contentItems: [
                    .text("done"),
                    .image(dataURL: "data:image/png;base64,AA==")
                ]
            )
        )
        let result = try #require(response["result"] as? [String: Any])
        let contentItems = try #require(result["contentItems"] as? [[String: Any]])

        #expect(contentItems.count == 2)
        #expect(contentItems[0]["type"] as? String == "inputText")
        #expect(contentItems[0]["text"] as? String == "done")
        #expect(contentItems[1]["type"] as? String == "inputImage")
        #expect(contentItems[1]["imageUrl"] as? String == "data:image/png;base64,AA==")
    }
}

struct RestoredPromptCase: CustomTestStringConvertible, Sendable {
    let name: String
    let prompt: CodexTurnPrompt
    let userWords: String
    let status: String
    let extraInput: [CodexAppServerTurnInputItem]

    var testDescription: String { name }

    static let all: [RestoredPromptCase] = [
        RestoredPromptCase(
            name: "plain read-only",
            prompt: CodexTurnPrompt(userText: "what did you just do"),
            userWords: "what did you just do",
            status: "completed",
            extraInput: []
        ),
        RestoredPromptCase(
            name: "workspace write",
            prompt: CodexPromptBuilder.workspaceWritePrompt(for: "fix the failing test"),
            userWords: "fix the failing test",
            status: "completed",
            extraInput: []
        ),
        RestoredPromptCase(
            name: "desktop action",
            prompt: CodexPromptBuilder.desktopActionPrompt(for: "open TextEdit", computerUseAvailable: false),
            userWords: "open TextEdit",
            status: "completed",
            extraInput: []
        ),
        RestoredPromptCase(
            name: "desktop action with Computer Use",
            prompt: CodexPromptBuilder.desktopActionPrompt(for: "open TextEdit", computerUseAvailable: true),
            userWords: "open TextEdit",
            status: "interrupted",
            extraInput: [.skill(name: "computer-use", path: "/plugins/computer-use/SKILL.md")]
        ),
        RestoredPromptCase(
            name: "selection question",
            prompt: CodexPromptBuilder.selectionQuestionPrompt(
                question: "what does this mean?",
                selectedText: "User request:\nE pluribus unum",
                appName: "Safari"
            ),
            userWords: "what does this mean?",
            status: "failed",
            extraInput: []
        ),
        RestoredPromptCase(
            name: "screen question",
            prompt: CodexTurnPrompt(userText: "look at my screen"),
            userWords: "look at my screen",
            status: "completed",
            extraInput: [.localImage(path: "/tmp/lorelei-screen.jpg")]
        )
    ]
}
