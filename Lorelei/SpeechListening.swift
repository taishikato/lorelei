//
//  SpeechListening.swift
//  Lorelei
//

import AVFoundation
import Foundation
import os
import Speech

nonisolated enum HeardSpeech: Equatable, Sendable {
    case voiceBegan(ContinuousClock.Instant)
    case words(String?, began: ContinuousClock.Instant, ended: ContinuousClock.Instant, together: Together? = nil)
    case failed

    /// Words next to a short pause are often misheard without the other side
    /// of it.
    struct Together: Equatable, Sendable {
        let words: String
        let began: ContinuousClock.Instant
    }
}

@MainActor
protocol SpeechListening: AnyObject {
    var level: Float { get }
    func start(vocabulary: [String], onHeard: @escaping @MainActor (HeardSpeech) -> Void) async throws
    func mute()
    func unmute() throws
    func stop()
}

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
        try unmute()
        do {
            try await engine.open(vocabulary: vocabulary)
        } catch {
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

    private var parts: [Part] = []
    private var open: [Word] = []
    private var droppedThrough: Int64 = 0

    var ends: [Int64] { parts.map(\.end) }

    mutating func pause(
        at end: Int64, from start: Int64 = 0, began: ContinuousClock.Instant, ended: ContinuousClock.Instant
    ) {
        parts.append(Part(start: start, end: end, began: began, ended: ended))
    }

    mutating func add(_ word: Word) {
        guard word.start >= droppedThrough else { return }
        if let part = parts.firstIndex(where: { word.start < $0.end }) {
            parts[part].words.append(word)
        } else {
            open.append(word)
        }
    }

    mutating func finish(through end: Int64) -> [HeardSpeech] {
        take(through: end).map { part in
            .words(
                part.words.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines),
                began: part.began, ended: part.ended
            )
        }
    }

    mutating func forget(before start: Int64) {
        open.removeAll { $0.start < start }
    }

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
            droppedThrough = part.end
            part.words = (open.filter { $0.start < part.end } + part.words).filter { $0.start >= part.start }
            open.removeAll { $0.start < part.end }
            taken.append(part)
        }
        return taken
    }
}

nonisolated struct SpeechQueue {
    private var waiting: [(words: String?, began: ContinuousClock.Instant, ended: ContinuousClock.Instant)] = []
    private var before: [ContinuousClock.Instant: ContinuousClock.Instant] = [:]
    private var together: [ContinuousClock.Instant: String] = [:]

    mutating func expect(_ voice: ContinuousClock.Instant, togetherWith before: ContinuousClock.Instant) {
        self.before[voice] = before
    }

    mutating func add(_ words: String?, began: ContinuousClock.Instant, ended: ContinuousClock.Instant) {
        waiting.append((words, began, ended))
    }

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

nonisolated final class SpeechEngine: Sendable {
    private struct Slice: Sendable {
        let samples: [Int16]
        let level: Float
        let heardAt: ContinuousClock.Instant
    }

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
        let isSecond: Bool
    }

    private struct State {
        var loudness = Loudness()
        var detector = VoiceActivityDetector()
        var converter: BuddyAudioBufferConverter?
        var leftover: [Int16] = []
        var recent: [Slice] = []
        var trailing = 0
        var hasLostBeginning = false
        var began = ContinuousClock.now
        var start: Int64 = 0
        var previous: Voice?
        var fed: Int64 = 0
        var level: Float = 0
        var parts = SpeechParts()
        var pairs = SpeechParts()
        var queue = SpeechQueue()
        var recognizers: [Ear: Recognizer] = [:]
        var waiting: [AVAudioPCMBuffer] = []
        var isClosed = false
    }

    private static let rate = 16_000.0
    private static let sliceSamples = Int(rate * VoiceActivityDetector.sliceSeconds)
    private static let recentSlices = 15
    private static let slicesToPromptFinalizing = 10
    static let longestWait = Int(12 / VoiceActivityDetector.sliceSeconds)
    private static let finalizingTimeout = Duration.seconds(1)
    /// Results can arrive just after the call that asked for them returns.
    private static let grace = Duration.milliseconds(60)
    private static let shortPause = Duration.milliseconds(400)
    private static let samplesNeverAskedFor: Int64 = 1
    private static let pairTimeout = Duration.milliseconds(300)

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let heard: AsyncStream<HeardSpeech>.Continuation
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!

    init(heard: AsyncStream<HeardSpeech>.Continuation) {
        self.heard = heard
    }

    var level: Float { state.withLockUnchecked { $0.level } }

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

    private func hear(_ slice: Slice, _ state: inout State) -> [(Ear, Int64)] {
        state.level = slice.level
        let wasSpeaking = state.detector.isSpeaking
        let event = state.detector.hear(slice.level)
        if wasSpeaking {
            if !state.hasLostBeginning { feed(slice, &state) }
            if state.hasLostBeginning {
                guard event == .paused else { return [] }
                state.hasLostBeginning = false
                heard.yield(.words(nil, began: state.began, ended: slice.heardAt))
                return []
            }
        } else if state.trailing > 0 {
            state.trailing -= 1
            feed(slice, &state)
            state.hasLostBeginning = false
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
            guard let previous = state.previous, !previous.isSecond, !goesOn(from: previous, state) else { return [] }
            state.pairs.forget(before: state.start)
            return [(.whole, previous.end)]
        case .paused:
            state.trailing = Self.slicesToPromptFinalizing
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
            state.parts.giveUp(at: state.fed).forEach { heard.yield($0) }
            forgetSound(&state)
            state.hasLostBeginning = true
        }
    }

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
                try await analyzer.finalize(through: CMTime(value: end - Self.samplesNeverAskedFor, timescale: CMTimeScale(Self.rate)))
                try await Task.sleep(for: Self.grace)
                deliver(from: ear) { $0.finish(through: end) }
            } catch {
                deliver(from: ear) { $0.giveUp(at: end) }
            }
        }
        Task {
            try? await Task.sleep(for: ear == .quick ? Self.finalizingTimeout : Self.pairTimeout)
            deliver(from: ear) { $0.giveUp(at: end) }
        }
    }

    private func take(_ words: SpeechParts.Word, from ear: Ear, finalizedThrough: Int64) {
        deliver(from: ear) { parts in
            parts.add(words)
            return parts.finish(through: finalizedThrough + Self.samplesNeverAskedFor)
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
            state.hasLostBeginning = false
            forgetSound(&state)
            state.level = 0
            return state.fed
        }
        if end > 0 { Ear.allCases.forEach { finalize($0, through: end) } }
    }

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
