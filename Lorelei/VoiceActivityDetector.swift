//
//  VoiceActivityDetector.swift
//  Lorelei
//
//  Apple's SpeechDetector gates the recognizer but does not report when a
//  voice starts or pauses.
//

import Foundation

nonisolated struct VoiceActivityDetector: Sendable {
    enum Event: Equatable, Sendable {
        case began, paused
    }

    static let sliceSeconds = 0.02
    static let slicesToBegin = 3
    static let slicesToPause = 10

    private(set) var isSpeaking = false
    private var run = 0
    private var latest: [Float] = []
    private var tenths: [Float] = []

    mutating func hear(_ level: Float) -> Event? {
        latest.append(level)
        if latest.count > 5 { latest.removeFirst() }
        if latest.count == 5 { tenths.append(latest.reduce(0, +) / 5) }
        if tenths.count > 100 { tenths.removeFirst() }
        let room = tenths.min() ?? 0.002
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

nonisolated struct Loudness: Sendable {
    private static let b: (Float, Float, Float) = (0.959_203, -1.918_406, 0.959_203)
    private static let a: (Float, Float) = (-1.916_741, 0.920_071)
    private var x: (Float, Float) = (0, 0)
    private var y: (Float, Float) = (0, 0)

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
