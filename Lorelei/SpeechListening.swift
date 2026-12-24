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
    case words(String?, began: ContinuousClock.Instant, ended: ContinuousClock.Instant, together: Together? = nil)
    /// The recognizer is gone and nothing more will be heard.
    case failed

    /// A voice and the one just before it, heard as one. Words next to a
    /// short pause are often misheard without the other side of it.
    struct Together: Equatable, Sendable {
        let words: String
        /// When the voice before began.
        let began: ContinuousClock.Instant
    }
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
    private let capture: any LiveAudioCapturing
    private var engine: SpeechEngine?
    private var forwarding: Task<Void, Never>?

    init(capture: any LiveAudioCapturing) {
        self.capture = capture
        capture.onLost = { [weak self] in self?.engine?.fail() }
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
            // Another session may have begun since.
            if self.engine === engine { stop() }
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
        let start: Int64
        let end: Int64
        let began: ContinuousClock.Instant
        let ended: ContinuousClock.Instant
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

    var ends: [Int64] { parts.map(\.end) }

    /// Words from before `start` belong to nobody.
    mutating func pause(
        at end: Int64, from start: Int64 = 0, began: ContinuousClock.Instant, ended: ContinuousClock.Instant
    ) {
        parts.append(Part(start: start, end: end, began: began, ended: ended))
    }

    /// Words belong to the part they start in, also when that part is gone.
    /// The recognizer rounds their end up, past the end of the part.
    mutating func add(_ word: Word) {
        guard word.start >= droppedThrough else { return }
        if let part = parts.firstIndex(where: { word.start < $0.end }) {
            parts[part].words.append(word)
        } else {
            open.append(word)
        }
    }

    /// The parts whose words are all there.
    mutating func finish(through end: Int64) -> [HeardSpeech] {
        take(through: end).map { part in
            .words(
                part.words.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines),
                began: part.began, ended: part.ended
            )
        }
    }

    /// Nobody will ask for words from before this place.
    mutating func forget(before start: Int64) {
        open.removeAll { $0.start < start }
    }

    /// The parts the recognizer should have finished by now.
    mutating func giveUp(at end: Int64) -> [HeardSpeech] {
        take(through: end).map { .words(nil, began: $0.began, ended: $0.ended) }
    }

    mutating func drop(through end: Int64) {
        parts = []
        open = []
        droppedThrough = end
    }

    private mutating func take(through end: Int64) -> [Part] {
        var taken: [Part] = []
        while var part = parts.first, part.end <= end {
            parts.removeFirst()
            // A word that comes later still belongs here, not to what follows.
            droppedThrough = part.end
            part.words = (open.filter { $0.start < part.end } + part.words).filter { $0.start >= part.start }
            open.removeAll { $0.start < part.end }
            taken.append(part)
        }
        return taken
    }
}

/// Hands out words in the order they were said. Those that are also heard
/// together with the voice before wait for that.
nonisolated struct SpeechQueue {
    private var waiting: [(words: String?, began: ContinuousClock.Instant, ended: ContinuousClock.Instant)] = []
    /// When the voice before a voice began, for voices that wait.
    private var before: [ContinuousClock.Instant: ContinuousClock.Instant] = [:]
    private var together: [ContinuousClock.Instant: String] = [:]

    mutating func expect(_ voice: ContinuousClock.Instant, togetherWith before: ContinuousClock.Instant) {
        self.before[voice] = before
    }

    mutating func add(_ words: String?, began: ContinuousClock.Instant, ended: ContinuousClock.Instant) {
        waiting.append((words, began, ended))
    }

    /// Nil when it did not come in time.
    mutating func settle(_ voice: ContinuousClock.Instant, together words: String?) {
        guard before[voice] != nil else { return }
        if let words, !words.isEmpty { together[voice] = words } else { before[voice] = nil }
    }

    mutating func next() -> [HeardSpeech] {
        var ready: [HeardSpeech] = []
        while let first = waiting.first {
            let words = together.removeValue(forKey: first.began)
            if before[first.began] != nil, words == nil { break }
            let began = before.removeValue(forKey: first.began)
            waiting.removeFirst()
            ready.append(.words(
                first.words, began: first.began, ended: first.ended,
                together: words.flatMap { words in began.map { .init(words: words, began: $0) } }
            ))
        }
        return ready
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

    /// Apple's recognizer twice, on the same sound. One is made to finish at
    /// every pause, so that a request is carried out at once. The other keeps
    /// the words around a short pause together.
    private enum Ear: CaseIterable { case quick, whole }

    private struct Recognizer {
        let analyzer: SpeechAnalyzer
        let input: AsyncStream<AnalyzerInput>.Continuation

        func close() async {
            input.finish()
            await analyzer.cancelAndFinishNow()
        }
    }

    private struct Voice {
        let began: ContinuousClock.Instant
        let ended: ContinuousClock.Instant
        let start: Int64
        let end: Int64
        /// Heard together with the one before it.
        let isSecond: Bool
    }

    private struct State {
        var loudness = Loudness()
        var detector = VoiceActivityDetector()
        var converter: BuddyAudioBufferConverter?
        var leftover: [Int16] = []
        /// The moment before a voice was noticed, which has its first sound.
        var recent: [Slice] = []
        /// Slices still to give to the recognizer after a pause.
        var trailing = 0
        /// The rest of this voice is not listened to: its beginning is lost.
        var isIgnoring = false
        var began = ContinuousClock.now
        /// Where the voice that began last starts.
        var start: Int64 = 0
        /// The last voice that ended.
        var previous: Voice?
        var fed: Int64 = 0
        var level: Float = 0
        var parts = SpeechParts()
        /// Two voices each, for the recognizer that hears them together.
        var pairs = SpeechParts()
        var queue = SpeechQueue()
        var recognizers: [Ear: Recognizer] = [:]
        /// Speech from before the recognizers were ready.
        var waiting: [AVAudioPCMBuffer] = []
        var isClosed = false
    }

    private static let rate = 16_000.0
    private static let sliceSamples = Int(rate * VoiceActivityDetector.sliceSeconds)
    private static let recentSlices = 15
    /// Asked to finalize with nothing more coming in, the recognizer often
    /// does not answer until something does.
    private static let trailingSlices = 10
    /// How much waits for the recognizer to get ready.
    static let longestWait = Int(12 / VoiceActivityDetector.sliceSeconds)
    /// Finalizing takes well under 0.1 s. Much longer means it is stuck.
    private static let patience = Duration.seconds(1)
    /// Results can arrive just after the call that asked for them returns.
    private static let grace = Duration.milliseconds(60)
    /// A longer pause is no part of a sentence that hangs together.
    private static let shortPause = Duration.milliseconds(400)
    /// Hearing two voices together is worth no more waiting than this.
    private static let pairPatience = Duration.milliseconds(300)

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
            Double(state.waiting.count + state.recent.count) * VoiceActivityDetector.sliceSeconds
        }
    }

    func open(vocabulary: [String]) async throws {
        async let quick = result(of: { try await self.recognizer(.quick, vocabulary: vocabulary) })
        async let whole = result(of: { try await self.recognizer(.whole, vocabulary: vocabulary) })
        let results = await [Ear.quick: quick, .whole: whole]
        let recognizers: [Ear: Recognizer]
        do {
            recognizers = try results.mapValues { try $0.get() }
        } catch {
            for case .success(let recognizer) in results.values { await recognizer.close() }
            throw error
        }

        let isClosed = state.withLockUnchecked { state in
            state.recognizers = recognizers
            for buffer in state.waiting { recognizers.values.forEach { $0.input.yield(AnalyzerInput(buffer: buffer)) } }
            state.waiting = []
            return state.isClosed
        }
        if isClosed {
            for recognizer in recognizers.values { await recognizer.close() }
            throw CancellationError()
        }
        // Someone may have finished a sentence already.
        let ends = state.withLockUnchecked { [Ear.quick: $0.parts.ends, .whole: $0.pairs.ends] }
        for (ear, ends) in ends { ends.forEach { finalize(ear, through: $0) } }
    }

    private func result(of open: () async throws -> Recognizer) async -> Result<Recognizer, any Error> {
        do { return .success(try await open()) } catch { return .failure(error) }
    }

    private func recognizer(_ ear: Ear, vocabulary: [String]) async throws -> Recognizer {
        let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
            ?? Locale(identifier: "en-US")
        let transcriber = DictationTranscriber(
            locale: locale,
            contentHints: [.shortForm],
            transcriptionOptions: [.punctuation],
            reportingOptions: [.volatileResults, .frequentFinalization],
            attributeOptions: []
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
                    let words = SpeechParts.Word(
                        text: String(result.text.characters).trimmingCharacters(in: .whitespaces),
                        start: Self.samples(result.range.start), end: Self.samples(result.range.end)
                    )
                    self?.take(words, from: ear, finalizedThrough: Self.samples(result.resultsFinalizationTime))
                }
            } catch {}
            self?.fail()
        }
        try await analyzer.start(inputSequence: stream)
        return Recognizer(analyzer: analyzer, input: input)
    }

    /// Runs on the audio thread.
    func hear(_ buffer: AVAudioPCMBuffer) {
        let now = ContinuousClock.now
        let ends: [(Ear, Int64)] = state.withLockUnchecked { state in
            guard !state.isClosed else { return [] }
            if state.converter == nil { state.converter = BuddyAudioBufferConverter(targetAudioFormat: format) }
            guard let converted = state.converter?.convertIfNeeded(buffer),
                  let samples = converted.int16ChannelData?[0] else { return [] }
            state.leftover += UnsafeBufferPointer(start: samples, count: Int(converted.frameLength))
            var ends: [(Ear, Int64)] = []
            while state.leftover.count >= Self.sliceSamples {
                let samples = Array(state.leftover.prefix(Self.sliceSamples))
                state.leftover.removeFirst(Self.sliceSamples)
                let age = Double(state.leftover.count) / Self.rate
                let slice = Slice(samples: samples, level: state.loudness.hear(samples), heardAt: now - .seconds(age))
                ends += hear(slice, &state)
            }
            return ends
        }
        for (ear, end) in ends { finalize(ear, through: end) }
    }

    /// Who should finish up to where, now that this slice was heard.
    private func hear(_ slice: Slice, _ state: inout State) -> [(Ear, Int64)] {
        state.level = slice.level
        let wasSpeaking = state.detector.isSpeaking
        let event = state.detector.hear(slice.level)
        if wasSpeaking {
            if !state.isIgnoring { feed(slice, &state) }
            if state.isIgnoring {
                guard event == .paused else { return [] }
                state.isIgnoring = false
                heard.yield(.words(nil, began: state.began, ended: slice.heardAt))
                return []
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
            heard.yield(.voiceBegan(state.began))
            state.start = state.fed
            state.recent.forEach { feed($0, &state) }
            state.recent = []
            // What came before is a sentence of its own.
            guard let previous = state.previous, !previous.isSecond, !goesOn(from: previous, state) else { return [] }
            state.pairs.forget(before: state.start)
            return [(.whole, previous.end)]
        case .paused:
            state.trailing = Self.trailingSlices
            let quiet = Double(VoiceActivityDetector.slicesToPause) * VoiceActivityDetector.sliceSeconds
            let ended = slice.heardAt - .seconds(quiet), end = state.fed
            state.parts.pause(at: end, began: state.began, ended: ended)
            let first = state.previous.flatMap { goesOn(from: $0, state) ? $0 : nil }
            state.previous = Voice(began: state.began, ended: ended, start: state.start, end: end, isSecond: first != nil)
            guard let first else { return [(.quick, end)] }
            state.pairs.pause(at: end, from: first.start, began: state.began, ended: ended)
            state.queue.expect(state.began, togetherWith: first.began)
            return [(.quick, end), (.whole, end)]
        case nil:
            return []
        }
    }

    /// Whether the voice that began last goes on from this one. Of three in a
    /// row only two are heard together: nobody knows yet which is the last.
    private func goesOn(from previous: Voice, _ state: State) -> Bool {
        !previous.isSecond && previous.ended.duration(to: state.began) < Self.shortPause
    }

    private func feed(_ slice: Slice, _ state: inout State) {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(slice.samples.count))!
        buffer.frameLength = buffer.frameCapacity
        slice.samples.withUnsafeBufferPointer { samples in
            buffer.int16ChannelData![0].update(from: samples.baseAddress!, count: samples.count)
        }
        state.fed += Int64(slice.samples.count)
        if !state.recognizers.isEmpty {
            state.recognizers.values.forEach { $0.input.yield(AnalyzerInput(buffer: buffer)) }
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
        state.previous = nil
        state.queue = SpeechQueue()
        if state.recognizers.isEmpty {
            state.waiting = []
            state.fed = 0
            state.start = 0
            state.parts = SpeechParts()
            state.pairs = SpeechParts()
        } else {
            state.parts.drop(through: state.fed)
            state.pairs.drop(through: state.fed)
        }
    }

    private func finalize(_ ear: Ear, through end: Int64) {
        guard let analyzer = state.withLockUnchecked({ $0.recognizers[ear]?.analyzer }) else { return }
        Task {
            do {
                // At the very end it would wait for sound that comes after.
                try await analyzer.finalize(through: CMTime(value: end - 1, timescale: CMTimeScale(Self.rate)))
                try await Task.sleep(for: Self.grace)
                deliver(from: ear) { $0.finish(through: end) }
            } catch {
                // Some words may be missing.
                deliver(from: ear) { $0.giveUp(at: end) }
            }
        }
        Task {
            try? await Task.sleep(for: ear == .quick ? Self.patience : Self.pairPatience)
            deliver(from: ear) { $0.giveUp(at: end) }
        }
    }

    private func take(_ words: SpeechParts.Word, from ear: Ear, finalizedThrough: Int64) {
        deliver(from: ear) { parts in
            parts.add(words)
            // The last sample is never asked for, so it is not reported either.
            return parts.finish(through: finalizedThrough + 1)
        }
    }

    private func deliver(from ear: Ear, _ finished: (inout SpeechParts) -> [HeardSpeech]) {
        state.withLockUnchecked { state in
            let finished = ear == .quick ? finished(&state.parts) : finished(&state.pairs)
            for case .words(let words, let began, let ended, _) in finished {
                switch ear {
                case .quick: state.queue.add(words, began: began, ended: ended)
                case .whole: state.queue.settle(began, together: words)
                }
            }
            state.queue.next().forEach { heard.yield($0) }
        }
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
        if end > 0 { Ear.allCases.forEach { finalize($0, through: end) } }
    }

    /// Nothing more will be heard.
    func fail() {
        let wasOpen = state.withLockUnchecked { state in
            defer { state.isClosed = true }
            return !state.isClosed
        }
        if wasOpen { heard.yield(.failed) }
    }

    func close() {
        let analyzers = state.withLockUnchecked { state in
            state.isClosed = true
            state.recognizers.values.forEach { $0.input.finish() }
            forgetSound(&state)
            defer { state.recognizers = [:] }
            return state.recognizers.values.map(\.analyzer)
        }
        heard.finish()
        Task { for analyzer in analyzers { await analyzer.cancelAndFinishNow() } }
    }

    private static func samples(_ time: CMTime) -> Int64 {
        time.isNumeric ? time.convertScale(CMTimeScale(rate), method: .roundHalfAwayFromZero).value : 0
    }
}
