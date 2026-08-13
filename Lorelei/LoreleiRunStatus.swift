//
//  LoreleiRunStatus.swift
//  Lorelei
//
//  Turn progress state shared by the App Server executor and companion UI.
//

import Foundation

nonisolated enum LoreleiRunStatus: Equatable, Sendable {
    case idle
    case listening
    case transcribing
    case working(String)
    case needsApproval(String)
    case finished(success: Bool)
}

nonisolated enum CodexAppServerTurnProgress: Equatable, Sendable {
    case turnStarted(threadID: String, turnID: String)
    case turnEnded
    case steerFailed(requestID: Int, message: String)
    case agentMessageDelta(String)
    case toolCallStarted(name: String)
    case toolCallCompleted(name: String, success: Bool)
}

typealias CodexAppServerTurnProgressHandler = @Sendable (CodexAppServerTurnProgress) -> Void
