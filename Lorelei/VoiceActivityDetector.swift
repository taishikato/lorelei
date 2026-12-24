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
    private static let slicesPerAverage = 5
    private static let slicesOfRoom = 100
    private static let unknownRoom: Float = 0.002
    private static let toBegin: (overRoom: Float, atLeast: Float) = (3.5, 0.005)
    private static let toGoOn: (overRoom: Float, atLeast: Float) = (1.7, 0.003)

    private(set) var isSpeaking = false
    private var run = 0
    private var latest: [Float] = []
    private var averages: [Float] = []

    mutating func hear(_ level: Float) -> Event? {
        latest.append(level)
        if latest.count > Self.slicesPerAverage { latest.removeFirst() }
        if latest.count == Self.slicesPerAverage {
            averages.append(latest.reduce(0, +) / Float(Self.slicesPerAverage))
        }
        if averages.count > Self.slicesOfRoom { averages.removeFirst() }
        let room = averages.min() ?? Self.unknownRoom
        let voice = isSpeaking ? Self.toGoOn : Self.toBegin
        let isLoud = level > max(room * voice.overRoom, voice.atLeast)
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
    private enum HighPass150HzAt16kHz {
        static let b: (Float, Float, Float) = (0.959_203, -1.918_406, 0.959_203)
        static let a: (Float, Float) = (-1.916_741, 0.920_071)
    }
    private var x: (Float, Float) = (0, 0)
    private var y: (Float, Float) = (0, 0)

    mutating func hear(_ samples: [Int16]) -> Float {
        let b = HighPass150HzAt16kHz.b, a = HighPass150HzAt16kHz.a
        var sum: Float = 0
        for sample in samples {
            let new = Float(sample) / 32_768
            let out = b.0 * new + b.1 * x.0 + b.2 * x.1 - a.0 * y.0 - a.1 * y.1
            x = (new, x.0)
            y = (out, y.0)
            sum += out * out
        }
        return (sum / Float(max(samples.count, 1))).squareRoot()
    }
}
