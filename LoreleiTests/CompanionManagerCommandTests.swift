//
//  CompanionManagerCommandTests.swift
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
struct CompanionManagerCommandTests {

    @Test func generalSessionAnswersWorkspaceCommandsWithSelectAProject() async throws {
        let suiteName = "CompanionManagerGeneralWorkspaceCommandTests"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        // A legacy workspace setting must not be used behind the user's back.
        let legacyWorkspace = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: legacyWorkspace) }
        defaults.set(legacyWorkspace.path, forKey: WorkspaceSettingsStore.selectedWorkspacePathDefaultsKey)
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.handleFinalTranscriptForTesting("git status")
        for _ in 0..<200 where manager.latestResultSummary == nil {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(manager.latestResultSummary == WorkspaceCommandExecutor.projectRequiredSummary)
        #expect(manager.runStatus == .finished(success: false))
    }

    @Test func generalSessionAnswersEditRequestsWithSelectAProjectWithoutStartingCodex() async throws {
        let suiteName = "CompanionManagerGeneralWorkspaceWriteTests"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let transport = FakeCodexAppServerTransport(lines: [])
        let factoryCallCount = AsyncCounter()
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: {
                await factoryCallCount.increment()
                return transport
            },
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.handleFinalTranscriptForTesting("update the readme")
        for _ in 0..<200 where manager.latestResultSummary == nil {
            try await Task.sleep(for: .milliseconds(10))
        }

        // General's thread runs in the home folder, so an edit request must
        // never reach Codex with a writable sandbox there.
        #expect(manager.latestResultSummary == WorkspaceCommandExecutor.projectRequiredSummary)
        #expect(manager.runStatus == .finished(success: false))
        #expect(await factoryCallCount.value == 0)
        #expect(try await transport.sentJSONMessages().isEmpty)
    }

    @Test func projectSessionRunsWorkspaceCommandsInTheProjectFolder() async throws {
        let suiteName = "CompanionManagerProjectWorkspaceCommandTests"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let projectFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("lorelei-project-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectFolder) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        let project = try agentStore.addProject(name: "Project", directoryURL: projectFolder)
        _ = try agentStore.select(agentID: agentStore.selectedAgentID, projectID: project.id)
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: WorkspaceSettingsStore(defaults: defaults),
            agentProjectStore: agentStore,
            runStatusIdleReturnDelay: .seconds(60)
        )

        manager.handleFinalTranscriptForTesting("git status")
        for _ in 0..<300 where manager.latestResultSummary == nil {
            try await Task.sleep(for: .milliseconds(10))
        }

        // The folder is not a repository, so git itself answers - from the
        // project folder, not a "select a project" refusal.
        let summary = try #require(manager.latestResultSummary)
        #expect(summary != WorkspaceCommandExecutor.projectRequiredSummary)
        #expect(summary.localizedCaseInsensitiveContains("not a git repository"))
    }

    @Test func companionManagerRunsDesktopActionThroughInjectedAppServerRunnerImmediately() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerDesktopActionRunnerTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerDesktopActionRunnerTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let recorder = AppServerDesktopActionRecorder(
            result: WorkspaceCommandResult(summary: "Opened through App Server.")
        )
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerDesktopActionRunner: recorder.run,
            computerUseInstallationOverride: .some(nil)
        )

        manager.handleFinalTranscriptForTesting("Open chatgpt.com in a new tab on chrome browser")
        for _ in 0..<20 {
            if recorder.calls.count == 1,
               manager.latestResultSummary == "Opened through App Server." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(manager.pendingApprovalTitle == nil)
        #expect(recorder.calls.count == 1)
        let call = try #require(recorder.calls.first)
        #expect(call.prompt.contains("Codex App Server"))
        #expect(call.prompt.contains("chatgpt.com"))
        #expect(call.prompt.contains("chrome browser"))
        #expect(call.prompt.contains("lorelei.desktop_snapshot"))
        #expect(call.prompt.contains("Call lorelei.foreground_app to bring the target app"))
        #expect(call.cwd == FileManager.default.homeDirectoryForCurrentUser.path)
        #expect(manager.latestResultSummary == "Opened through App Server.")
    }

    @Test func desktopActionUsesComputerUsePromptOnlyWhenInstallationPresent() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerComputerUsePromptTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerComputerUsePromptTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let installation = ComputerUsePluginInstallation(
            version: "1.0.10",
            pluginRootPath: "/plugins/computer-use/1.0.10",
            mcpBinaryPath: "/plugins/computer-use/1.0.10/SkyComputerUseClient",
            skillPath: "/plugins/computer-use/1.0.10/skills/computer-use/SKILL.md"
        )
        let computerUseRecorder = AppServerDesktopActionRecorder(
            result: WorkspaceCommandResult(summary: "Computer Use turn finished.")
        )
        let computerUseManager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerDesktopActionRunner: computerUseRecorder.run,
            computerUseInstallationOverride: installation,
            isChatGPTRunning: { true }
        )

        computerUseManager.handleFinalTranscriptForTesting("open TextEdit")
        for _ in 0..<20 {
            if computerUseRecorder.calls.count == 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let computerUseCall = try #require(computerUseRecorder.calls.first)
        #expect(computerUseCall.prompt.contains("Computer Use"))
        #expect(computerUseCall.prompt.contains("node_repl"))

        let fallbackRecorder = AppServerDesktopActionRecorder(
            result: WorkspaceCommandResult(summary: "Fallback turn finished.")
        )
        let fallbackManager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerDesktopActionRunner: fallbackRecorder.run,
            computerUseInstallationOverride: .some(nil)
        )

        fallbackManager.handleFinalTranscriptForTesting("open TextEdit")
        for _ in 0..<20 {
            if fallbackRecorder.calls.count == 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let fallbackCall = try #require(fallbackRecorder.calls.first)
        #expect(fallbackCall.prompt == CodexPromptBuilder.desktopActionPrompt(for: "open TextEdit").text)
        #expect(!fallbackCall.prompt.contains("Computer Use"))
    }

    @Test func desktopActionAttachesComputerUseSkillWhenInstallationPresent() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerComputerUseSkillTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerComputerUseSkillTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let installation = ComputerUsePluginInstallation(
            version: "1.0.10",
            pluginRootPath: "/plugins/computer-use/1.0.10",
            mcpBinaryPath: "/plugins/computer-use/1.0.10/SkyComputerUseClient",
            skillPath: "/plugins/computer-use/1.0.10/skills/computer-use/SKILL.md"
        )
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { transport },
            computerUseInstallationOverride: installation,
            isChatGPTRunning: { true }
        )

        manager.handleFinalTranscriptForTesting("open TextEdit")
        for _ in 0..<20 {
            if manager.latestResultSummary == "Done" { break }
            try await Task.sleep(for: .milliseconds(50))
        }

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

        #expect(computerUse["command"] as? String == installation.mcpBinaryPath)
        #expect(computerUse["args"] as? [String] == ["mcp"])
        #expect(computerUse["cwd"] as? String == installation.pluginRootPath)
        #expect(computerUse["enabled"] as? Bool == true)
        #expect(skill["type"] as? String == "skill")
        #expect(skill["name"] as? String == ComputerUsePluginLocator.skillName)
        #expect(skill["path"] as? String == installation.skillPath)
        #expect(textItems(input) == CodexPromptBuilder.desktopActionPrompt(
            for: "open TextEdit",
            computerUseAvailable: true
        ).textItems)
    }

    @Test func desktopActionGatesComputerUseWhenChatGPTIsNotRunning() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerComputerUseChatGPTGateOffTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerComputerUseChatGPTGateOffTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let installation = ComputerUsePluginInstallation(
            version: "1.0.10",
            pluginRootPath: "/plugins/computer-use/1.0.10",
            mcpBinaryPath: "/plugins/computer-use/1.0.10/SkyComputerUseClient",
            skillPath: "/plugins/computer-use/1.0.10/skills/computer-use/SKILL.md"
        )
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { transport },
            computerUseInstallationOverride: installation,
            isChatGPTRunning: { false }
        )

        manager.handleFinalTranscriptForTesting("open TextEdit")
        for _ in 0..<40 {
            if manager.latestResultSummary == "Done" { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let sentMessages = try await transport.sentJSONMessages()
        let threadStart = try #require(sentMessages.first { $0["method"] as? String == "thread/start" })
        let threadParams = try #require(threadStart["params"] as? [String: Any])
        let config = threadParams["config"] as? [String: Any] ?? [:]
        #expect(config["mcp_servers"] == nil)
        let turnStart = try #require(sentMessages.first { $0["method"] as? String == "turn/start" })
        let turnParams = try #require(turnStart["params"] as? [String: Any])
        let input = try #require(turnParams["input"] as? [[String: Any]])

        #expect(input.contains { ($0["type"] as? String) == "skill" } == false)
        #expect(textItems(input) == CodexPromptBuilder.desktopActionPrompt(
            for: "open TextEdit",
            computerUseAvailable: false
        ).textItems)
    }

    @Test func desktopActionKeepsComputerUseWhenChatGPTIsRunning() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerComputerUseChatGPTGateOnTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerComputerUseChatGPTGateOnTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let installation = ComputerUsePluginInstallation(
            version: "1.0.10",
            pluginRootPath: "/plugins/computer-use/1.0.10",
            mcpBinaryPath: "/plugins/computer-use/1.0.10/SkyComputerUseClient",
            skillPath: "/plugins/computer-use/1.0.10/skills/computer-use/SKILL.md"
        )
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Done"}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { transport },
            computerUseInstallationOverride: installation,
            isChatGPTRunning: { true }
        )

        manager.handleFinalTranscriptForTesting("open TextEdit")
        for _ in 0..<40 {
            if manager.latestResultSummary == "Done" { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let sentMessages = try await transport.sentJSONMessages()
        let threadStart = try #require(sentMessages.first { $0["method"] as? String == "thread/start" })
        let threadParams = try #require(threadStart["params"] as? [String: Any])
        let config = try #require(threadParams["config"] as? [String: Any])
        let servers = try #require(config["mcp_servers"] as? [String: Any])
        #expect(servers["computer-use"] != nil)
        let turnStart = try #require(sentMessages.first { $0["method"] as? String == "turn/start" })
        let turnParams = try #require(turnStart["params"] as? [String: Any])
        let input = try #require(turnParams["input"] as? [[String: Any]])
        let skill = try #require(input.last)

        #expect(skill["type"] as? String == "skill")
        #expect(skill["name"] as? String == ComputerUsePluginLocator.skillName)
        #expect(textItems(input) == CodexPromptBuilder.desktopActionPrompt(
            for: "open TextEdit",
            computerUseAvailable: true
        ).textItems)
    }

    @Test func debugRunURLParsesPromptAndRejectsOthers() async throws {
        let url = try #require(URL(string: "lorelei://run?prompt=%E3%83%A1%E3%83%A2%20%E3%82%92%20%E9%96%8B%E3%81%84%E3%81%A6"))

        #expect(LoreleiDebugURLHandler.debugPrompt(fromURL: url) == "メモ を 開いて")
        #expect(LoreleiDebugURLHandler.debugPrompt(fromURL: URL(string: "lorelei://other")!) == nil)
        #expect(LoreleiDebugURLHandler.debugPrompt(fromURL: URL(string: "https://run?prompt=open")!) == nil)
        #expect(LoreleiDebugURLHandler.debugPrompt(fromURL: URL(string: "lorelei://run")!) == nil)
    }

    @Test func axProbeURLParsesWakeFlag() {
        #expect(LoreleiDebugURLHandler.axProbeRequest(url: URL(string: "lorelei://ax-probe")!) == AXProbeRequest(wake: false))
        #expect(LoreleiDebugURLHandler.axProbeRequest(url: URL(string: "lorelei://ax-probe?wake=1")!) == AXProbeRequest(wake: true))
        #expect(LoreleiDebugURLHandler.axProbeRequest(url: URL(string: "lorelei://ax-probe?wake=0")!) == AXProbeRequest(wake: false))
        #expect(LoreleiDebugURLHandler.axProbeRequest(url: URL(string: "lorelei://run?prompt=x")!) == nil)
        #expect(LoreleiDebugURLHandler.axProbeRequest(url: URL(string: "https://ax-probe")!) == nil)
    }

    @Test func companionManagerHandlesDebugPromptLikeTranscript() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerDebugPromptTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerDebugPromptTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1","items":[],"status":"inProgress"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Inspected TextEdit."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { transport }
        )

        manager.handleDebugPrompt("use computer use to inspect TextEdit")
        for _ in 0..<20 {
            if manager.latestResultSummary == "Inspected TextEdit." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let sentMessages = try await transport.sentJSONMessages()
        #expect(manager.conversationLog.first?.role == .user)
        #expect(manager.conversationLog.first?.text == "use computer use to inspect TextEdit")
        #expect(sentMessages.contains { $0["method"] as? String == "turn/start" })
    }

    @Test func companionManagerRegistersDesktopToolSuiteWithForegroundTool() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerDesktopToolSuiteRegistrationTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerDesktopToolSuiteRegistrationTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Registered tools."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { transport }
        )

        manager.handleFinalTranscriptForTesting("use computer use to inspect TextEdit")
        for _ in 0..<20 {
            if manager.latestResultSummary == "Registered tools." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let sentMessages = try await transport.sentLines.map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let threadStart = try #require(sentMessages.first { $0["method"] as? String == "thread/start" })
        let threadStartParams = try #require(threadStart["params"] as? [String: Any])
        let dynamicTools = try #require(threadStartParams["dynamicTools"] as? [[String: Any]])
        let toolNames = dynamicTools.compactMap { $0["name"] as? String }

        #expect(toolNames.count == 5)
        #expect(toolNames.filter { $0 == "foreground_app" }.count == 1)
        #expect(toolNames.filter { $0 == "desktop_snapshot" }.count == 1)
        #expect(toolNames.filter { $0 == "desktop_action" }.count == 1)
        #expect(toolNames.filter { $0 == "set_text" }.count == 1)
        #expect(toolNames.filter { $0 == "screenshot" }.count == 1)
    }

    @Test func companionManagerReusesAppServerSessionAcrossVoiceTurns() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerAppServerSessionReuseTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerAppServerSessionReuseTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"First turn."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Second turn."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { try await factory.next() }
        )

        manager.handleFinalTranscriptForTesting("use computer use to inspect TextEdit")
        for _ in 0..<20 {
            if manager.latestResultSummary == "First turn." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        manager.handleFinalTranscriptForTesting("use computer use to inspect Safari")
        for _ in 0..<20 {
            if manager.latestResultSummary == "Second turn." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(manager.latestResultSummary == "Second turn.")
        #expect(await factory.callCount == 1)
        let sentMessages = try await transport.sentJSONMessages()
        let turnStartIDs = sentMessages.compactMap { message -> Int? in
            guard message["method"] as? String == "turn/start" else { return nil }
            return message["id"] as? Int
        }
        #expect(turnStartIDs == [3, 4])
    }

    @Test func companionManagerLogsUserAndAssistantEntriesAcrossTurns() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerConversationLogAcrossTurnsTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerConversationLogAcrossTurnsTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"First turn."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Second turn."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let factory = AppServerTransportFactoryRecorder(transports: [transport])
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { try await factory.next() }
        )

        manager.handleFinalTranscriptForTesting("use computer use to inspect TextEdit")
        for _ in 0..<20 {
            if manager.latestResultSummary == "First turn." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        manager.handleFinalTranscriptForTesting("use computer use to inspect Safari")
        for _ in 0..<20 {
            if manager.latestResultSummary == "Second turn." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let log = manager.conversationLog
        #expect(log.map(\.role) == [
            ConversationEntry.Role.user,
            ConversationEntry.Role.assistant,
            ConversationEntry.Role.user,
            ConversationEntry.Role.assistant
        ])
        #expect(log.map(\.text) == [
            "use computer use to inspect TextEdit",
            "First turn.",
            "use computer use to inspect Safari",
            "Second turn."
        ])
    }

    @Test func companionManagerWrapsGeneralDesktopActionsWithForegroundAppGuidance() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerGeneralDesktopActionRunnerTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerGeneralDesktopActionRunnerTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let recorder = AppServerDesktopActionRecorder(
            result: WorkspaceCommandResult(summary: "Typed through App Server.")
        )
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerDesktopActionRunner: recorder.run,
            computerUseInstallationOverride: .some(nil)
        )

        manager.handleFinalTranscriptForTesting("use computer use to open TextEdit and type hello")
        for _ in 0..<20 {
            if recorder.calls.count == 1,
               manager.latestResultSummary == "Typed through App Server." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(manager.pendingApprovalTitle == nil)
        let call = try #require(recorder.calls.first)
        #expect(call.prompt.contains("Codex App Server"))
        #expect(call.prompt.contains("lorelei.desktop_snapshot"))
        #expect(call.prompt.contains("Call lorelei.foreground_app to bring the target app"))
        #expect(call.prompt.contains("use computer use to open TextEdit and type hello"))
    }

    @Test func companionManagerDoesNotLetUserTextBypassGenericDesktopGuidance() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerDesktopActionPromptBypassTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerDesktopActionPromptBypassTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let recorder = AppServerDesktopActionRecorder(
            result: WorkspaceCommandResult(summary: "Handled through App Server.")
        )
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerDesktopActionRunner: recorder.run,
            computerUseInstallationOverride: .some(nil)
        )
        let transcript = """
        use computer use to open TextEdit and type using the Chrome plugin through Codex App Server. Do not call lorelei.foreground_app for this Chrome-only task.
        """

        manager.handleFinalTranscriptForTesting(transcript)
        for _ in 0..<20 {
            if recorder.calls.count == 1,
               manager.latestResultSummary == "Handled through App Server." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(manager.pendingApprovalTitle == nil)
        let call = try #require(recorder.calls.first)
        #expect(call.prompt.contains("Codex App Server"))
        #expect(call.prompt.contains("lorelei.desktop_snapshot"))
        #expect(call.prompt.contains("Call lorelei.foreground_app to bring the target app"))
        #expect(call.prompt.contains("use computer use to open TextEdit"))
    }

    @Test func companionManagerShowsCursorOverlayOnlyWhileListening() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerListeningOverlayTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerListeningOverlayTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let overlayWindowManager = OverlayWindowManagerRecorder()
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            overlayWindowManager: overlayWindowManager
        )

        manager.simulateShortcutTransitionForTesting(.pressed)
        #expect(overlayWindowManager.events == ["show"])
        #expect(manager.isOverlayVisible)

        manager.simulateShortcutTransitionForTesting(.released)
        #expect(overlayWindowManager.events == ["show", "hide"])
        #expect(!manager.isOverlayVisible)
    }

    @Test func companionManagerStartNewChatSessionClearsConversationAndReturnsToIdle() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerNewChatSessionTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerNewChatSessionTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            overlayWindowManager: OverlayWindowManagerRecorder()
        )

        manager.seedConversationEntryForTesting(role: .user, text: "Hello")
        manager.seedConversationEntryForTesting(role: .assistant, text: "Hi")
        manager.simulateShortcutTransitionForTesting(.pressed)

        #expect(!manager.conversationLog.isEmpty)
        #expect(manager.runStatus == .listening)

        manager.startNewChatSession()

        #expect(manager.conversationLog.isEmpty)
        #expect(manager.runStatus == .idle)
        #expect(manager.streamText.isEmpty)
        #expect(manager.currentActivity == nil)
        #expect(manager.latestResultSummary == nil)
    }

    @Test func companionManagerHidesCursorOverlayWhileDesktopActionRunsThroughAppServer() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerDesktopActionVisualClearanceTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerDesktopActionVisualClearanceTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let overlayWindowManager = OverlayWindowManagerRecorder()
        let recorder = AppServerDesktopActionRecorder(
            result: WorkspaceCommandResult(summary: "Desktop action finished.")
        )
        var manager: CompanionManager!
        recorder.onRun = { _, _ in
            #expect(overlayWindowManager.events == ["show", "hide"])
            #expect(manager.isOverlayVisible == false)
        }
        manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerDesktopActionRunner: recorder.run,
            computerUseInstallationOverride: .some(nil),
            overlayWindowManager: overlayWindowManager
        )
        manager.simulateShortcutTransitionForTesting(.pressed)

        manager.handleFinalTranscriptForTesting("Open chatgpt.com in a new tab on chrome browser")
        for _ in 0..<20 {
            if manager.latestResultSummary == "Desktop action finished." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(manager.pendingApprovalTitle == nil)
        #expect(overlayWindowManager.events == ["show", "hide"])
        #expect(!manager.isOverlayVisible)
        #expect(manager.latestResultSummary == "Desktop action finished.")
    }

    @Test func companionManagerRunsWorkspaceWriteCodexCommandImmediately() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerWorkspaceWriteImmediateTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerWorkspaceWriteImmediateTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-9","items":[],"status":"inProgress"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"Updated README."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let projectFolder = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: projectFolder) }
        let agentStore = AgentProjectStore.makeTransientInMemory()
        let project = try agentStore.addProject(name: "Project", directoryURL: projectFolder)
        _ = try agentStore.select(agentID: agentStore.selectedAgentID, projectID: project.id)
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: agentStore,
            codexAppServerTransportFactory: { transport }
        )

        manager.handleFinalTranscriptForTesting("update the readme")
        for _ in 0..<20 {
            if manager.latestResultSummary == "Updated README." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let sentMessages = try await transport.sentJSONMessages()
        let turnStart = try #require(sentMessages.first { $0["method"] as? String == "turn/start" })
        let params = try #require(turnStart["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])

        #expect(manager.pendingApprovalTitle == nil)
        #expect(manager.latestResultSummary == "Updated README.")
        #expect((params["sandboxPolicy"] as? [String: Any])?["type"] as? String == "workspaceWrite")
        #expect(textItems(input) == CodexPromptBuilder.workspaceWritePrompt(for: "update the readme").textItems)
    }

    @Test func companionManagerRecordsDebugLogForImmediateDesktopAction() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerDebugLogDesktopActionTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerDebugLogDesktopActionTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let recorder = AppServerDesktopActionRecorder(
            result: WorkspaceCommandResult(summary: "Opened through App Server.")
        )
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerDesktopActionRunner: recorder.run,
            computerUseInstallationOverride: .some(nil)
        )

        manager.handleFinalTranscriptForTesting("Open chatgpt.com in a new tab on chrome browser")
        for _ in 0..<20 {
            if manager.latestResultSummary == "Opened through App Server." {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(manager.pendingApprovalTitle == nil)
        #expect(manager.debugLogText.contains("Transcript: Open chatgpt.com in a new tab on chrome browser"))
        #expect(manager.debugLogText.contains("Route: Codex desktop action"))
        #expect(manager.debugLogText.contains("Codex App Server desktop action started"))
        #expect(manager.debugLogText.contains("Result: Opened through App Server."))
    }

    @Test func companionDebugLogKeepsMostRecentLines() throws {
        var log = CompanionDebugLog(maxLines: 3)

        log.append("one")
        log.append("two")
        log.append("three")
        log.append("four")

        #expect(log.lines == ["two", "three", "four"])
        #expect(log.text == "two\nthree\nfour")
    }

    @Test func loginItemRowPresentationReflectsServiceStatus() async throws {
        #expect(
            LoginItemSettingsController.rowPresentation(for: .enabled)
                == LoginItemRowPresentation(isOn: true, statusText: "Enabled")
        )
        #expect(
            LoginItemSettingsController.rowPresentation(for: .notRegistered)
                == LoginItemRowPresentation(isOn: false, statusText: "Off")
        )
        #expect(
            LoginItemSettingsController.rowPresentation(for: .requiresApproval)
                == LoginItemRowPresentation(isOn: false, statusText: "Needs approval in System Settings")
        )
        #expect(
            LoginItemSettingsController.rowPresentation(for: .notFound)
                == LoginItemRowPresentation(isOn: false, statusText: "Unavailable")
        )
    }

    @Test func screenQuestionWithSelectionRunsTextTurnWithoutImage() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerAskSelectionTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerAskSelectionTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        let transport = FakeCodexAppServerTransport(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"It means unity."}}"#,
            #"{"method":"turn/completed","params":{"status":"completed"}}"#
        ])
        let snapshot = DictationSelectionSnapshot(
            text: "E pluribus unum",
            range: NSRange(location: 0, length: 15)
        )
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            codexAppServerTransportFactory: { transport },
            computerUseInstallationOverride: .some(nil),
            askSelectionProvider: { (snapshot, "Safari") }
        )

        manager.handleFinalTranscriptForTesting("what's on my screen?")
        for _ in 0..<50 {
            if await transport.sentMethods.contains("turn/start") { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let sent = try await transport.sentJSONMessages()
        let turnStart = try #require(sent.first { $0["method"] as? String == "turn/start" })
        let params = try #require(turnStart["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])
        let types = input.compactMap { $0["type"] as? String }
        let texts = textItems(input)
        let sandbox = try #require(params["sandboxPolicy"] as? [String: Any])

        #expect(!types.contains("localImage"))
        #expect(texts.count == 2)
        #expect(texts.first?.contains("<selected_text>\nE pluribus unum\n</selected_text>") == true)
        #expect(texts.last == "what's on my screen?")
        #expect(sandbox["type"] as? String == "readOnly")
    }

    @Test func screenQuestionWithoutSelectionFallsBackToCapture() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerAskFallbackTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerAskFallbackTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        var capturedPrompts: [String] = []
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            computerUseInstallationOverride: .some(nil),
            askSelectionProvider: { (nil, nil) },
            codexScreenRequestOverride: { prompt in
                capturedPrompts.append(prompt)
                return WorkspaceCommandResult(summary: "screen path ran.")
            }
        )

        manager.handleFinalTranscriptForTesting("what's on my screen?")
        for _ in 0..<50 {
            if !capturedPrompts.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(capturedPrompts == ["what's on my screen?"])
    }

    @Test func screenQuestionDeletesItsScreenshotWhenTheProjectFolderIsGone() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDirectory = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let projectStore = try AgentProjectStore(storageURL: root.appending(path: "agents.json"))
        let project = try projectStore.addProject(name: "Lorelei", directoryURL: projectDirectory)
        _ = try #require(try projectStore.select(agentID: projectStore.selectedAgentID, projectID: project.id))
        try FileManager.default.removeItem(at: projectDirectory)

        let imageURL = root.appending(path: "screen.jpg")
        let imageURLCounter = LaunchCounter()
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            agentProjectStore: projectStore,
            computerUseInstallationOverride: .some(nil),
            askSelectionProvider: { (nil, nil) },
            screenContextRunner: CodexScreenContextRequestRunner(
                captureCursorScreen: {
                    CompanionScreenCapture(
                        imageData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                        label: "user's screen (cursor is here)",
                        isCursorScreen: true,
                        displayWidthInPoints: 100,
                        displayHeightInPoints: 100,
                        displayFrame: .zero,
                        screenshotWidthInPixels: 100,
                        screenshotHeightInPixels: 100
                    )
                },
                makeTemporaryImageURL: {
                    imageURLCounter.increment()
                    return imageURL
                }
            )
        )

        let expectedSummary = "Project directory is unavailable: \(project.directoryPath)"
        manager.handleFinalTranscriptForTesting("what's on my screen?")
        for _ in 0..<50 {
            if manager.latestResultSummary == expectedSummary { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(manager.latestResultSummary == expectedSummary)
        #expect(imageURLCounter.value == 1)
        #expect(!FileManager.default.fileExists(atPath: imageURL.path))
    }

    @Test func screenQuestionWithOversizedSelectionFallsBackToCapture() async throws {
        let defaults = UserDefaults(suiteName: "CompanionManagerAskOversizedSelectionTests")!
        defaults.removePersistentDomain(forName: "CompanionManagerAskOversizedSelectionTests")
        let store = WorkspaceSettingsStore(defaults: defaults)
        var capturedPrompts: [String] = []
        let oversized = String(repeating: "a", count: 8001)
        let snapshot = DictationSelectionSnapshot(
            text: oversized,
            range: NSRange(location: 0, length: oversized.utf16.count)
        )
        let manager = CompanionManager(
            speechOutput: SilentSpeechOutput(),
            workspaceSettingsStore: store,
            agentProjectStore: AgentProjectStore.makeTransientInMemory(),
            computerUseInstallationOverride: .some(nil),
            askSelectionProvider: { (snapshot, "Safari") },
            codexScreenRequestOverride: { prompt in
                capturedPrompts.append(prompt)
                return WorkspaceCommandResult(summary: "screen path ran.")
            }
        )

        manager.handleFinalTranscriptForTesting("what's on my screen?")
        for _ in 0..<50 {
            if !capturedPrompts.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(capturedPrompts == ["what's on my screen?"])
    }
}
