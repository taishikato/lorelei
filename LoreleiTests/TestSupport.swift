//
//  TestSupport.swift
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

func makeTemporaryDirectory() throws -> URL {
    let directoryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    return directoryURL
}

/// The text items of a turn/start input, in order.
func textItems(_ input: [[String: Any]]) -> [String] {
    input.compactMap { item in
        item["type"] as? String == "text" ? item["text"] as? String : nil
    }
}

extension CodexTurnPrompt {
    /// The text items turn/start sends for this prompt, in order.
    var textItems: [String] {
        [instructions, userText].compactMap { $0 }
    }
}

func textContent(_ result: CodexAppServerDynamicToolCallResult) -> String? {
    guard result.contentItems.count == 1,
          case .text(let text) = result.contentItems[0] else {
        return nil
    }
    return text
}

@MainActor
final class FakeDesktopActionExecutor: DesktopActionExecuting {
    var snapshotResult: Result<DesktopSnapshotResult, DesktopActionError> =
        .success(DesktopSnapshotResult(text: "[e1] AXWindow \"Demo\" (0,0 100x100)", elementCount: 1))
    var performCalls: [(DesktopElementAction, String)] = []
    var setTextCalls: [(String, String, DesktopSetTextMode)] = []
    var outcome = DesktopActionOutcome(success: true, message: "ok")
    var screenshotResult: Result<Data, DesktopActionError> = .success(Data([0x89, 0x50]))
    var snapshotAppNames: [String?] = []

    func snapshot(appName: String?) async -> Result<DesktopSnapshotResult, DesktopActionError> {
        snapshotAppNames.append(appName)
        return snapshotResult
    }

    func perform(
        _ action: DesktopElementAction,
        elementID: String,
        isTurnCurrent: @escaping DesktopActionTurnCheck
    ) async -> DesktopActionOutcome {
        performCalls.append((action, elementID))
        return outcome
    }

    func setText(
        _ text: String,
        elementID: String,
        mode: DesktopSetTextMode,
        isTurnCurrent: @escaping DesktopActionTurnCheck
    ) async -> DesktopActionOutcome {
        setTextCalls.append((text, elementID, mode))
        return outcome
    }

    func screenshot() async -> Result<Data, DesktopActionError> {
        screenshotResult
    }
}

final class LaunchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        let value = count
        lock.unlock()
        return value
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

actor AsyncCounter {
    private var count = 0

    var value: Int {
        count
    }

    func increment() {
        count += 1
    }
}

final class StringRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedValues: [String] = []

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedValues
    }

    func record(_ value: String) {
        lock.lock()
        recordedValues.append(value)
        lock.unlock()
    }
}

/// A flag shared between a test and closures that run off the main actor.
final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool

    init(_ value: Bool) {
        flag = value
    }

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return flag
        }
        set {
            lock.lock()
            flag = newValue
            lock.unlock()
        }
    }
}

actor FakeCodexAppServerTransport: CodexAppServerTransporting {
    private var lines: [String]
    private var recordedSentLines: [String] = []
    private var terminated = false
    private let onSend: (@Sendable (String) -> Void)?

    init(lines: [String], onSend: (@Sendable (String) -> Void)? = nil) {
        self.lines = lines
        self.onSend = onSend
    }

    var sentLines: [String] {
        recordedSentLines
    }

    var sentMethods: [String] {
        sentLines.compactMap { line in
            guard let data = line.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = root["method"] as? String else {
                return nil
            }
            return method
        }
    }

    var didTerminate: Bool {
        terminated
    }

    func sentJSONMessages() throws -> [[String: Any]] {
        try recordedSentLines.map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
    }

    func send(line: String) async throws {
        let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
        recordedSentLines.append(trimmedLine)
        onSend?(trimmedLine)
    }

    func nextLine() async throws -> String? {
        guard !lines.isEmpty else { return nil }
        return lines.removeFirst()
    }

    func terminate() async {
        terminated = true
    }
}

actor AppServerTransportFactoryRecorder {
    private var transports: [CodexAppServerTransporting]
    private var calls = 0

    init(transports: [CodexAppServerTransporting]) {
        self.transports = transports
    }

    var callCount: Int {
        calls
    }

    func next() throws -> CodexAppServerTransporting {
        calls += 1
        guard !transports.isEmpty else {
            throw CodexAppServerTestError.missingTransport
        }
        return transports.removeFirst()
    }
}

actor ThrowingSendCodexAppServerTransport: CodexAppServerTransporting {
    private var terminated = false

    var didTerminate: Bool {
        terminated
    }

    func send(line: String) async throws {
        throw CodexAppServerTestError.sendFailed
    }

    func nextLine() async throws -> String? {
        nil
    }

    func terminate() async {
        terminated = true
    }
}

enum CodexAppServerTestError: Error {
    case missingTransport
    case sendFailed
}

/// Where a fake transport waits for a line or its end. Like a read from the
/// real pipe, the wait outlives the cancellation of its task. Do not poll with
/// `try? await Task.sleep` instead: a cancelled task never sleeps, so the loop
/// keeps a thread of the shared pool busy for good.
struct Arrival {
    private var waiting: [CheckedContinuation<Void, Never>] = []

    mutating func wait(_ continuation: CheckedContinuation<Void, Never>) {
        waiting.append(continuation)
    }

    mutating func wake() {
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

actor HangingCodexAppServerTransport: CodexAppServerTransporting {
    private var terminated = false
    private var arrival = Arrival()

    var didTerminate: Bool {
        terminated
    }

    func send(line: String) async throws {}

    func nextLine() async throws -> String? {
        while !terminated {
            await withCheckedContinuation { arrival.wait($0) }
        }
        return nil
    }

    func terminate() async {
        terminated = true
        arrival.wake()
    }
}

actor HangingAfterLinesCodexAppServerTransport: CodexAppServerTransporting {
    private var lines: [String]
    private var initialLinesRemaining: Int
    private var recordedSentLines: [String] = []
    private var terminated = false
    private var arrival = Arrival()
    private let onInitialLinesDrained: (@Sendable () -> Void)?
    private let onSend: (@Sendable (String) -> Void)?

    init(
        lines: [String],
        onInitialLinesDrained: (@Sendable () -> Void)? = nil,
        onSend: (@Sendable (String) -> Void)? = nil
    ) {
        self.lines = lines
        self.initialLinesRemaining = lines.count
        self.onInitialLinesDrained = onInitialLinesDrained
        self.onSend = onSend
    }

    func sentJSONMessages() throws -> [[String: Any]] {
        try recordedSentLines.map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
    }

    var didTerminate: Bool {
        terminated
    }

    func send(line: String) async throws {
        let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
        recordedSentLines.append(trimmedLine)
        onSend?(trimmedLine)
    }

    func nextLine() async throws -> String? {
        if !lines.isEmpty {
            let line = lines.removeFirst()
            if initialLinesRemaining > 0 {
                initialLinesRemaining -= 1
                if initialLinesRemaining == 0 {
                    onInitialLinesDrained?()
                }
            }
            return line
        }

        while !terminated {
            await withCheckedContinuation { arrival.wait($0) }
        }
        return nil
    }

    func terminate() async {
        terminated = true
        arrival.wake()
    }
}

actor InterruptCompletingCodexAppServerTransport: CodexAppServerTransporting {
    private var lines: [String]
    private var initialLinesRemaining: Int
    private var interruptCompletionLines: [String]
    private var recordedSentLines: [String] = []
    private var terminated = false
    private var arrival = Arrival()
    private let onInitialLinesDrained: (@Sendable () -> Void)?

    init(
        initialLines: [String],
        interruptCompletionLines: [String],
        onInitialLinesDrained: (@Sendable () -> Void)? = nil
    ) {
        self.lines = initialLines
        self.initialLinesRemaining = initialLines.count
        self.interruptCompletionLines = interruptCompletionLines
        self.onInitialLinesDrained = onInitialLinesDrained
    }

    var didTerminate: Bool {
        terminated
    }

    func sentJSONMessages() throws -> [[String: Any]] {
        try recordedSentLines.map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
    }

    func send(line: String) async throws {
        let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
        recordedSentLines.append(trimmedLine)
        guard let data = trimmedLine.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["method"] as? String == "turn/interrupt" else {
            return
        }

        lines.append(contentsOf: interruptCompletionLines)
        interruptCompletionLines = []
        arrival.wake()
    }

    func nextLine() async throws -> String? {
        if !lines.isEmpty {
            let line = lines.removeFirst()
            if initialLinesRemaining > 0 {
                initialLinesRemaining -= 1
                if initialLinesRemaining == 0 {
                    onInitialLinesDrained?()
                }
            }
            return line
        }

        while !terminated && lines.isEmpty {
            await withCheckedContinuation { arrival.wait($0) }
        }
        guard !terminated else { return nil }
        return lines.removeFirst()
    }

    func terminate() async {
        terminated = true
        arrival.wake()
    }
}

actor SleepGate {
    private var continuations: [CheckedContinuation<Void, Error>] = []
    private var releasedCount = 0

    /// Suspends until `release()` is called for this waiter (FIFO), or the
    /// task is cancelled.
    func wait() async throws {
        if releasedCount > 0 {
            releasedCount -= 1
            return
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                continuations.append(continuation)
            }
        } onCancel: {
            Task { await self.cancelAll() }
        }
    }

    func release() {
        if continuations.isEmpty {
            releasedCount += 1
        } else {
            continuations.removeFirst().resume()
        }
    }

    private func cancelAll() {
        let waiting = continuations
        continuations = []
        for continuation in waiting {
            continuation.resume(throwing: CancellationError())
        }
    }
}

actor ThrowingAfterTerminateCodexAppServerTransport: CodexAppServerTransporting {
    private var terminated = false
    private var arrival = Arrival()

    var didTerminate: Bool {
        terminated
    }

    func send(line: String) async throws {}

    func nextLine() async throws -> String? {
        while !terminated {
            await withCheckedContinuation { arrival.wait($0) }
        }
        throw CodexAppServerProtocolError.invalidJSON
    }

    func terminate() async {
        terminated = true
        arrival.wake()
    }
}

final class AppServerTraceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedEvents: [CodexAppServerTraceEvent] = []

    var events: [CodexAppServerTraceEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEvents
    }

    var eventLines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEvents.map { event in event.logLine }
    }

    func record(_ event: CodexAppServerTraceEvent) {
        lock.lock()
        defer { lock.unlock() }
        recordedEvents.append(event)
    }
}

final class AppServerProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedProgress: [CodexAppServerTurnProgress] = []

    var progress: [CodexAppServerTurnProgress] {
        lock.lock()
        defer { lock.unlock() }
        return recordedProgress
    }

    func record(_ progress: CodexAppServerTurnProgress) {
        lock.lock()
        defer { lock.unlock() }
        recordedProgress.append(progress)
    }
}

final class RunStatusRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [LoreleiRunStatus] = []

    var statuses: [LoreleiRunStatus] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ status: LoreleiRunStatus) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(status)
    }
}

actor BlockingCodexAppServerTransport: CodexAppServerTransporting {
    private var lines: [String]
    private var recordedSentLines: [String] = []
    private var terminated = false
    private var arrival = Arrival()

    init(lines: [String]) {
        self.lines = lines
    }

    var sentLines: [String] {
        recordedSentLines
    }

    var didTerminate: Bool {
        terminated
    }

    func enqueue(_ line: String) {
        lines.append(line)
        arrival.wake()
    }

    func send(line: String) async throws {
        recordedSentLines.append(line.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func nextLine() async throws -> String? {
        while lines.isEmpty && !terminated {
            await withCheckedContinuation { arrival.wait($0) }
        }
        guard !terminated else { return nil }
        return lines.removeFirst()
    }

    func terminate() async {
        terminated = true
        arrival.wake()
    }
}

@MainActor
final class SilentSpeechOutput: SpeechOutputing {
    func speak(_ text: String) {}
    func stopSpeaking() {}
}

struct FakeAudioInputDeviceEnumerator: AudioInputDeviceEnumerating {
    let devices: [AudioInputDevice]

    func availableInputDevices() -> [AudioInputDevice] {
        devices
    }

    func defaultInputDeviceUID() -> String? {
        devices.first?.id
    }

    func defaultInputDeviceID() -> AudioDeviceID? {
        guard let first = devices.first else { return nil }
        return deviceID(for: first.id)
    }

    func deviceID(for uid: String) -> AudioDeviceID? {
        guard let index = devices.firstIndex(where: { $0.id == uid }) else {
            return nil
        }

        return AudioDeviceID(index + 1)
    }
}

@MainActor
final class BuddyAudioFeedbackRecorder: BuddyAudioFeedbacking {
    struct Event: Equatable {
        let cue: BuddyAudioCue
        let spokenSummary: String?
    }

    private(set) var events: [Event] = []

    func play(_ cue: BuddyAudioCue, spokenSummary: String?) {
        events.append(Event(cue: cue, spokenSummary: spokenSummary))
    }
}

@MainActor
final class AppServerDesktopActionRecorder {
    private let result: WorkspaceCommandResult
    var onRun: ((String, String) -> Void)?
    private(set) var calls: [(prompt: String, cwd: String)] = []

    init(result: WorkspaceCommandResult) {
        self.result = result
    }

    func run(_ prompt: String, _ cwd: String) async -> WorkspaceCommandResult {
        calls.append((prompt, cwd))
        onRun?(prompt, cwd)
        return result
    }
}

@MainActor
final class OverlayWindowManagerRecorder: OverlayWindowManaging {
    private(set) var events: [String] = []
    private var isShowing = false

    func showOverlay(onScreens screens: [NSScreen], companionManager: CompanionManager) {
        events.append("show")
        isShowing = true
    }

    func hideOverlay() {
        events.append("hide")
        isShowing = false
    }

    func fadeOutAndHideOverlay(duration: TimeInterval) {
        events.append("fadeOut")
        isShowing = false
    }

    func isShowingOverlay() -> Bool {
        isShowing
    }
}

@MainActor
final class ForegroundEnvironmentRecorder {
    private var onscreenResults: [Bool]
    private let onSleep: @MainActor () -> Void
    private(set) var events: [String] = []
    private(set) var spaceDirections: [CodexAppServerDesktopSpaceDirection] = []

    init(onscreenResults: [Bool], onSleep: @escaping @MainActor () -> Void = {}) {
        self.onscreenResults = onscreenResults
        self.onSleep = onSleep
    }

    func environment() -> CodexAppServerDesktopForegroundEnvironment {
        CodexAppServerDesktopForegroundEnvironment(
            openURLInApp: { [weak self] url, appName, bundleIdentifier in
                self?.events.append("open:\(url.absoluteString):\(appName ?? "nil"):\(bundleIdentifier ?? "nil")")
                return true
            },
            activateApp: { [weak self] appName, bundleIdentifier, _ in
                self?.events.append("activate:\(appName ?? "nil"):\(bundleIdentifier ?? "nil")")
                return .success()
            },
            appHasOnscreenWindow: { [weak self] appName, bundleIdentifier in
                self?.events.append("check:\(appName ?? "nil"):\(bundleIdentifier ?? "nil")")
                guard let self, !self.onscreenResults.isEmpty else { return false }
                return self.onscreenResults.removeFirst()
            },
            switchSpace: { [weak self] direction in
                self?.spaceDirections.append(direction)
                self?.events.append("switch:\(direction.rawValue)")
            },
            sleep: { [weak self] _ in
                self?.onSleep()
            }
        )
    }
}

/// A fake codex that answers each request as it is sent: initialize,
/// thread/read (with `threadReadResult`), thread/resume and thread/start
/// (with the resumed thread or `startedThreadID`), and turn/start (with
/// `replyText`). thread/read answers can be held back until `releaseReads()`.
actor RespondingCodexAppServerTransport: CodexAppServerTransporting {
    private let threadReadResult: String
    private let startedThreadID: String
    private let replyText: String
    private var holdsReads: Bool
    private var lines: [String] = []
    private var heldReadLines: [String] = []
    private var recordedMethods: [String] = []
    private var turnCount = 0
    private var terminated = false
    private var arrival = Arrival()

    init(
        threadReadResult: String,
        startedThreadID: String = "thread-new",
        replyText: String,
        holdsReads: Bool = false
    ) {
        self.threadReadResult = threadReadResult
        self.startedThreadID = startedThreadID
        self.replyText = replyText
        self.holdsReads = holdsReads
    }

    var sentMethods: [String] {
        recordedMethods
    }

    var didTerminate: Bool {
        terminated
    }

    func releaseReads() {
        holdsReads = false
        lines.append(contentsOf: heldReadLines)
        heldReadLines.removeAll()
        arrival.wake()
    }

    func send(line: String) async throws {
        guard let root = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let method = root["method"] as? String
        else {
            return
        }
        recordedMethods.append(method)
        guard let id = root["id"] as? Int else {
            return
        }
        defer { arrival.wake() }
        let params = root["params"] as? [String: Any]
        switch method {
        case "initialize":
            lines.append(#"{"id":\#(id),"result":{"userAgent":"codex-test"}}"#)
        case "thread/read":
            let response = #"{"id":\#(id),"result":\#(threadReadResult)}"#
            if holdsReads {
                heldReadLines.append(response)
            } else {
                lines.append(response)
            }
        case "thread/resume", "thread/start":
            let threadID = params?["threadId"] as? String ?? startedThreadID
            lines.append(#"{"id":\#(id),"result":{"thread":{"id":"\#(threadID)"}}}"#)
        case "turn/start":
            turnCount += 1
            let threadID = params?["threadId"] as? String ?? startedThreadID
            lines.append(#"{"method":"turn/started","params":{"threadId":"\#(threadID)","turn":{"id":"turn-\#(turnCount)","items":[],"status":"inProgress"}}}"#)
            lines.append(#"{"method":"item/agentMessage/delta","params":{"delta":"\#(replyText)"}}"#)
            lines.append(#"{"method":"turn/completed","params":{"status":"completed"}}"#)
        default:
            break
        }
    }

    func nextLine() async throws -> String? {
        while lines.isEmpty && !terminated {
            await withCheckedContinuation { arrival.wait($0) }
        }
        guard !terminated else { return nil }
        return lines.removeFirst()
    }

    func terminate() async {
        terminated = true
        arrival.wake()
    }
}

/// Like `SleepGate`, but cancellation does not end the wait: models a
/// timer that fires even though its owner already moved on.
actor UncancellableGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var releasedCount = 0

    func wait() async {
        if releasedCount > 0 {
            releasedCount -= 1
            return
        }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func release() {
        if continuations.isEmpty {
            releasedCount += 1
        } else {
            continuations.removeFirst().resume()
        }
    }
}
