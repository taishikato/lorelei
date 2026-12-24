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
    /// The last tenth of a second.
    private var latest: [Float] = []
    /// How loud each tenth of a second was, for two seconds. The quietest is
    /// the room without a voice: people pause that often. What is older is
    /// forgotten, or a silent start would make a voice of any noise after it.
    private var tenths: [Float] = []

    mutating func hear(_ level: Float) -> Event? {
        latest.append(level)
        if latest.count > 5 { latest.removeFirst() }
        if latest.count == 5 { tenths.append(latest.reduce(0, +) / 5) }
        if tenths.count > 100 { tenths.removeFirst() }
        let room = tenths.min() ?? 0.002
        // A voice trails off, so it has to fall further to be over.
        let isLoud = level > (isSpeaking ? max(room * 1.7, 0.003) : max(room * 3.5, 0.005))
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

/// How loud a sound is without what is under 150 Hz. Fans and desks hum
/// there, unevenly enough to pass for a voice, and a voice is as clear without.
nonisolated struct Loudness: Sendable {
    // A second order Butterworth filter for 16 kHz.
    private static let b: (Float, Float, Float) = (0.959_203, -1.918_406, 0.959_203)
    private static let a: (Float, Float) = (-1.916_741, 0.920_071)
    private var x: (Float, Float) = (0, 0)
    private var y: (Float, Float) = (0, 0)

    /// From 0 to 1. The samples go on from those of the last call.
    mutating func hear(_ samples: [Int16]) -> Float {
        var sum: Float = 0
        for sample in samples {
            let new = Float(sample) / 32_768
            let out = Self.b.0 * new + Self.b.1 * x.0 + Self.b.2 * x.1 - Self.a.0 * y.0 - Self.a.1 * y.1
            x = (new, x.0)
            y = (out, y.0)
            sum += out * out
        }
        return (sum / Float(max(samples.count, 1))).squareRoot()
    }
}
