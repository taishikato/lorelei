//
//  VoiceActivityDetector.swift
//  Lorelei
//
//  Finds where a voice starts and pauses, from loudness alone. Apple's
//  SpeechDetector gates the recognizer but does not report when.
//

import Foundation

nonisolated struct VoiceActivityDetector: Sendable {
    enum Event: Equatable, Sendable {
        case began, paused
    }

    /// How much sound each level stands for.
    static let sliceSeconds = 0.02
    /// Shorter sounds, such as a key or a click, do not count as a voice.
    static let slicesToBegin = 3
    /// Long enough to tell a pause from the gaps inside words.
    static let slicesToPause = 10

    private(set) var isSpeaking = false
    /// Slices in a row that disagree with `isSpeaking`.
    private var run = 0
    /// The room without a voice. Falls at once and rises slowly, so a fan
    /// that starts up is learned within seconds.
    private var floor: Float = 0.002

    mutating func hear(_ level: Float) -> Event? {
        floor = level < floor ? max(level, 0.0002) : floor * (isSpeaking ? 1.003 : 1.02)
        // A voice trails off, so it has to fall further to be over.
        let isLoud = level > (isSpeaking ? max(floor * 2, 0.003) : max(floor * 3.5, 0.005))
        guard isLoud != isSpeaking else {
            run = 0
            return nil
        }
        run += 1
        guard run >= (isSpeaking ? Self.slicesToPause : Self.slicesToBegin) else { return nil }
        run = 0
        isSpeaking.toggle()
        return isSpeaking ? .began : .paused
    }
}
