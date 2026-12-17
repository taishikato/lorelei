//
//  CodexAppServerExecutor.swift
//  Lorelei
//
//  Drives interactive desktop-control turns through Codex App Server.
//

import Foundation

enum CodexAppServerApprovalDecision: Equatable, Sendable {
    case accept
    case cancel
}

/// Runs one dynamic tool call. `isTurnCurrent` answers whether the turn
/// that made the call still owns the desktop; the handler asks it again
/// right before every desktop change, since the call can outlive its turn.
typealias CodexAppServerDynamicToolHandler = @MainActor (
    _ request: CodexAppServerDynamicToolCallRequest,
    _ isTurnCurrent: @escaping DesktopActionTurnCheck
) async -> CodexAppServerDynamicToolCallResult

struct CodexAppServerTraceEvent: Equatable, Sendable {
    nonisolated let logLine: String

    nonisolated private init(_ logLine: String) {
        self.logLine = logLine
    }

    nonisolated static func inbound(_ detail: String) -> Self {
        Self("inbound \(detail)")
    }

    nonisolated static func outbound(_ detail: String) -> Self {
        Self("outbound \(detail)")
    }

    nonisolated static func dynamicToolStarted(_ detail: String) -> Self {
        Self("dynamicToolStarted \(detail)")
    }

    nonisolated static func dynamicToolCompleted(_ detail: String) -> Self {
        Self("dynamicToolCompleted \(detail)")
    }
}

typealias CodexAppServerTraceHandler = @Sendable (_ event: CodexAppServerTraceEvent) -> Void

/// How a turn on an explicit thread target ended.
enum CodexAppServerTurnOutcome: Equatable, Sendable {
    case finished(WorkspaceCommandResult)
    /// thread/resume rejected the target's stored thread ID (for example its
    /// rollout no longer exists). No turn ran; the connection is still good,
    /// so the caller can start a fresh thread instead.
    case storedThreadUnavailable(WorkspaceCommandResult)

    var result: WorkspaceCommandResult {
        switch self {
        case .finished(let result), .storedThreadUnavailable(let result):
            return result
        }
    }
}

/// Ties one turn's server callbacks to the caller that started it.
///
/// The executor's approval and dynamic-tool handlers are shared by every
/// turn, so on their own they cannot tell a late request from an abandoned
/// turn apart from one for the turn the user is looking at. Before the
/// executor emits progress, surfaces an approval request, or runs a dynamic
/// tool, it asks `isCurrent` on the main actor. Once that answers false (or
/// the turn's task is cancelled), progress is dropped, approval requests are
/// declined without reaching the user, and dynamic tools fail without running.
nonisolated struct CodexAppServerTurnBinding {
    let isCurrent: @MainActor () -> Bool
    let onProgress: @MainActor (CodexAppServerTurnProgress) -> Void

    init(
        isCurrent: @escaping @MainActor () -> Bool,
        onProgress: @escaping @MainActor (CodexAppServerTurnProgress) -> Void = { _ in }
    ) {
        self.isCurrent = isCurrent
        self.onProgress = onProgress
    }

    static var unbound: CodexAppServerTurnBinding {
        CodexAppServerTurnBinding(isCurrent: { true })
    }
}

enum CodexAppServerSessionLifecycleEvent: Sendable {
    case started
    case reused
    case reset

    var logLine: String {
        switch self {
        case .started:
            return "session started"
        case .reused:
            return "session reused"
        case .reset:
            return "session reset"
        }
    }
}

typealias CodexAppServerSessionLifecycleHandler = @Sendable (_ event: CodexAppServerSessionLifecycleEvent) -> Void

final class CodexAppServerTraceBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maxLines: Int
    nonisolated(unsafe) private var lines: [String] = []

    init(maxLines: Int = 30) {
        self.maxLines = maxLines
    }

    nonisolated func record(_ event: CodexAppServerTraceEvent) {
        lock.lock()
        defer { lock.unlock() }

        lines.append(event.logLine)
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
    }

    nonisolated func diagnosticSuffix() -> String {
        lock.lock()
        defer { lock.unlock() }

        guard !lines.isEmpty else { return "" }
        return "\n\nTrace:\n" + lines.joined(separator: "\n")
    }
}

// The app target defaults to MainActor isolation. Swift 6.4 (Xcode 27) then
// rejects the test actors' conformance unless the protocol is nonisolated,
// while the Swift in Xcode 26.6, used by CI, rejects those actors when it is.
#if compiler(>=6.4)
nonisolated protocol CodexAppServerTransporting: Sendable {
    func send(line: String) async throws
    func nextLine() async throws -> String?
    func terminate() async
}
#else
protocol CodexAppServerTransporting: Sendable {
    func send(line: String) async throws
    func nextLine() async throws -> String?
    func terminate() async
}
#endif

enum CodexAppServerLaunch {
    static func make(
        codexExecutableURL: URL,
        fileManager: FileManager = .default
    ) -> (executableURL: URL, arguments: [String]) {
        CodexExecutor.makeLaunchCommand(
            codexExecutableURL: codexExecutableURL,
            codexArguments: ["app-server"],
            fileManager: fileManager
        )
    }
}

actor CodexAppServerSessionStore {
    /// Whether codex's answer to thread/resume says the thread cannot be
    /// resumed at all. codex-cli 0.178.0 answers a missing thread with
    /// -32600 'no rollout found for thread id …' and a malformed id with
    /// -32600 'invalid session id: …'. Matching the wording as well as the
    /// code keeps other -32600 answers, such as a thread still closing,
    /// from costing the user their conversation.
    static func saysThreadIsGone(code: Int?, message: String) -> Bool {
        code == -32600 && (
            message.hasPrefix("no rollout found for thread id")
                || message.hasPrefix("invalid session id")
        )
    }

    struct LiveConnection {
        let transport: CodexAppServerTransporting
        let connectionToken: Int
    }

    struct LiveThread {
        let id: String
        let cwd: String
    }

    typealias TraceRecorder = @Sendable (CodexAppServerTraceEvent, CodexAppServerTraceBuffer) -> Void

    private let makeTransport: () async throws -> CodexAppServerTransporting
    private let onLifecycleEvent: CodexAppServerSessionLifecycleHandler
    private var currentTransport: CodexAppServerTransporting?
    private var currentConnectionToken = 0
    private var liveConnection: LiveConnection?
    private var liveThread: LiveThread?
    private var nextID = 1
    /// Requests sent outside an operation (steers, interrupts) whose answer
    /// a turn's loop reads. Request IDs restart with every connection, so
    /// these are forgotten with it: an old ID must never claim a new
    /// connection's answer.
    private var trackedRequests: [Int: CodexAppServerTrackedRequest] = [:]

    init(
        makeTransport: @escaping () async throws -> CodexAppServerTransporting,
        onLifecycleEvent: @escaping CodexAppServerSessionLifecycleHandler = { _ in }
    ) {
        self.makeTransport = makeTransport
        self.onLifecycleEvent = onLifecycleEvent
    }

    var hasLiveConnection: Bool {
        liveConnection != nil
    }

    /// Returns the live connection, starting one if there is none.
    ///
    /// `adoptConnection` learns the connection's token before anything is
    /// sent on it, even before its transport exists, and can refuse it.
    func ensureConnection(
        traceBuffer: CodexAppServerTraceBuffer,
        recordTrace: TraceRecorder,
        onTransportReady: @Sendable (CodexAppServerTransporting) -> Void,
        adoptConnection: @Sendable (Int) -> Bool = { _ in true }
    ) async throws -> LiveConnection {
        if let liveConnection {
            guard adoptConnection(liveConnection.connectionToken) else {
                throw CodexAppServerSessionStoreError.sessionInvalidated
            }
            onTransportReady(liveConnection.transport)
            onLifecycleEvent(.reused)
            return liveConnection
        }

        if let currentTransport {
            await currentTransport.terminate()
            onLifecycleEvent(.reset)
        }
        currentTransport = nil
        liveConnection = nil
        liveThread = nil
        currentConnectionToken += 1
        nextID = 1
        trackedRequests.removeAll()
        let connectionToken = currentConnectionToken
        guard adoptConnection(connectionToken) else {
            throw CodexAppServerSessionStoreError.sessionInvalidated
        }

        let transport: CodexAppServerTransporting
        do {
            transport = try await makeTransport()
        } catch {
            throw CodexAppServerSessionStoreError.transportStartFailed(error.localizedDescription)
        }
        // Invalidated while the transport started (Stop, or a read's
        // timeout): never adopt it.
        guard currentConnectionToken == connectionToken else {
            await transport.terminate()
            throw CodexAppServerSessionStoreError.sessionInvalidated
        }
        currentTransport = transport
        onTransportReady(transport)

        do {
            return try await initialize(
                transport,
                connectionToken: connectionToken,
                traceBuffer: traceBuffer,
                recordTrace: recordTrace
            )
        } catch {
            // Lorelei itself cut the connection while codex started (Stop,
            // or a read's timeout). Report that, not whatever the dying
            // process produced, so callers can tell it from a broken codex.
            try ensureConnectionIsCurrent(connectionToken)
            throw error
        }
    }

    private func initialize(
        _ transport: CodexAppServerTransporting,
        connectionToken: Int,
        traceBuffer: CodexAppServerTraceBuffer,
        recordTrace: TraceRecorder
    ) async throws -> LiveConnection {
        let initializeID = takeNextRequestID()
        try await send(
            CodexAppServerProtocol.initializeRequest(id: initializeID),
            to: transport,
            traceBuffer: traceBuffer,
            recordTrace: recordTrace
        )
        try ensureConnectionIsCurrent(connectionToken)

        while let line = try await transport.nextLine() {
            try ensureConnectionIsCurrent(connectionToken)
            let event = try await CodexAppServerProtocol.parseInboundLine(line)
            recordTrace(.inbound(codexAppServerTraceDetail(for: event)), traceBuffer)
            switch event {
            case .response(let requestID) where requestID == initializeID:
                try await send(
                    CodexAppServerProtocol.initializedNotification(),
                    to: transport,
                    traceBuffer: traceBuffer,
                    recordTrace: recordTrace
                )
                try ensureConnectionIsCurrent(connectionToken)
                let connection = LiveConnection(
                    transport: transport,
                    connectionToken: connectionToken
                )
                liveConnection = connection
                onLifecycleEvent(.started)
                return connection
            case .unsupportedServerRequest(_, let method):
                throw CodexAppServerSessionStoreError.unsupportedClientMethod(method)
            case .error(_, let message, _):
                throw CodexAppServerSessionStoreError.serverError(message)
            case .ignored:
                break
            default:
                break
            }
        }

        throw CodexAppServerSessionStoreError.closedBeforeInitialize
    }

    func compatibleThreadID(for cwd: String) -> String? {
        guard let liveThread, liveThread.cwd == cwd else {
            return nil
        }
        return liveThread.id
    }

    func selectThread(
        target: CodexAppServerThreadTarget,
        dynamicTools: [CodexAppServerDynamicToolSpec],
        configOverrides: [String: Any],
        traceBuffer: CodexAppServerTraceBuffer,
        recordTrace: TraceRecorder,
        onTransportReady: @Sendable (CodexAppServerTransporting) -> Void
    ) async throws -> (connection: LiveConnection, threadID: String) {
        let connection = try await ensureConnection(
            traceBuffer: traceBuffer,
            recordTrace: recordTrace,
            onTransportReady: onTransportReady
        )

        if let liveThread,
           liveThread.id == target.threadID,
           liveThread.cwd == target.cwd {
            return (connection, liveThread.id)
        }

        let requestID = takeNextRequestID()
        let request: [String: Any]
        if let threadID = target.threadID {
            request = CodexAppServerProtocol.threadResumeRequest(
                id: requestID,
                threadID: threadID,
                cwd: target.cwd,
                developerInstructions: target.developerInstructions,
                configOverrides: configOverrides
            )
        } else {
            request = CodexAppServerProtocol.threadStartRequest(
                id: requestID,
                cwd: target.cwd,
                dynamicTools: dynamicTools,
                developerInstructions: target.developerInstructions,
                configOverrides: configOverrides
            )
        }

        try await send(
            request,
            to: connection.transport,
            traceBuffer: traceBuffer,
            recordTrace: recordTrace
        )
        try ensureConnectionIsCurrent(connection.connectionToken)

        while let line = try await connection.transport.nextLine() {
            try ensureConnectionIsCurrent(connection.connectionToken)
            let event = try await CodexAppServerProtocol.parseInboundLine(line)
            recordTrace(.inbound(codexAppServerTraceDetail(for: event)), traceBuffer)
            switch event {
            case .threadStarted(let startedRequestID, let threadID) where startedRequestID == requestID:
                liveThread = LiveThread(id: threadID, cwd: target.cwd)
                return (connection, threadID)
            case .unsupportedServerRequest(_, let method):
                throw CodexAppServerSessionStoreError.unsupportedClientMethod(method)
            case .error(let errorRequestID, let message, let code) where errorRequestID == requestID:
                // Only codex saying this very thread/resume names no thread
                // means the stored thread is gone. Any other error keeps it,
                // so the next turn tries it again - including -32600 'thread
                // … is closing; retry thread/resume', an internal error, or
                // an id-less notification below.
                if target.threadID != nil, Self.saysThreadIsGone(code: code, message: message) {
                    throw CodexAppServerSessionStoreError.threadResumeRejected(message)
                }
                throw CodexAppServerSessionStoreError.recoverableThreadError(message)
            case .error(nil, let message, _):
                throw CodexAppServerSessionStoreError.recoverableThreadError(message)
            case .ignored:
                break
            default:
                break
            }
        }

        throw CodexAppServerSessionStoreError.closedBeforeThreadStart
    }

    func readConversation(
        target: CodexAppServerThreadTarget,
        traceBuffer: CodexAppServerTraceBuffer,
        recordTrace: TraceRecorder,
        onTransportReady: @Sendable (CodexAppServerTransporting) -> Void,
        adoptConnection: @Sendable (Int) -> Bool
    ) async throws -> [CodexPersistedConversationEntry] {
        // The connection the read uses, learned before anything is sent on
        // it - even while codex still starts.
        let readConnection = CodexAppServerAdoptedConnection()
        do {
            let connection = try await ensureConnection(
                traceBuffer: traceBuffer,
                recordTrace: recordTrace,
                onTransportReady: onTransportReady,
                adoptConnection: { token in
                    guard adoptConnection(token) else {
                        return false
                    }
                    readConnection.token = token
                    return true
                }
            )
            return try await readConversation(
                target: target,
                on: connection,
                traceBuffer: traceBuffer,
                recordTrace: recordTrace
            )
        } catch {
            // Lorelei itself cut this connection while the read waited, at
            // any step from codex's start to the answer (for example Stop).
            // Report that, not whatever the dying connection produced, so
            // the caller can tell it from a broken thread.
            if let token = readConnection.token, currentConnectionToken != token {
                throw CodexAppServerSessionStoreError.sessionInvalidated
            }
            throw error
        }
    }

    private func readConversation(
        target: CodexAppServerThreadTarget,
        on connection: LiveConnection,
        traceBuffer: CodexAppServerTraceBuffer,
        recordTrace: TraceRecorder
    ) async throws -> [CodexPersistedConversationEntry] {
        guard let threadID = target.threadID ?? compatibleThreadID(for: target.cwd) else {
            throw CodexAppServerSessionStoreError.recoverableThreadError(
                "Codex App Server did not start a thread."
            )
        }

        let requestID = takeNextRequestID()
        try await send(
            CodexAppServerProtocol.threadReadRequest(id: requestID, threadID: threadID),
            to: connection.transport,
            traceBuffer: traceBuffer,
            recordTrace: recordTrace
        )
        try ensureConnectionIsCurrent(connection.connectionToken)

        while let line = try await connection.transport.nextLine() {
            try ensureConnectionIsCurrent(connection.connectionToken)
            if let object = try jsonObject(from: line),
               let id = object["id"] as? Int,
               id == requestID {
                let event = try await CodexAppServerProtocol.parseInboundLine(line)
                recordTrace(.inbound(codexAppServerTraceDetail(for: event)), traceBuffer)
                if case .error(_, let message, _) = event {
                    throw CodexAppServerSessionStoreError.recoverableThreadError(message)
                }
                return try CodexAppServerProtocol.parseThreadReadResponse(object)
            }

            let event = try await CodexAppServerProtocol.parseInboundLine(line)
            recordTrace(.inbound(codexAppServerTraceDetail(for: event)), traceBuffer)
            switch event {
            case .unsupportedServerRequest(_, let method):
                throw CodexAppServerSessionStoreError.unsupportedClientMethod(method)
            case .error(nil, let message, _):
                throw CodexAppServerSessionStoreError.recoverableThreadError(message)
            case .error:
                // A late answer to another request (for example a repeated
                // turn/interrupt after Stop) says nothing about this read.
                break
            default:
                break
            }
        }

        throw CodexAppServerSessionStoreError.closedBeforeThreadStart
    }

    func nextRequestID() -> Int {
        takeNextRequestID()
    }

    func reserveRequestID(tracking kind: CodexAppServerTrackedRequest) -> Int {
        let requestID = takeNextRequestID()
        trackedRequests[requestID] = kind
        return requestID
    }

    func forgetTrackedRequest(_ requestID: Int) {
        trackedRequests[requestID] = nil
    }

    /// The tracked request an answer belongs to, if any; it is answered now.
    func takeTrackedRequest(_ requestID: Int) -> CodexAppServerTrackedRequest? {
        trackedRequests.removeValue(forKey: requestID)
    }

    func invalidate() async {
        await invalidateCurrentConnection(onlyIfToken: currentConnectionToken)
    }

    func invalidate(onlyIfToken connectionToken: Int) async {
        await invalidateCurrentConnection(onlyIfToken: connectionToken)
    }

    /// For a turn's timeout. The turn holds the operation gate, so the
    /// current connection is the turn's.
    func invalidateCurrentConnectionForTimeout() async {
        guard currentTransport != nil else {
            return
        }
        await invalidate(onlyIfToken: currentConnectionToken)
    }

    private func invalidateCurrentConnection(onlyIfToken connectionToken: Int) async {
        guard currentConnectionToken == connectionToken else {
            return
        }

        // Retire the connection before terminating its transport. An
        // operation that fails because the transport closed then always
        // sees that Lorelei invalidated it, and nothing reuses the
        // connection while it shuts down.
        let transport = currentTransport
        let hadConnection = transport != nil || liveConnection != nil
        currentTransport = nil
        liveConnection = nil
        liveThread = nil
        currentConnectionToken += 1
        nextID = 1
        trackedRequests.removeAll()
        if let transport {
            await transport.terminate()
        }
        if hadConnection {
            onLifecycleEvent(.reset)
        }
    }

    private func takeNextRequestID() -> Int {
        let requestID = nextID
        nextID += 1
        return requestID
    }

    private func ensureConnectionIsCurrent(_ connectionToken: Int) throws {
        guard currentConnectionToken == connectionToken else {
            throw CodexAppServerSessionStoreError.sessionInvalidated
        }
    }

    private func send(
        _ message: [String: Any],
        to transport: CodexAppServerTransporting,
        traceBuffer: CodexAppServerTraceBuffer,
        recordTrace: TraceRecorder
    ) async throws {
        try await transport.send(line: CodexAppServerProtocol.encodeLine(message))
        recordTrace(.outbound(codexAppServerTraceDetail(forOutboundMessage: message)), traceBuffer)
    }

    private func jsonObject(from line: String) throws -> [String: Any]? {
        guard let data = line.data(using: .utf8) else {
            return nil
        }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

private enum CodexAppServerSessionStoreError: Error, LocalizedError {
    case closedBeforeInitialize
    case closedBeforeThreadStart
    case sessionInvalidated
    case serverError(String)
    case recoverableThreadError(String)
    case threadResumeRejected(String)
    case transportStartFailed(String)
    case unsupportedClientMethod(String)

    var errorDescription: String? {
        switch self {
        case .closedBeforeInitialize:
            return "Codex App Server closed before initialize completed."
        case .closedBeforeThreadStart:
            return "Codex App Server did not start a thread."
        case .sessionInvalidated:
            return "Codex App Server session was invalidated."
        case .serverError(let message):
            return "Codex App Server error: \(message)"
        case .recoverableThreadError(let message), .threadResumeRejected(let message):
            return "Codex App Server error: \(message)"
        case .transportStartFailed(let message):
            return "Codex App Server failed to start: \(message)"
        case .unsupportedClientMethod(let method):
            return "Codex App Server requested unsupported client method: \(method)"
        }
    }
}

private struct CodexAppServerTurnAttemptResult {
    let outcome: CodexAppServerTurnOutcome
    let shouldRetryDeadSession: Bool

    static func finished(_ commandResult: WorkspaceCommandResult) -> Self {
        Self(outcome: .finished(commandResult), shouldRetryDeadSession: false)
    }

    static func retry(_ commandResult: WorkspaceCommandResult) -> Self {
        Self(outcome: .finished(commandResult), shouldRetryDeadSession: true)
    }

    static func storedThreadUnavailable(_ commandResult: WorkspaceCommandResult) -> Self {
        Self(outcome: .storedThreadUnavailable(commandResult), shouldRetryDeadSession: false)
    }
}

nonisolated enum CodexAppServerTrackedRequest: Sendable {
    case steer
    /// Stop can send one more than once, and codex may answer a late one
    /// with an error; that answer is not a reason to drop the connection.
    case interrupt
}

/// Serializes turns and conversation reads on the one shared connection.
///
/// Waiting is cancellable: a cancelled waiter leaves the queue and gets
/// `false`. A waiter that is granted the gate at the same moment it is
/// cancelled still gets `true` and owns the gate, so every caller that gets
/// `true` must call `release()` exactly once.
private actor CodexAppServerOperationGate {
    private var isHeld = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    func acquire() async -> Bool {
        guard !Task.isCancelled else {
            return false
        }
        if !isHeld {
            isHeld = true
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Runs on the actor before it suspends, so a cancellation
                // that already happened is seen here, and a later one finds
                // this waiter in the queue.
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                waiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.dropWaiter(waiterID) }
        }
    }

    func release() {
        guard !waiters.isEmpty else {
            isHeld = false
            return
        }
        waiters.removeFirst().continuation.resume(returning: true)
    }

    private func dropWaiter(_ waiterID: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

enum CodexAppServerConversationReadError: Error, LocalizedError, Equatable {
    case timedOut
    /// Lorelei itself cut the read's connection, for example because the
    /// user pressed Stop. The stored conversation is fine; read it again
    /// later.
    case interrupted

    var errorDescription: String? {
        switch self {
        case .timedOut:
            return "Codex App Server did not return the conversation in time."
        case .interrupted:
            return "The conversation read was interrupted."
        }
    }
}

final class CodexAppServerExecutor {
    private let turnTimeoutSeconds: TimeInterval
    private let conversationReadTimeoutSeconds: TimeInterval
    private let timeoutInterruptGraceSeconds: TimeInterval
    private let timeoutSleep: @Sendable (TimeInterval) async throws -> Void
    private let sessionStore: CodexAppServerSessionStore
    private let operationGate = CodexAppServerOperationGate()
    private let dynamicToolSpecsResolver: () -> [CodexAppServerDynamicToolSpec]
    private let developerInstructionsResolver: @Sendable (String) -> String?
    private let configOverridesResolver: @Sendable () -> [String: Any]
    private let dynamicToolHandler: CodexAppServerDynamicToolHandler
    private let traceHandler: CodexAppServerTraceHandler
    private let progressHandler: CodexAppServerTurnProgressHandler
    private let onTransportReady: @Sendable (CodexAppServerTransporting) -> Void
    /// Called once a conversation read's timeout fired and finished acting,
    /// whether it cut the read's connection or found the read already over.
    private let onConversationReadTimeoutActed: @Sendable () async -> Void
    private let approvalHandler: (CodexAppServerApprovalRequest) async -> CodexAppServerApprovalDecision

    init(
        turnTimeoutSeconds: TimeInterval = 300,
        conversationReadTimeoutSeconds: TimeInterval = 20,
        timeoutInterruptGraceSeconds: TimeInterval = 5,
        timeoutSleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        },
        makeTransport: @escaping () async throws -> CodexAppServerTransporting = {
            try await CodexAppServerStdioTransport.make()
        },
        dynamicToolSpecsResolver: @escaping () -> [CodexAppServerDynamicToolSpec] = { [] },
        developerInstructionsResolver: @escaping @Sendable (String) -> String? = { _ in nil },
        configOverridesResolver: @escaping @Sendable () -> [String: Any] = { [:] },
        dynamicToolHandler: @escaping CodexAppServerDynamicToolHandler = { request, _ in
            CodexAppServerDynamicToolCallResult(
                success: false,
                contentText: "Unsupported dynamic tool: \(request.namespace.map { "\($0)." } ?? "")\(request.tool)"
            )
        },
        traceHandler: @escaping CodexAppServerTraceHandler = { _ in },
        progressHandler: @escaping CodexAppServerTurnProgressHandler = { _ in },
        onTransportReady: @escaping @Sendable (CodexAppServerTransporting) -> Void = { _ in },
        onSessionLifecycleEvent: @escaping CodexAppServerSessionLifecycleHandler = { _ in },
        onConversationReadTimeoutActed: @escaping @Sendable () async -> Void = {},
        approvalHandler: @escaping (CodexAppServerApprovalRequest) async -> CodexAppServerApprovalDecision
    ) {
        self.turnTimeoutSeconds = turnTimeoutSeconds
        self.conversationReadTimeoutSeconds = conversationReadTimeoutSeconds
        self.timeoutInterruptGraceSeconds = timeoutInterruptGraceSeconds
        self.timeoutSleep = timeoutSleep
        self.sessionStore = CodexAppServerSessionStore(
            makeTransport: makeTransport,
            onLifecycleEvent: onSessionLifecycleEvent
        )
        self.dynamicToolSpecsResolver = dynamicToolSpecsResolver
        self.developerInstructionsResolver = developerInstructionsResolver
        self.configOverridesResolver = configOverridesResolver
        self.dynamicToolHandler = dynamicToolHandler
        self.traceHandler = traceHandler
        self.progressHandler = progressHandler
        self.onTransportReady = onTransportReady
        self.onConversationReadTimeoutActed = onConversationReadTimeoutActed
        self.approvalHandler = approvalHandler
    }

#if DEBUG
    var defaultedTurnTimeoutSecondsForTesting: TimeInterval {
        turnTimeoutSeconds
    }
#endif

    func runTurn(
        prompt: String,
        cwd: String,
        sandboxPolicy: String? = nil,
        turnTimeoutOverrideSeconds: TimeInterval? = nil,
        extraInput: [CodexAppServerTurnInputItem] = [],
        removeLocalImageInputsAfterRun: Bool = false
    ) async -> WorkspaceCommandResult {
        let threadID = await sessionStore.compatibleThreadID(for: cwd)
        let target = CodexAppServerThreadTarget(
            threadID: threadID,
            cwd: cwd,
            developerInstructions: threadID == nil ? developerInstructionsResolver(cwd) : nil
        )
        return await runTurn(
            prompt: CodexTurnPrompt(userText: prompt),
            target: target,
            dynamicTools: dynamicToolSpecsResolver(),
            sandboxPolicy: sandboxPolicy,
            turnTimeoutOverrideSeconds: turnTimeoutOverrideSeconds,
            extraInput: extraInput,
            removeLocalImageInputsAfterRun: removeLocalImageInputsAfterRun
        ).result
    }

    func runTurn(
        prompt: CodexTurnPrompt,
        target: CodexAppServerThreadTarget,
        dynamicTools: [CodexAppServerDynamicToolSpec],
        sandboxPolicy: String? = nil,
        turnTimeoutOverrideSeconds: TimeInterval? = nil,
        extraInput: [CodexAppServerTurnInputItem] = [],
        removeLocalImageInputsAfterRun: Bool = false,
        binding: CodexAppServerTurnBinding = .unbound,
        onThreadStarted: @escaping @MainActor (String) -> Void = { _ in }
    ) async -> CodexAppServerTurnOutcome {
        defer {
            if removeLocalImageInputsAfterRun {
                for item in extraInput {
                    if case .localImage(let path) = item {
                        try? FileManager.default.removeItem(atPath: path)
                    }
                }
            }
        }

        guard await operationGate.acquire() else {
            emitProgress(.turnEnded, binding: binding)
            return .finished(Self.cancelledResult)
        }
        if isAbandoned(binding) {
            await operationGate.release()
            emitProgress(.turnEnded, binding: binding)
            return .finished(Self.cancelledResult)
        }
        let effectiveTurnTimeoutSeconds = turnTimeoutOverrideSeconds ?? turnTimeoutSeconds
        let outcome: CodexAppServerTurnOutcome
        if effectiveTurnTimeoutSeconds <= 0 {
            outcome = .finished(WorkspaceCommandResult(summary: "Codex App Server command timed out.", status: .failed))
        } else {
            let traceBuffer = CodexAppServerTraceBuffer()
            var lastFailure: CodexAppServerTurnOutcome?
            var finished: CodexAppServerTurnOutcome?
            for attempt in 0..<2 {
                // A turn abandoned while its first attempt died must not
                // start a new codex and send its prompt again.
                if attempt > 0, isAbandoned(binding) {
                    finished = .finished(Self.cancelledResult)
                    break
                }
                let result = await runTurnAttempt(
                    prompt: prompt,
                    target: target,
                    dynamicTools: dynamicTools,
                    sandboxPolicy: sandboxPolicy,
                    extraInput: extraInput,
                    turnTimeoutSeconds: effectiveTurnTimeoutSeconds,
                    traceBuffer: traceBuffer,
                    allowDeadSessionRetry: attempt == 0,
                    onThreadStarted: onThreadStarted,
                    binding: binding
                )
                if result.shouldRetryDeadSession {
                    await sessionStore.invalidate()
                    lastFailure = result.outcome
                    continue
                }
                finished = result.outcome
                break
            }
            outcome = finished
                ?? lastFailure
                ?? .finished(WorkspaceCommandResult(summary: "Codex App Server failed.", status: .failed))
        }
        emitProgress(.turnEnded, binding: binding)
        await operationGate.release()
        return outcome
    }

    /// Reads a stored thread's conversation.
    ///
    /// Bounded by `conversationReadTimeoutSeconds`: a codex that is alive but
    /// silent would otherwise hold the operation gate, and with it every later
    /// turn, forever. On timeout the read's own connection is invalidated,
    /// which ends the pending read; a connection still starting is refused
    /// once its transport exists. A timeout that fires after the read ended
    /// does nothing.
    func loadConversation(
        target: CodexAppServerThreadTarget
    ) async throws -> [CodexPersistedConversationEntry] {
        guard await operationGate.acquire() else {
            throw CancellationError()
        }
        if Task.isCancelled {
            await operationGate.release()
            throw CancellationError()
        }
        let deadline = CodexAppServerReadDeadline()
        let timeoutTask = Task { [
            conversationReadTimeoutSeconds,
            timeoutSleep,
            deadline,
            sessionStore,
            onConversationReadTimeoutActed
        ] in
            do {
                try await timeoutSleep(conversationReadTimeoutSeconds)
            } catch {
                return
            }
            if let connectionToken = deadline.expire() {
                await sessionStore.invalidate(onlyIfToken: connectionToken)
            }
            await onConversationReadTimeoutActed()
        }
        defer { timeoutTask.cancel() }
        let traceBuffer = CodexAppServerTraceBuffer()
        do {
            let conversation = try await sessionStore.readConversation(
                target: target,
                traceBuffer: traceBuffer,
                recordTrace: { [traceHandler] event, traceBuffer in
                    traceBuffer.record(event)
                    traceHandler(event)
                },
                onTransportReady: onTransportReady,
                adoptConnection: { deadline.adopt($0) }
            )
            deadline.finish()
            timeoutTask.cancel()
            await operationGate.release()
            return conversation
        } catch {
            deadline.finish()
            timeoutTask.cancel()
            await operationGate.release()
            if deadline.didExpire {
                throw CodexAppServerConversationReadError.timedOut
            }
            if case .sessionInvalidated? = error as? CodexAppServerSessionStoreError {
                throw CodexAppServerConversationReadError.interrupted
            }
            throw error
        }
    }

    func runDesktopAction(
        prompt: String,
        cwd: String,
        extraInput: [CodexAppServerTurnInputItem] = []
    ) async -> WorkspaceCommandResult {
        await runTurn(prompt: prompt, cwd: cwd, sandboxPolicy: "readOnly", extraInput: extraInput)
    }

    func runComputerUse(prompt: String, cwd: String) async -> WorkspaceCommandResult {
        await runDesktopAction(prompt: prompt, cwd: cwd)
    }

    func invalidateSession() async {
        await sessionStore.invalidate()
    }

    func reserveSteerRequestID() async -> Int {
        await sessionStore.reserveRequestID(tracking: .steer)
    }

    /// For a reserved steer that is never sent.
    func forgetSteerRequestID(_ requestID: Int) async {
        await sessionStore.forgetTrackedRequest(requestID)
    }

    /// A request ID for turn/interrupt. An error answering it is ignored
    /// instead of ending the session.
    func reserveInterruptRequestID() async -> Int {
        await sessionStore.reserveRequestID(tracking: .interrupt)
    }

    func sendSteerRequest(
        id requestID: Int,
        threadID: String,
        expectedTurnID: String,
        prompt: String,
        transport: CodexAppServerTransporting
    ) async throws {
        do {
            try await send(
                CodexAppServerProtocol.turnSteerRequest(
                    id: requestID,
                    threadID: threadID,
                    expectedTurnID: expectedTurnID,
                    prompt: prompt
                ),
                to: transport,
                traceBuffer: CodexAppServerTraceBuffer()
            )
        } catch {
            await sessionStore.forgetTrackedRequest(requestID)
            throw error
        }
    }

    func sendInterruptRequest(
        id requestID: Int,
        threadID: String,
        turnID: String,
        transport: CodexAppServerTransporting
    ) async throws {
        try await send(
            CodexAppServerProtocol.turnInterruptRequest(
                id: requestID,
                threadID: threadID,
                turnID: turnID
            ),
            to: transport,
            traceBuffer: CodexAppServerTraceBuffer()
        )
    }

    private func runTurnAttempt(
        prompt: CodexTurnPrompt,
        target: CodexAppServerThreadTarget,
        dynamicTools: [CodexAppServerDynamicToolSpec],
        sandboxPolicy: String?,
        extraInput: [CodexAppServerTurnInputItem],
        turnTimeoutSeconds: TimeInterval,
        traceBuffer: CodexAppServerTraceBuffer,
        allowDeadSessionRetry: Bool,
        onThreadStarted: @escaping @MainActor (String) -> Void,
        binding: CodexAppServerTurnBinding
    ) async -> CodexAppServerTurnAttemptResult {
        let timeoutState = CodexAppServerTimeoutState()
        let timeoutTask = Task { [
            turnTimeoutSeconds,
            timeoutInterruptGraceSeconds,
            sessionStore,
            timeoutSleep,
            timeoutState,
            traceBuffer,
            traceHandler
        ] in
            do {
                try await timeoutSleep(turnTimeoutSeconds)
            } catch {
                return
            }
            await timeoutState.markTimedOut()
            guard let activeTurn = await timeoutState.activeTurn else {
                await sessionStore.invalidateCurrentConnectionForTimeout()
                return
            }

            do {
                let requestID = await sessionStore.nextRequestID()
                let message = CodexAppServerProtocol.turnInterruptRequest(
                    id: requestID,
                    threadID: activeTurn.threadID,
                    turnID: activeTurn.turnID
                )
                try await activeTurn.transport.send(line: CodexAppServerProtocol.encodeLine(message))
                traceBuffer.record(.outbound(codexAppServerTraceDetail(forOutboundMessage: message)))
                traceHandler(.outbound(codexAppServerTraceDetail(forOutboundMessage: message)))
            } catch {
                await sessionStore.invalidate(onlyIfToken: activeTurn.connectionToken)
                return
            }

            do {
                try await timeoutSleep(timeoutInterruptGraceSeconds)
            } catch {
                return
            }

            if await timeoutState.didTimeOut {
                await sessionStore.invalidate(onlyIfToken: activeTurn.connectionToken)
            }
        }
        defer { timeoutTask.cancel() }

        var isWaitingOnApproval = false
        var didReceiveTurnEvent = false

        do {
            let (connection, threadID) = try await sessionStore.selectThread(
                target: target,
                dynamicTools: dynamicTools,
                configOverrides: configOverridesResolver(),
                traceBuffer: traceBuffer,
                recordTrace: { [traceHandler] event, traceBuffer in
                    traceBuffer.record(event)
                    traceHandler(event)
                },
                onTransportReady: onTransportReady
            )
            onThreadStarted(threadID)

            if await timeoutState.didTimeOut {
                await sessionStore.invalidate(onlyIfToken: connection.connectionToken)
                return .finished(timeoutResult(isWaitingOnApproval: isWaitingOnApproval, traceBuffer: traceBuffer))
            }

            // Abandoned while its thread was selected: the prompt must
            // never reach the thread. The connection is healthy and stays.
            // The request ID is reserved first so that nothing suspends
            // between this check and the send.
            let turnStartRequestID = await sessionStore.nextRequestID()
            if isAbandoned(binding) {
                return .finished(Self.cancelledResult)
            }

            do {
                try await send(
                    CodexAppServerProtocol.turnStartRequest(
                        id: turnStartRequestID,
                        threadID: threadID,
                        prompt: prompt,
                        cwd: target.cwd,
                        sandboxPolicy: sandboxPolicy,
                        extraInput: extraInput
                    ),
                    to: connection.transport,
                    traceBuffer: traceBuffer
                )
            } catch {
                if await timeoutState.didTimeOut {
                    await sessionStore.invalidate(onlyIfToken: connection.connectionToken)
                    return .finished(timeoutResult(isWaitingOnApproval: isWaitingOnApproval, traceBuffer: traceBuffer))
                }
                await sessionStore.invalidate()
                if allowDeadSessionRetry {
                    return .retry(
                        WorkspaceCommandResult(
                            summary: "Codex App Server failed: \(error.localizedDescription)",
                            status: .failed
                        )
                    )
                }
                return .finished(
                    WorkspaceCommandResult(
                        summary: "Codex App Server failed: \(error.localizedDescription)",
                        status: .failed
                    )
                )
            }

            var finalText = ""
            var pendingToolFailure: String?

            while let line = try await connection.transport.nextLine() {
                let event = try CodexAppServerProtocol.parseInboundLine(line)
                didReceiveTurnEvent = true
                recordTrace(.inbound(codexAppServerTraceDetail(for: event)), to: traceBuffer)
                switch event {
                case .turnStarted(let threadID, let turnID):
                    await timeoutState.setActiveTurn(
                        threadID: threadID,
                        turnID: turnID,
                        transport: connection.transport,
                        connectionToken: connection.connectionToken
                    )
                    emitProgress(.turnStarted(threadID: threadID, turnID: turnID), binding: binding)
                case .agentMessageDelta(let delta):
                    emitProgress(.agentMessageDelta(delta), binding: binding)
                    finalText += delta
                case .toolCallCompleted(let status, let failureMessage, let name):
                    emitProgress(.toolCallCompleted(name: name ?? "tool", success: status != "failed"), binding: binding)
                    if status == "failed" {
                        pendingToolFailure = failureMessage ?? "Codex App Server tool call failed."
                    } else {
                        pendingToolFailure = nil
                    }
                case .approvalRequest(let request):
                    // A request that arrives after the turn was abandoned
                    // (session switch, new turn, stop) is declined here and
                    // never reaches the user.
                    let decision: CodexAppServerApprovalDecision
                    if isAbandoned(binding) {
                        recordTrace(.inbound("approvalDeclinedForAbandonedTurn#\(request.requestID)"), to: traceBuffer)
                        decision = .cancel
                    } else {
                        decision = await approvalHandler(request)
                    }
                    let payload = decision == .accept ? request.acceptPayload : request.declinePayload
                    try await send(
                        CodexAppServerProtocol.approvalResponse(id: request.requestID, payload: payload),
                        to: connection.transport,
                        traceBuffer: traceBuffer
                    )
                case .dynamicToolCall(let request):
                    recordTrace(.dynamicToolStarted(request.traceIdentifier), to: traceBuffer)
                    let result: CodexAppServerDynamicToolCallResult
                    if isAbandoned(binding) {
                        // Never drive the desktop for a turn the user has
                        // already left.
                        result = CodexAppServerDynamicToolCallResult(
                            success: false,
                            contentText: Self.abandonedTurnToolResultText
                        )
                    } else {
                        emitProgress(.toolCallStarted(name: request.displayName), binding: binding)
                        // Asked from inside the handler, which runs in this
                        // turn's task, so it sees this turn's cancellation.
                        result = await dynamicToolHandler(request) { [weak self] in
                            guard let self else { return false }
                            return !self.isAbandoned(binding)
                        }
                    }
                    recordTrace(
                        .dynamicToolCompleted("\(request.traceIdentifier):success=\(result.success)"),
                        to: traceBuffer
                    )
                    emitProgress(.toolCallCompleted(name: request.displayName, success: result.success), binding: binding)
                    try await send(
                        CodexAppServerProtocol.dynamicToolCallResponse(
                            id: request.requestID,
                            result: result
                        ),
                        to: connection.transport,
                        traceBuffer: traceBuffer
                    )
                case .unsupportedServerRequest(_, let method):
                    await sessionStore.invalidate()
                    return .finished(
                        WorkspaceCommandResult(
                            summary: "Codex App Server requested unsupported client method: \(method)",
                            status: .failed
                        )
                    )
                case .turnCompleted(let status):
                    await timeoutState.clearActiveTurn()
                    if await timeoutState.didTimeOut {
                        return .finished(timeoutResult(isWaitingOnApproval: isWaitingOnApproval, traceBuffer: traceBuffer))
                    }
                    if status == "completed" {
                        let summary = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let pendingToolFailure {
                            return .finished(
                                WorkspaceCommandResult(
                                    summary: summary.isEmpty ? pendingToolFailure : summary,
                                    status: .failed
                                )
                            )
                        }
                        return .finished(WorkspaceCommandResult(summary: summary.isEmpty ? "Codex completed." : summary))
                    }
                    return .finished(
                        WorkspaceCommandResult(
                            summary: "Stopped.",
                            status: .failed
                        )
                    )
                case .error(let requestID?, let message, _):
                    switch await sessionStore.takeTrackedRequest(requestID) {
                    case .steer:
                        emitProgress(.steerFailed(requestID: requestID, message: message), binding: binding)
                        continue
                    case .interrupt:
                        // For example a repeated Stop's interrupt reaching
                        // a turn that is already ending.
                        continue
                    case nil:
                        break
                    }
                    await sessionStore.invalidate()
                    return .finished(WorkspaceCommandResult(summary: "Codex App Server error: \(message)", status: .failed))
                case .error(nil, let message, _):
                    await sessionStore.invalidate()
                    return .finished(WorkspaceCommandResult(summary: "Codex App Server error: \(message)", status: .failed))
                case .threadWaitingOnApproval(let waitingOnApproval):
                    isWaitingOnApproval = waitingOnApproval
                case .response(let requestID):
                    _ = await sessionStore.takeTrackedRequest(requestID)
                case .threadStarted, .ignored:
                    break
                }

                if Task.isCancelled {
                    await sessionStore.invalidate(onlyIfToken: connection.connectionToken)
                    return .finished(Self.cancelledResult)
                }
            }

            if await timeoutState.didTimeOut {
                await sessionStore.invalidate(onlyIfToken: connection.connectionToken)
                return .finished(timeoutResult(isWaitingOnApproval: isWaitingOnApproval, traceBuffer: traceBuffer))
            }
            await sessionStore.invalidate()
            if !didReceiveTurnEvent, allowDeadSessionRetry {
                return .retry(
                    WorkspaceCommandResult(
                        summary: "Codex App Server closed before completing the turn.",
                        status: .failed
                    )
                )
            }
            return .finished(
                WorkspaceCommandResult(
                    summary: "Codex App Server closed before completing the turn.",
                    status: .failed
                )
            )
        } catch {
            if await timeoutState.didTimeOut {
                return .finished(timeoutResult(isWaitingOnApproval: isWaitingOnApproval, traceBuffer: traceBuffer))
            }
            if let sessionStoreError = error as? CodexAppServerSessionStoreError {
                if case .threadResumeRejected = sessionStoreError {
                    return .storedThreadUnavailable(sessionStoreFailureResult(for: sessionStoreError, traceBuffer: traceBuffer))
                }
                if case .recoverableThreadError = sessionStoreError {
                    return .finished(sessionStoreFailureResult(for: sessionStoreError, traceBuffer: traceBuffer))
                }
                await sessionStore.invalidate()
                return .finished(sessionStoreFailureResult(for: sessionStoreError, traceBuffer: traceBuffer))
            }
            await sessionStore.invalidate()
            if !didReceiveTurnEvent, allowDeadSessionRetry {
                return .retry(
                    WorkspaceCommandResult(
                        summary: "Codex App Server failed: \(error.localizedDescription)",
                        status: .failed
                    )
                )
            }
            return .finished(
                WorkspaceCommandResult(summary: "Codex App Server failed: \(error.localizedDescription)", status: .failed)
            )
        }
    }

    private func sessionStoreFailureResult(
        for error: CodexAppServerSessionStoreError,
        traceBuffer: CodexAppServerTraceBuffer
    ) -> WorkspaceCommandResult {
        let suffix: String
        switch error {
        case .transportStartFailed:
            suffix = traceBuffer.diagnosticSuffix()
        case .closedBeforeInitialize, .closedBeforeThreadStart, .sessionInvalidated, .serverError,
             .recoverableThreadError, .threadResumeRejected, .unsupportedClientMethod:
            suffix = ""
        }

        return WorkspaceCommandResult(
            summary: error.localizedDescription + suffix,
            status: .failed
        )
    }

    private func send(
        _ message: [String: Any],
        to transport: CodexAppServerTransporting,
        traceBuffer: CodexAppServerTraceBuffer
    ) async throws {
        try await transport.send(line: CodexAppServerProtocol.encodeLine(message))
        recordTrace(.outbound(codexAppServerTraceDetail(forOutboundMessage: message)), to: traceBuffer)
    }

    private func timeoutResult(
        isWaitingOnApproval: Bool,
        traceBuffer: CodexAppServerTraceBuffer
    ) -> WorkspaceCommandResult {
        if isWaitingOnApproval {
            return WorkspaceCommandResult(
                summary: "Codex App Server is waiting for approval, but no approval request was delivered."
                    + traceBuffer.diagnosticSuffix(),
                status: .failed
            )
        }

        return WorkspaceCommandResult(
            summary: "Codex App Server command timed out." + traceBuffer.diagnosticSuffix(),
            status: .failed
        )
    }

    private static let cancelledResult = WorkspaceCommandResult(
        summary: "Codex App Server command cancelled.",
        status: .cancelled
    )

    static let abandonedTurnToolResultText =
        "Lorelei did not run this tool: the turn was stopped or replaced before the call arrived."

    private func isAbandoned(_ binding: CodexAppServerTurnBinding) -> Bool {
        Task.isCancelled || !binding.isCurrent()
    }

    private func emitProgress(_ event: CodexAppServerTurnProgress, binding: CodexAppServerTurnBinding) {
        guard binding.isCurrent() else {
            return
        }
        binding.onProgress(event)
        progressHandler(event)
    }

    private func recordTrace(
        _ event: CodexAppServerTraceEvent,
        to traceBuffer: CodexAppServerTraceBuffer
    ) {
        traceBuffer.record(event)
        traceHandler(event)
    }

}

nonisolated private func codexAppServerTraceDetail(for event: CodexAppServerInboundEvent) -> String {
    switch event {
    case .response(let requestID):
        return "response#\(requestID)"
    case .threadStarted(let requestID, let threadID):
        return "threadStarted#\(requestID):\(threadID)"
    case .turnStarted(let threadID, let turnID):
        return "turnStarted:\(threadID):\(turnID)"
    case .agentMessageDelta:
        return "agentMessageDelta"
    case .toolCallCompleted(let status, _, _):
        return "toolCallCompleted:\(status)"
    case .turnCompleted(let status):
        return "turnCompleted:\(status)"
    case .threadWaitingOnApproval(let isWaiting):
        return "threadWaitingOnApproval:\(isWaiting)"
    case .approvalRequest(let request):
        return "approvalRequest#\(request.requestID):\(request.kind)"
    case .dynamicToolCall(let request):
        return "dynamicToolCall#\(request.traceIdentifier)"
    case .unsupportedServerRequest(let requestID, let method):
        return "unsupportedServerRequest#\(requestID):\(method)"
    case .error(let requestID, let message, _):
        if let requestID {
            return "error#\(requestID):\(message)"
        }
        return "error:\(message)"
    case .ignored:
        return "ignored"
    }
}

nonisolated private func codexAppServerTraceDetail(forOutboundMessage message: [String: Any]) -> String {
    if let method = message["method"] as? String {
        if let id = message["id"] {
            return "\(method)#\(id)"
        }
        return method
    }

    if let id = message["id"] {
        return "response#\(id)"
    }

    return "message"
}

private extension CodexAppServerDynamicToolCallRequest {
    var displayName: String {
        "\(namespace.map { "\($0)." } ?? "")\(tool)"
    }
}

/// Remembers the connection an operation adopted.
nonisolated private final class CodexAppServerAdoptedConnection: @unchecked Sendable {
    private let lock = NSLock()
    private var adoptedToken: Int?

    var token: Int? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return adoptedToken
        }
        set {
            lock.lock()
            adoptedToken = newValue
            lock.unlock()
        }
    }
}

/// Shares a conversation read's connection with the read's timeout.
nonisolated private final class CodexAppServerReadDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var connectionToken: Int?
    private var expired = false
    private var finished = false

    var didExpire: Bool {
        lock.lock()
        defer { lock.unlock() }
        return expired
    }

    /// The read is about to use this connection. False once the deadline
    /// passed: the read must stop instead.
    func adopt(_ token: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !expired else {
            return false
        }
        connectionToken = token
        return true
    }

    /// The read returned or threw; a later timeout changes nothing.
    func finish() {
        lock.lock()
        defer { lock.unlock() }
        finished = true
    }

    /// The timeout fired. Returns the read's connection to invalidate: nil
    /// when the read already ended, or when it has no connection yet (it
    /// then refuses the one it was about to adopt).
    func expire() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else {
            return nil
        }
        expired = true
        return connectionToken
    }
}

private actor CodexAppServerTimeoutState {
    struct ActiveTurn: Sendable {
        let threadID: String
        let turnID: String
        let transport: CodexAppServerTransporting
        let connectionToken: Int
    }

    private var timedOut = false
    private var currentActiveTurn: ActiveTurn?

    var didTimeOut: Bool {
        timedOut
    }

    var activeTurn: ActiveTurn? {
        currentActiveTurn
    }

    func markTimedOut() {
        timedOut = true
    }

    func setActiveTurn(
        threadID: String,
        turnID: String,
        transport: CodexAppServerTransporting,
        connectionToken: Int
    ) {
        currentActiveTurn = ActiveTurn(
            threadID: threadID,
            turnID: turnID,
            transport: transport,
            connectionToken: connectionToken
        )
    }

    func clearActiveTurn() {
        currentActiveTurn = nil
    }
}

actor CodexAppServerStdioTransport: CodexAppServerTransporting {
    private let process: Process
    private let stdinHandle: FileHandle
    private let stdoutReader: CodexAppServerLineReader

    static func make(
        codexExecutableURL: URL? = nil,
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard
    ) async throws -> CodexAppServerStdioTransport {
        guard let codexExecutableURL = codexExecutableURL ?? CodexExecutableLocator(
            fileManager: fileManager,
            defaults: defaults
        ).resolve() else {
            throw CodexAppServerStdioTransportError.missingCodexExecutable
        }
        let launch = CodexAppServerLaunch.make(
            codexExecutableURL: codexExecutableURL,
            fileManager: fileManager
        )
        return try await make(executableURL: launch.executableURL, arguments: launch.arguments)
    }

    static func make(executableURL: URL, arguments: [String]) async throws -> CodexAppServerStdioTransport {
        let process = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()

        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.environment = WorkspaceProcessRunner.launchEnvironment()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        // stderr is intentionally discarded (codex logs startup notices there).
        // Never drain it with FileHandle.bytes: Foundation serializes all
        // AsyncBytes reads through one shared IO executor, so a blocked stderr
        // read would also block the stdout protocol reads and deadlock turns.
        process.standardError = FileHandle.nullDevice

        try process.run()

        return CodexAppServerStdioTransport(
            process: process,
            stdinHandle: stdinPipe.fileHandleForWriting,
            stdoutHandle: stdoutPipe.fileHandleForReading
        )
    }

    private init(
        process: Process,
        stdinHandle: FileHandle,
        stdoutHandle: FileHandle
    ) {
        self.process = process
        self.stdinHandle = stdinHandle
        self.stdoutReader = CodexAppServerLineReader(stdoutHandle: stdoutHandle)
    }

    func send(line: String) async throws {
        let payload = line.hasSuffix("\n") ? line : line + "\n"
        try stdinHandle.write(contentsOf: Data(payload.utf8))
    }

    func nextLine() async throws -> String? {
        try await stdoutReader.next()
    }

    func terminate() async {
        try? stdinHandle.close()

        if process.isRunning {
            process.terminate()
        }
    }
}

private final class CodexAppServerLineReader: @unchecked Sendable {
    nonisolated(unsafe) private var lines: AsyncLineSequence<FileHandle.AsyncBytes>.AsyncIterator

    nonisolated init(stdoutHandle: FileHandle) {
        self.lines = stdoutHandle.bytes.lines.makeAsyncIterator()
    }

    nonisolated func next() async throws -> String? {
        try await lines.next()
    }
}

private enum CodexAppServerStdioTransportError: Error, LocalizedError {
    case missingCodexExecutable

    var errorDescription: String? {
        switch self {
        case .missingCodexExecutable:
            return "Codex executable was not found."
        }
    }
}

private extension CodexAppServerDynamicToolCallRequest {
    nonisolated var traceIdentifier: String {
        "\(requestID):\(namespace.map { "\($0)." } ?? "")\(tool)"
    }
}
