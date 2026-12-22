//
//  SpeechListening.swift
//  Lorelei
//
//  Hears one thing after another without being told when to stop.
//

import AVFoundation
import Foundation
import os
import Speech

nonisolated enum HeardSpeech: Equatable, Sendable {
    /// Someone started to speak at this moment. What they say comes later.
    case voiceBegan(ContinuousClock.Instant)
    /// Everything that voice said up to a pause. Nil when the recognizer did
    /// not finish, so the end may be missing. Empty when it heard no words.
    case words(String?, began: ContinuousClock.Instant, ended: ContinuousClock.Instant)
    /// The recognizer is gone and nothing more will be heard.
    case failed
}

@MainActor
protocol SpeechListening: AnyObject {
    /// Loudness of the last sound, from 0 to 1, for the waveform.
    var level: Float { get }
    /// `vocabulary` are phrases to expect, in the user's words.
    func start(vocabulary: [String], onHeard: @escaping @MainActor (HeardSpeech) -> Void) async throws
    /// Turns the microphone off. What was being said is dropped.
    func mute()
    func unmute() throws
    func stop()
}

/// Apple's recognizer kept open for a whole session. Long silence is kept
/// from it: that costs power, and it can make words out of silence.
@MainActor
final class AppleSpeechListener: SpeechListening {
    private let capture: any BuddyAudioCapturing
    private var engine: SpeechEngine?
    private var forwarding: Task<Void, Never>?

    init(capture: any BuddyAudioCapturing) {
        self.capture = capture
    }

    var level: Float { engine?.level ?? 0 }

    func start(vocabulary: [String], onHeard: @escaping @MainActor (HeardSpeech) -> Void) async throws {
        let (heard, continuation) = AsyncStream<HeardSpeech>.makeStream()
        let engine = SpeechEngine(heard: continuation)
        self.engine = engine
        forwarding = Task {
            for await speech in heard { onHeard(speech) }
        }
        // Sound first: the recognizer takes a moment, and people start to
        // speak as soon as they press the shortcut.
        try unmute()
        do {
            try await engine.open(vocabulary: vocabulary)
        } catch {
            stop()
            throw error
        }
    }

    func mute() {
        capture.stop()
        engine?.dropSpeech()
    }

    func unmute() throws {
        guard let engine else { return }
        do {
            try capture.start { buffer in engine.hear(buffer) }
        } catch {
            capture.stop()
            throw error
        }
    }

    func stop() {
        capture.stop()
        forwarding?.cancel()
        forwarding = nil
        engine?.close()
        engine = nil
    }
}

/// Puts finished words back together with the speech they came from. Places
/// are counted in samples given to the recognizer.
nonisolated struct SpeechParts {
    private struct Part {
        let end: Int64
        let began: ContinuousClock.Instant
        let ended: ContinuousClock.Instant
        /// What was said before this was only played again.
        let newFrom: Int64
        var words: [Word] = []
    }

    struct Word {
        let text: String
        let start: Int64
        let end: Int64
    }

    /// Speech up to a pause, oldest first, waiting for its words.
    private var parts: [Part] = []
    /// Words of the speech that goes on.
    private var open: [Word] = []
    private var droppedThrough: Int64 = 0
    /// The words of the last finished part.
    private var before: [String] = []

    var ends: [Int64] { parts.map(\.end) }

    mutating func pause(
        at end: Int64, newFrom: Int64 = 0, began: ContinuousClock.Instant, ended: ContinuousClock.Instant
    ) {
        parts.append(Part(end: end, began: began, ended: ended, newFrom: newFrom))
    }

    /// Words belong to the part they start in. The recognizer rounds their
    /// end up, past the end of the part.
    mutating func add(_ word: Word) {
        guard (word.start + word.end) / 2 >= droppedThrough else { return }
        if let part = parts.firstIndex(where: { word.start < $0.end }) {
            parts[part].words.append(word)
        } else {
            open.append(word)
        }
    }

    /// The parts whose words are all there.
    mutating func finish(through end: Int64) -> [HeardSpeech] {
        take(through: end).map { part in
            let text = part.words.map { newText(of: $0, in: part) }.joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            before = Self.words(in: text)
            return .words(text, began: part.began, ended: part.ended)
        }
    }

    /// The parts the recognizer should have finished by now.
    mutating func giveUp(at end: Int64) -> [HeardSpeech] {
        before = []
        return take(through: end).map { .words(nil, began: $0.began, ended: $0.ended) }
    }

    mutating func drop(through end: Int64) {
        parts = []
        open = []
        before = []
        droppedThrough = end
    }

    private mutating func take(through end: Int64) -> [Part] {
        var taken: [Part] = []
        while var part = parts.first, part.end <= end {
            parts.removeFirst()
            // A word that comes later still belongs here, not to what follows.
            droppedThrough = part.end
            part.words = open.filter { $0.start < part.end } + part.words
            open.removeAll { $0.start < part.end }
            taken.append(part)
        }
        return taken
    }

    /// What was said after the pause.
    private func newText(of word: Word, in part: Part) -> String {
        // A phrase from the vocabulary, such as 'stop listening', comes as
        // one even with a pause inside. What of it was heard before is old.
        let words = word.text.split(separator: " ")
        if words.count > 1, word.start < part.newFrom, word.end > part.newFrom + Self.clearlyAfter {
            let plain = Self.words(in: word.text)
            for count in (1..<words.count).reversed() where plain.count == words.count
                && before.suffix(count) == plain.prefix(count) {
                return " " + words.dropFirst(count).joined(separator: " ")
            }
        }
        // A word can be reported as long as the silence next to it, so its
        // middle tells on which side of the pause it is.
        return (word.start + word.end) / 2 >= part.newFrom ? word.text : ""
    }

    /// A tenth of a second.
    private static let clearlyAfter: Int64 = 1_600

    private static func words(in text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }
}

/// Everything between the microphone and the words. Runs off the main
/// thread, so a busy app does not miss a voice. It hears of it only once the
/// main thread is free.
nonisolated final class SpeechEngine: Sendable {
    private struct Slice: Sendable {
        let samples: [Int16]
        let level: Float
        let heardAt: ContinuousClock.Instant
    }

    private struct State {
        var detector = VoiceActivityDetector()
        var converter: BuddyAudioBufferConverter?
        var leftover: [Int16] = []
        /// The moment before a voice was noticed, which has its first sound.
        var recent: [Slice] = []
        /// Slices still to give to the recognizer after a pause.
        var trailing = 0
        /// The sound of the current sentence, short pauses included. Empty
        /// once it got too long to play again.
        var sentence: [Slice] = []
        var isTooLong = false
        /// The rest of this voice is not listened to: its beginning is lost.
        var isIgnoring = false
        var newFrom: Int64 = 0
        var began = ContinuousClock.now
        var ended = ContinuousClock.now
        var fed: Int64 = 0
        var level: Float = 0
        var parts = SpeechParts()
        var analyzer: SpeechAnalyzer?
        var input: AsyncStream<AnalyzerInput>.Continuation?
        /// Speech from before the recognizer was ready.
        var waiting: [AVAudioPCMBuffer] = []
        var isClosed = false
    }

    private static let rate = 16_000.0
    private static let sliceSamples = Int(rate * VoiceActivityDetector.sliceSeconds)
    private static let recentSlices = 15
    /// Asked to finalize with nothing more coming in, the recognizer often
    /// does not answer until something does.
    private static let trailingSlices = 10
    /// After a pause shorter than this the sentence goes on. Its second half
    /// alone is often misheard, so the recognizer gets the first half again
    /// as well. That happens while the user speaks and delays nothing.
    private static let sameSentence = Duration.seconds(1)
    /// Enough to hear the rest well. More of it would come back late.
    static let longestSentence = Int(6 / VoiceActivityDetector.sliceSeconds)
    /// How much waits for the recognizer to get ready.
    static let longestWait = Int(12 / VoiceActivityDetector.sliceSeconds)
    /// Finalizing takes well under 0.1 s. Much longer means it is stuck.
    private static let patience = Duration.seconds(1)
    /// Results can arrive just after the call that asked for them returns.
    private static let grace = Duration.milliseconds(60)

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let heard: AsyncStream<HeardSpeech>.Continuation
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!

    init(heard: AsyncStream<HeardSpeech>.Continuation) {
        self.heard = heard
    }

    var level: Float { state.withLockUnchecked { $0.level } }

    /// Seconds of sound in memory that the recognizer has not taken over.
    var keptSeconds: Double {
        state.withLockUnchecked { state in
            Double(state.sentence.count + state.waiting.count + state.recent.count) * VoiceActivityDetector.sliceSeconds
        }
    }

    func open(vocabulary: [String]) async throws {
        let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
            ?? Locale(identifier: "en-US")
        let transcriber = DictationTranscriber(
            locale: locale,
            contentHints: [.shortForm],
            transcriptionOptions: [.punctuation],
            reportingOptions: [.volatileResults, .frequentFinalization],
            attributeOptions: [.audioTimeRange]
        )
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: .init(priority: .userInitiated, modelRetention: .processLifetime)
        )
        let context = AnalysisContext()
        context.contextualStrings[.general] = vocabulary
        try await analyzer.setContext(context)
        try await analyzer.prepareToAnalyze(in: format)
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()

        Task { [weak self] in
            do {
                for try await result in transcriber.results where result.isFinal {
                    let words = result.text.runs.map { run in
                        let range = run.audioTimeRange ?? result.range
                        return SpeechParts.Word(
                            text: String(result.text[run.range].characters),
                            start: Self.samples(range.start), end: Self.samples(range.end)
                        )
                    }
                    self?.take(words, finalizedThrough: Self.samples(result.resultsFinalizationTime))
                }
            } catch {}
            self?.fail()
        }
        try await analyzer.start(inputSequence: stream)

        let isClosed = state.withLockUnchecked { state in
            state.analyzer = analyzer
            state.input = input
            for buffer in state.waiting { input.yield(AnalyzerInput(buffer: buffer)) }
            state.waiting = []
            return state.isClosed
        }
        if isClosed {
            input.finish()
            await analyzer.cancelAndFinishNow()
            return
        }
        // Someone may have finished a sentence already.
        for end in state.withLockUnchecked({ $0.parts.ends }) { finalize(through: end) }
    }

    /// Runs on the audio thread.
    func hear(_ buffer: AVAudioPCMBuffer) {
        let now = ContinuousClock.now
        let ends: [Int64] = state.withLockUnchecked { state in
            guard !state.isClosed else { return [] }
            if state.converter == nil { state.converter = BuddyAudioBufferConverter(targetAudioFormat: format) }
            guard let converted = state.converter?.convertIfNeeded(buffer),
                  let samples = converted.int16ChannelData?[0] else { return [] }
            state.leftover += UnsafeBufferPointer(start: samples, count: Int(converted.frameLength))
            var ends: [Int64] = []
            while state.leftover.count >= Self.sliceSamples {
                let samples = Array(state.leftover.prefix(Self.sliceSamples))
                state.leftover.removeFirst(Self.sliceSamples)
                let age = Double(state.leftover.count) / Self.rate
                let slice = Slice(samples: samples, level: Self.level(samples), heardAt: now - .seconds(age))
                if let end = hear(slice, &state) { ends.append(end) }
            }
            return ends
        }
        for end in ends { finalize(through: end) }
    }

    /// The end of a part, when this slice completed a pause.
    private func hear(_ slice: Slice, _ state: inout State) -> Int64? {
        state.level = slice.level
        let wasSpeaking = state.detector.isSpeaking
        let event = state.detector.hear(slice.level)
        if wasSpeaking {
            if !state.isIgnoring { feed(slice, &state) }
            if state.isIgnoring {
                guard event == .paused else { return nil }
                state.isIgnoring = false
                heard.yield(.words(nil, began: state.began, ended: slice.heardAt))
                return nil
            }
        } else if state.trailing > 0 {
            state.trailing -= 1
            feed(slice, &state)
            // Nobody was speaking.
            state.isIgnoring = false
        } else {
            state.recent.append(slice)
            if state.recent.count > Self.recentSlices { state.recent.removeFirst() }
        }
        switch event {
        case .began:
            state.trailing = 0
            let unnoticed = Double(VoiceActivityDetector.slicesToBegin) * VoiceActivityDetector.sliceSeconds
            state.began = slice.heardAt - .seconds(unnoticed)
            let sentence = state.sentence
            state.sentence = []
            state.isTooLong = false
            heard.yield(.voiceBegan(state.began))
            for slice in sentence where !state.isIgnoring { feed(slice, &state) }
            guard !state.isIgnoring else { return nil }
            // The pause ends here, so half of it back is silence for sure.
            state.newFrom = state.fed - Int64(Self.sliceSamples * VoiceActivityDetector.slicesToPause / 2)
            state.recent.forEach { feed($0, &state) }
            state.recent = []
            return nil
        case .paused:
            state.trailing = Self.trailingSlices
            let quiet = Double(VoiceActivityDetector.slicesToPause) * VoiceActivityDetector.sliceSeconds
            state.ended = slice.heardAt - .seconds(quiet)
            state.parts.pause(at: state.fed, newFrom: state.newFrom, began: state.began, ended: state.ended)
            return state.fed
        case nil:
            if !state.detector.isSpeaking, state.ended.duration(to: slice.heardAt) > Self.sameSentence {
                state.sentence = []
            }
            return nil
        }
    }

    private func feed(_ slice: Slice, _ state: inout State) {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(slice.samples.count))!
        buffer.frameLength = buffer.frameCapacity
        slice.samples.withUnsafeBufferPointer { samples in
            buffer.int16ChannelData![0].update(from: samples.baseAddress!, count: samples.count)
        }
        state.fed += Int64(slice.samples.count)
        if state.sentence.count >= Self.longestSentence { state.isTooLong = true }
        if state.isTooLong { state.sentence = [] } else { state.sentence.append(slice) }
        if let input = state.input {
            input.yield(AnalyzerInput(buffer: buffer))
        } else if state.waiting.count < Self.longestWait {
            state.waiting.append(buffer)
        } else {
            // The recognizer is not coming. Without its beginning the rest
            // could pass for a request of its own.
            state.parts.giveUp(at: state.fed).forEach { heard.yield($0) }
            forgetSound(&state)
            state.isIgnoring = true
        }
    }

    /// Before the recognizer is there, its time starts over as well.
    private func forgetSound(_ state: inout State) {
        state.recent = []
        state.trailing = 0
        state.sentence = []
        state.isTooLong = false
        if state.input == nil {
            state.waiting = []
            state.fed = 0
            state.newFrom = 0
            state.parts = SpeechParts()
        } else {
            state.parts.drop(through: state.fed)
        }
    }

    private func finalize(through end: Int64) {
        guard let analyzer = state.withLockUnchecked({ $0.analyzer }) else { return }
        Task {
            do {
                // At the very end it would wait for sound that comes after.
                try await analyzer.finalize(through: CMTime(value: end - 1, timescale: CMTimeScale(Self.rate)))
                try await Task.sleep(for: Self.grace)
                complete(through: end)
            } catch {
                // Some words may be missing.
                giveUp(at: end)
            }
        }
        Task {
            try? await Task.sleep(for: Self.patience)
            giveUp(at: end)
        }
    }

    private func take(_ words: [SpeechParts.Word], finalizedThrough: Int64) {
        state.withLockUnchecked { state in
            words.forEach { state.parts.add($0) }
            // The last sample is never asked for, so it is not reported either.
            state.parts.finish(through: finalizedThrough + 1).forEach { heard.yield($0) }
        }
    }

    private func complete(through end: Int64) {
        state.withLockUnchecked { state in state.parts.finish(through: end).forEach { heard.yield($0) } }
    }

    private func giveUp(at end: Int64) {
        state.withLockUnchecked { state in state.parts.giveUp(at: end).forEach { heard.yield($0) } }
    }

    func dropSpeech() {
        let end = state.withLockUnchecked { state in
            state.detector = VoiceActivityDetector()
            state.leftover = []
            state.isIgnoring = false
            forgetSound(&state)
            state.level = 0
            return state.fed
        }
        // Or what is said next would be joined to it and dropped too.
        if end > 0 { finalize(through: end) }
    }

    private func fail() {
        let wasOpen = state.withLockUnchecked { state in
            defer { state.isClosed = true }
            return !state.isClosed
        }
        if wasOpen { heard.yield(.failed) }
    }

    func close() {
        let analyzer = state.withLockUnchecked { state in
            state.isClosed = true
            state.input?.finish()
            forgetSound(&state)
            defer { state.analyzer = nil }
            return state.analyzer
        }
        heard.finish()
        Task { await analyzer?.cancelAndFinishNow() }
    }

    private static func samples(_ time: CMTime) -> Int64 {
        time.isNumeric ? time.convertScale(CMTimeScale(rate), method: .roundHalfAwayFromZero).value : 0
    }

    private static func level(_ samples: [Int16]) -> Float {
        let sum = samples.reduce(Float(0)) { $0 + Float($1) * Float($1) }
        return (sum / Float(max(samples.count, 1))).squareRoot() / 32_768
    }
}
