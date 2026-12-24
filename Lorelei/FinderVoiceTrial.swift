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
    /// A file for the recognized words, only when the user agreed to it. They
    /// go nowhere else, the log included.
    var wordsFile: String?
}

/// The only window a trial may touch. Whoever looks and finds another one
/// ends the trial, and nothing is sent after that.
@MainActor
final class FinderTrialWindow: FinderWindowControlling {
    private let window: any FinderWindowControlling
    private let place: FinderWindowState.Place
    private let onLost: () -> Void
    private var isLost = false

    init(_ window: any FinderWindowControlling, place: FinderWindowState.Place, onLost: @escaping () -> Void) {
        self.window = window
        self.place = place
        self.onLost = onLost
    }

    var isFinderInFront: Bool {
        let isInFront = window.isFinderInFront
        if !isInFront { lose() }
        return isInFront
    }

    func read() -> FinderWindowState? {
        let state = window.read()
        check(state?.place)
        return state
    }

    func placeNow() -> FinderWindowState.Place? {
        let now = window.placeNow()
        check(now)
        return now
    }

    func press(_ step: FinderStep) -> Bool {
        !isLost && window.press(step)
    }

    private func check(_ now: FinderWindowState.Place?) {
        if FinderCheckPlace(now, comparedWith: place) == .lost { lose() }
    }

    private func lose() {
        guard !isLost else { return }
        isLost = true
        onLost()
    }
}

/// One line per event, all on one clock. The log never gets a word that was said.
@MainActor
final class FinderVoiceTrial {
    let place: FinderWindowState.Place
    /// Counts the presses that were taken, or in a session the voices.
    private(set) var utterance = 0
    private var voices: [ContinuousClock.Instant] = []
    /// The voice whose request is being carried out.
    private var requested = 0
    private(set) var isUnderstood = false
    private let sentences: [[String]]
    private let start = ContinuousClock.now
    private let log: (String) -> Void
    private let wordsFile: String?

    init(place: FinderWindowState.Place, request: FinderVoiceTrialRequest, log: @escaping (String) -> Void) {
        self.place = place
        sentences = request.sentences.map(Self.words)
        wordsFile = request.wordsFile
        self.log = log
        if let wordsFile, FileManager.default.isWritableFile(atPath: wordsFile) { note("keeps words") }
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
        note(FinderCheckReport.label(event), utterance: voices.isEmpty ? nil : requested)
    }

    /// Nothing on the screen moves while the main thread is stuck, whatever
    /// the session has got to by then.
    func watchMainThread(longerThan limit: Duration = .milliseconds(50)) {
        Task.detached(priority: .high) { [weak self] in
            while self != nil {
                let asked = ContinuousClock.now
                await MainActor.run {}
                let stuck = asked.duration(to: .now)
                if stuck > limit { await self?.note("stuck \(Int(stuck / .milliseconds(1)))", at: asked) }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    /// The quietest and the loudest sound of each second. Tells a noisy room
    /// from a voice that was not understood.
    func watchSound(_ level: @escaping @MainActor () -> Float) {
        Task { [weak self] in
            while self != nil {
                var levels: [Float] = []
                for _ in 0..<50 {
                    levels.append(level())
                    try? await Task.sleep(for: .milliseconds(20))
                }
                guard let quietest = levels.min(), let loudest = levels.max(), loudest > 0 else { continue }
                self?.note(String(format: "sound %.4f to %.4f", quietest, loudest))
            }
        }
    }

    // MARK: A whole session

    func hear(_ speech: HeardSpeech) {
        switch speech {
        case .voiceBegan(let began):
            voices.append(began)
            utterance = voices.count
            note("voice began", at: began)
        case .words(let words, let began, let ended, let together):
            utterance = (voices.firstIndex(of: began) ?? -1) + 1
            note("voice ended", at: ended)
            if let words { keep(words) }
            if let together { keep("with the one before: \(together.words)") }
            note(words.map {
                $0.isEmpty ? "no words" : "words sentence=\([$0, together?.words ?? ""].map(number(of:)).max()!)"
            } ?? "words cut short")
        case .failed:
            note("recognizer failed")
        }
    }

    private func keep(_ words: String) {
        guard let wordsFile, let file = FileHandle(forWritingAtPath: wordsFile) else { return }
        file.seekToEndOfFile()
        file.write(Data("#\(utterance) \(words)\n".utf8))
        try? file.close()
    }

    /// What the session made of it. The end of a request comes after other
    /// voices may have been heard.
    /// Only then is the window looked at: a look takes time, and the other
    /// events come while the user waits.
    func noteSession(_ event: String, window: () -> String) {
        if event == "request" || event == "go on" { requested = utterance }
        let isEnd = event.hasPrefix("ended")
        note(isEnd ? "\(event) \(window())" : event, utterance: isEnd ? requested : nil)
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
