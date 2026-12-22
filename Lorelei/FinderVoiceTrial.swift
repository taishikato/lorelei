//
//  FinderVoiceTrial.swift
//  Lorelei
//
//  Times the user's own voice against the real Finder, in one test window
//  and nowhere else.
//

#if DEBUG
import AVFoundation
import Foundation

struct FinderVoiceTrialRequest: Equatable {
    /// The full path. A name could also be some other folder.
    let folder: String
    /// What the user is going to say. Tells a misheard sentence from a
    /// misunderstood one without keeping either.
    let sentences: [String]
}

/// One line per event, all on one clock. Never a word that was said.
@MainActor
final class FinderVoiceTrial {
    let place: FinderWindowState.Place
    /// Counts the presses that were taken.
    private(set) var utterance = 0
    private(set) var isUnderstood = false
    private let sentences: [[String]]
    private let start = ContinuousClock.now
    private let log: (String) -> Void

    init(place: FinderWindowState.Place, sentences: [String], log: @escaping (String) -> Void) {
        self.place = place
        self.sentences = sentences.map(Self.words)
        self.log = log
    }

    func beginUtterance() {
        utterance += 1
        isUnderstood = false
    }

    func note(_ event: String, at time: ContinuousClock.Instant = .now, utterance: Int? = nil) {
        let ms = start.duration(to: time) / .milliseconds(1)
        log("finder-voice: \(String(format: "%.1f", ms)) #\(utterance ?? self.utterance) \(event)")
    }

    func note(_ event: FinderCheckReport.Event) {
        if case .understood = event { isUnderstood = true }
        note(FinderCheckReport.label(event))
    }

    /// Which of the sentences this is, counted from 1, or 0 for none.
    func number(of transcript: String) -> Int {
        (sentences.firstIndex(of: Self.words(transcript)) ?? -1) + 1
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }
}

/// When the user's voice was last heard, from the sound alone. Fed on the
/// audio thread and read on the main one.
nonisolated final class BuddyVoiceMeter: @unchecked Sendable {
    struct Reading: Equatable, Sendable {
        let voiceEnd: ContinuousClock.Instant
        /// Sound after this never reached the recognizer.
        let audioEnd: ContinuousClock.Instant
        /// The quietest moments against the loudest. Near zero the room was
        /// too loud to tell where the voice ended.
        let noiseDecibels: Double
    }

    private let lock = NSLock()
    private var slices: [(end: ContinuousClock.Instant, level: Float)] = []

    func reset() {
        lock.withLock { slices = [] }
    }

    /// `time` is when the buffer arrived, so its last sample is that old.
    func add(_ buffer: AVAudioPCMBuffer, at time: ContinuousClock.Instant = .now) {
        guard let samples = buffer.floatChannelData?[0], buffer.format.sampleRate > 0 else { return }
        let count = Int(buffer.frameLength)
        let slice = max(1, Int(buffer.format.sampleRate / 100))
        var added: [(ContinuousClock.Instant, Float)] = []
        for from in stride(from: 0, to: count, by: slice) {
            let to = min(from + slice, count)
            var sum: Float = 0
            for index in from..<to { sum += samples[index] * samples[index] }
            let age = Double(count - to) / buffer.format.sampleRate
            added.append((time - .seconds(age), (sum / Float(to - from)).squareRoot()))
        }
        lock.withLock { slices += added }
    }

    var reading: Reading? {
        let slices = lock.withLock { self.slices }
        guard let last = slices.last, let peak = slices.map(\.level).max(), peak > 0,
              let voice = slices.last(where: { $0.level >= peak / 10 }) else { return nil }
        let quiet = slices.map(\.level).sorted()[slices.count / 10]
        return Reading(
            voiceEnd: voice.end,
            audioEnd: last.end,
            noiseDecibels: 20 * log10(Double(max(quiet, peak / 100_000) / peak))
        )
    }
}
#endif
