//
//  SpokenRequest.swift
//  Lorelei
//
//  Decides, at every pause, whether what was said is a request yet. Nobody
//  presses a key to say so any more.
//

import Foundation

nonisolated struct SpokenRequest: Sendable {
    enum Meaning: Equatable, Sendable {
        /// No words, or nothing to do with Finder.
        case nothing
        /// It sounds unfinished, so the next words belong to it.
        case unfinished
        /// `isAddressed` is false when it could as well be said to someone in
        /// the room, so an answer to it would only be in the way.
        case request(String, isAddressed: Bool)
        /// 'Please' or 'so I can see them', right after a request. It takes
        /// nothing back.
        case goOn
        /// It takes something back, and what it wants instead is not clear.
        /// Asked again, one can answer with 'by tags' alone.
        case unclear
        case stop
        case endSession
    }

    enum Question: String, Sendable {
        case sortByWhat = "Sort by what?"
        case whichView = "Which view?"
        case again = "Say that again?"

        init(about part: FinderPart) { self = part == .view ? .whichView : .sortByWhat }

        /// The part of a request it is about. Nil when it is about all of it.
        var part: FinderPart? {
            switch self {
            case .whichView: .view
            case .sortByWhat: .sort
            case .again: nil
            }
        }
    }

    /// Words that wait for the rest of their sentence, for a while.
    private var unfinished: Unfinished?
    private struct Unfinished {
        var text = ""
        /// `text` without the last voice, and when that voice began. Nil when
        /// it was put together some other way.
        var before = ""
        var began: ContinuousClock.Instant?
        var asks: ContinuousClock.Instant
        var until: ContinuousClock.Instant
    }

    /// The last request, which short words such as 'by name' can go on from.
    /// Gone once someone talks about something else.
    private var last: (text: String, began: ContinuousClock.Instant, ended: ContinuousClock.Instant, isForFinder: Bool, isTopic: Bool)?
    /// What was said to someone else, which 'and ...' goes on with.
    private var talk: (text: String, began: ContinuousClock.Instant, ended: ContinuousClock.Instant)?
    private(set) var question: Question?
    private var stopped: ContinuousClock.Instant?

    /// How long an unfinished sentence waits before it is asked about. A
    /// request can go on for longer than that, talk cannot.
    private let patience: Duration
    /// Parts closer than this can still be one sentence.
    private static let sameBreath = Duration.milliseconds(1500)
    /// How long a request can be corrected in a few words.
    private static let sameTopic = Duration.seconds(30)
    /// How long 'sorry, I meant' is surely about the last request.
    private static let correcting = Duration.seconds(4)

    init(patience: Duration = .milliseconds(1500)) {
        self.patience = patience
    }

    var isAsking: Bool { question != nil }

    /// When to ask for the rest of an unfinished sentence.
    var asksAt: ContinuousClock.Instant? { unfinished?.asks }

    /// `together` is this voice and the one before it, heard as one. It is
    /// the better reading of the two when they are one sentence.
    mutating func hear(
        _ words: String, began: ContinuousClock.Instant, ended: ContinuousClock.Instant, isMoreComing: Bool = false,
        together: HeardSpeech.Together? = nil
    ) -> Meaning {
        let spoken = Self.plain(words)
        let isLostNegation = spoken.isEmpty && Self.isNegated(Self.plain(together?.words ?? ""))
        guard !spoken.isEmpty || isLostNegation else { return .nothing }
        // 'Stop' may have been obeyed already, before 'listening' was said.
        let isRestOfStop = stopped.map { $0.duration(to: began) < Self.sameBreath } ?? false
        stopped = nil
        if Self.endings.contains(spoken) || isRestOfStop && Self.matches("^listen(ing)?( now| please)?$", spoken) {
            forget()
            return .endSession
        }
        // Said right after a request, it is heard as one sentence with it.
        if Self.stops.contains(spoken) || [spoken, Self.plain(together?.words ?? "")].contains(where: {
            Self.matches("\\b(stop|cancel that|never ?mind|forget it)( please)?$", $0)
        }) {
            forget()
            stopped = ended
            return .stop
        }

        if let unfinished, began > unfinished.until {
            // The rest never came. Unless it was a request, or a pause before
            // one, it was talk after all.
            let text = Self.plain(unfinished.text)
            if !text.isEmpty, !Self.isBegun(text), !Self.matches("\(Self.lead)$", text + " ") { last = nil }
            self.unfinished = nil
        }
        let isSameBreath = last.map { $0.ended.duration(to: began) < Self.sameBreath } ?? false
        let isThanks = (unfinished?.text ?? "").isEmpty && isSameBreath
            && (Self.matches("^(please|thanks|thank you|for me)( (please|thanks|thank you))?$", spoken) || Self.isReason(spoken))
        // 'Oh.' is no change of topic, and what follows may correct it.
        if Self.matches("^((\(Self.fillers)) )+$", spoken + " "), !isThanks {
            let until = max(unfinished?.until ?? ended, ended + patience)
            var waiting = unfinished ?? Unfinished(asks: until, until: until)
            waiting.asks = ended + patience
            waiting.until = until
            unfinished = waiting
            return .unfinished
        }
        // Talk is no answer, and its second half could pass for one.
        if let question, !Self.isAnswer(spoken, to: question) { dropQuestion() }
        if isThanks { return .goOn }

        var text = words, before: String? = ""
        // After a long pause the old half is all that was heard of a request
        // that is now said again, or of another one.
        if let old = unfinished, began > old.asks, Self.isBegun(spoken), spoken.wholeMatch(of: Self.viewAnswer) == nil,
           case let half = Self.plain(old.text), Self.isBegun(half), !Self.isNegated(half) {
            unfinished = nil
        }
        // 'Sort by' and then 'no, icons' does not sort by anything.
        let startsOver = unfinished.map { question != nil || Self.isBegun(Self.plain($0.text)) && !Self.isNegated(Self.plain($0.text)) } ?? false
            && Self.correction(in: spoken) != nil
        // 'No.' and 'Icons.' ask for icons, and 'no icons' does not.
        let isCorrecting = unfinished.map { Self.matches("\(Self.lead)$", Self.plain($0.text) + " ") } ?? false
        if let unfinished, !unfinished.text.isEmpty, !startsOver {
            let first = Self.plain(unfinished.text)
            // 'No' and then a pause is not 'no icons'. The recognizer's
            // commas do not tell the two apart, a pause does.
            let pause = isCorrecting && Self.matches("\\b(\(Self.doubtful))$", first) ? " wait, "
                : Self.matches("\\b(no|wait|actually|sorry)$", first) ? ", " : " "
            before = Self.open(unfinished.text) + pause
            text = Self.open(unfinished.text) + pause + words
            // Heard as one, 'no' has no pause after it.
            if let together, together.began == unfinished.began, !isCorrecting {
                switch Self.better(whole: unfinished.before + together.words, parts: text) {
                case .whole:
                    text = unfinished.before + together.words
                    before = nil
                case .parts: break
                case .neither: return askAgain()
                }
            }
        } else if let together, let last, together.began == last.began,
                  case let parts = last.text + " " + words, case let better = Self.better(whole: together.words, parts: parts),
                  better != .parts,
                  case let isLost = Self.hasLostNegation(parts, in: Self.withoutCorrections(together.words))
                      || Self.refuses(Self.withoutCorrections(together.words), whatIsWantedIn: words),
                  isLost || Self.matches("^(and|then|also|but)\\b", spoken) {
            if better == .neither { return askAgain() }
            if isLost, let doubt = Self.doubt(endingIn: together.words) {
                text = doubt
            } else {
                // 'Sort by name' was carried out and 'but don't' only began.
                text = together.words
                before = nil
            }
        } else if let last, isSameBreath, Self.matches("^view\\b", spoken),
                  Self.matches("\\b(icons?|list|columns?|gallery)$", Self.plain(last.text)) {
            // 'Show this as a list', 'view and sort it by size'.
            text = Self.open(last.text) + " " + words
            before = nil
        } else if let last, isSameBreath, Self.matches("\\b(\(Self.negation))\\b", Self.plain(last.text)),
                  FinderEvidence.namesAnything(in: spoken), !Self.isInstruction(spoken),
                  !Self.matches("\(Self.lead)(\(Self.story))\\b", spoken) {
            // 'Do not sort these', 'by size'. Alone the rest says the opposite.
            text = Self.open(last.text) + " " + words
            before = nil
        }
        if let talk, talk.ended.duration(to: began) < Self.sameBreath, Self.matches("^(and|or|but|then|so)\\b", Self.plain(text)) {
            text = Self.open(talk.text) + " " + text
            before = before.map { Self.open(talk.text) + " " + $0 }
            if let together, together.began == talk.began {
                switch Self.better(whole: together.words, parts: text) {
                case .whole:
                    text = together.words
                    before = nil
                case .parts: break
                case .neither: return askAgain()
                }
            }
        }
        talk = nil
        let hasTopic = question != nil
            || (last.map { $0.isTopic && $0.ended.duration(to: began) < Self.sameTopic } ?? false)
        switch isMoreComing ? nil : Self.correction(in: Self.plain(text)) {
        case .wanted(let whole) where hasTopic:
            text = whole
        case .takenBack where hasTopic:
            forget()
            return .stop
        case .doubtful(let next) where hasTopic || Self.matches("\\b(\(Self.finderOnly))\\b", spoken):
            forget()
            question = next
            return .unclear
        default:
            break
        }
        if question == .sortByWhat, Self.matches(Self.sortAnswer, spoken) {
            text = "sort by " + spoken.replacingOccurrences(of: "^(by|my) ", with: "", options: .regularExpression)
        }
        if question == .whichView, let name = spoken.firstMatch(of: Self.viewAnswer)?.output.name { text = "\(name) view" }
        // 'No, sort by date' and 'no sort' sound the same. Only one says how.
        text = text.replacingOccurrences(
            of: "(^|\\b(actually|wait|oh|sorry),? )no (?=(sort|order|arrange|show|make|put|switch|use|change)\\b.*\\b(by|as|to|in)\\b)",
            with: "$1no, ", options: [.regularExpression, .caseInsensitive]
        )
        let sentence = Self.plain(text)
        if isMoreComing || Self.isOpen(sentence) {
            unfinished = Unfinished(
                text: text, before: before ?? "", began: before == nil ? nil : began,
                asks: ended + patience, until: ended + (Self.isBegun(sentence) ? patience * 3 : patience)
            )
            return .unfinished
        }
        unfinished = nil

        // 'And open the first one', right after a request, is one as well.
        let goesOn = isSameBreath && [sentence, spoken].contains { Self.matches("^(and|then|also|but)\\b", $0) }
        guard goesOn || Self.isInstruction(sentence)
                || hasTopic && (Self.isShort(sentence) || isCorrecting && Self.isShort(spoken)) || Self.isQuestion(sentence)
        else {
            // 'No worries' is no correction, and nothing may answer it.
            let isAboutFinder = Self.matches(Self.exactName, sentence)
                && Self.matches("\\b(by|my|as|view|instead|i (mean|meant))\\b", sentence)
            if isCorrecting || isAboutFinder, Self.takesBack(sentence),
               let last, last.isForFinder, last.ended.duration(to: began) < Self.correcting {
                forget()
                // After a misheard 'do not ...', 'by size' may be what is not wanted.
                if isAboutFinder, !Self.isNegated(sentence) { question = .again }
                return .unclear
            }
            last = nil
            talk = (text, began, ended)
            return .nothing
        }
        question = nil
        let isAddressed = isSameBreath || Self.isAddressed(sentence)
        // 'Do not sort these' is no reason to sort them by what is said next.
        last = (text, began, ended, goesOn || Self.isAddressed(sentence), !Self.isNegated(sentence))
        return .request(text, isAddressed: isAddressed)
    }

    /// What became of the last request. Short words go on from one that was
    /// carried out, or that was surely meant for Finder. 'By name' after
    /// 'I can't do that in Finder yet.' is an answer.
    mutating func settle(_ outcome: FinderOutcome) {
        switch outcome {
        case .done, .already: last?.isTopic = true
        case .unclear, .stopped: last?.isTopic = false
        // 'Put the lunch orders in a list' is half a request as well, and a
        // word overheard next would complete it.
        case .incomplete(let part) where last?.isForFinder == true: question = Question(about: part)
        default: if last?.isForFinder == false { last?.isTopic = false }
        }
    }

    /// A request that waited only for the voice after it.
    var wholeRequest: String? {
        guard let text = unfinished?.text, case let sentence = Self.plain(text),
              !Self.isOpen(sentence), Self.isInstruction(sentence) else { return nil }
        return text
    }

    /// The rest of the sentence did not come. What to ask, if it matters.
    /// 'Sword by' over a request can only have been 'sort by'.
    mutating func giveUpWaiting(isCorrecting: Bool) -> Question? {
        if let question { return question }
        let text = Self.plain(unfinished?.text ?? "")
        let isSort = Self.matches("\(Self.lead)(\(Self.wrapper) )?(sort|sorting|order|ordering|arrange|organize)\\b", text)
        if Self.matches(Self.viewToCome, text) {
            unfinished?.until = .now + .seconds(60)
            question = .whichView
            return question
        }
        guard isSort || Self.matches("\\bby( file| date)?$", text),
              isCorrecting || isSort
                || Self.matches("\\b(actually|wait|instead)\\b", text) && last != nil else { return nil }
        // The answer can be the rest of the sentence, for as long as this is asked.
        unfinished?.until = .now + .seconds(60)
        question = .sortByWhat
        return question
    }

    /// Something after a correction was not understood.
    mutating func askAgain(after earlier: String) -> Question {
        let next: Question = Self.matches("\\b(sort|order|arrange|organize)|\\bby\\b", Self.plain(earlier))
            ? .sortByWhat : .again
        question = next
        return next
    }

    /// The two readings of what was said contradict each other.
    private mutating func askAgain() -> Meaning {
        forget()
        question = .again
        return .unclear
    }

    /// The question is no longer on screen.
    mutating func dropQuestion() {
        if question != nil { unfinished = nil }
        question = nil
    }

    /// Nothing heard so far counts for what comes next.
    mutating func forget() {
        unfinished = nil
        last = nil
        talk = nil
        question = nil
    }

    private static let stops: Set<String> = [
        "stop", "stop it", "stop that", "stop stop", "cancel", "cancel that", "never mind", "nevermind", "forget it",
        "stop please", "please stop"
    ]
    private static let endings: Set<String> = [
        "stop listening", "you can stop listening", "stop listening please", "please stop listening",
        "stop listening now", "goodbye lorelei", "bye lorelei"
    ]
    private static let negation = "don't|do not|not|never|without|stop|no"
    /// Ways to end that promise more to come.
    private static let openEnds = [
        "actually", "wait", "no", "hold on", "sorry", "i mean", "um", "uh", "and", "then", "or", "but", "by", "as",
        "in", "into", "to", "with", "the", "a", "an", "my", "of", "scratch that", "don't", "do not", "not", "without", "you know",
        "by date", "by file", "how", "what", "which", "when", "their", "its", "each", "every"
    ].joined(separator: "|")
    /// Where talk about other things breaks off before it is whole.
    private static let talkEnds = [
        "said", "says", "say", "saying", "told", "tell", "tells", "asked", "ask", "asks", "(?<!for )me", "him", "her", "us", "i",
        "he", "she", "we", "they", "was", "were", "is", "are", "be", "been", "that", "if", "because", "should", "could",
        "would", "can", "will", "must", "might", "have", "had", "has", "just", "gonna", "wanna", "always", "usually"
    ].joined(separator: "|")
    /// Nothing yet on their own, but a fine end to a sentence.
    private static let openings: Set<String> = [
        "please", "sort", "sort this", "sort these", "order",
        "arrange", "organize", "show", "show me", "show this", "show this folder", "switch", "change", "make",
        "make it", "put", "i want", "can you", "could you", "would you", "this", "this folder"
    ]

    /// More has to come. Talk can stop anywhere: 'she told me to', 'sort by
    /// size' is no request. And 'could you sort these' does not say how.
    private static func isOpen(_ text: String) -> Bool {
        openings.contains(text)
            || matches("\(lead)(\(wrapper) )?(\(changing))( (\(objects)))*$", text)
                && !FinderEvidence.namesAnything(in: text) && !FinderEvidence.asksForMore(in: text)
            || matches("\\b(\(openEnds)|\\w+n't)$", text)
            // Whose words come next. 'To' is easily heard as 'too'.
            || matches("\\b(said|says|told|tells|asked|asks)( \\w+){0,3}$", text)
            || matches("\\b(\(talkEnds))$", text) && !matches("\(lead)(\(wrapper) )?(\(verbs))\\b", text)
    }

    /// 'So I can see the pictures' tells why, unless it says something else
    /// about the window as well.
    private static func isReason(_ text: String) -> Bool {
        matches("^(so|so that|because) (i|we) (can|could|need|want|have)\\b", text)
            && !matches("\\b(\(negation)|actually|wait|instead|sorry)\\b", text) && !requestShapes.contains { matches($0, text) }
    }

    private enum Reading { case whole, parts, neither }

    /// Two readings of the same sound. Either may lose a 'no', and what one
    /// refuses is never done on the word of the other. Otherwise the one with
    /// more words for Finder has misheard fewer of them.
    private static func better(whole: String, parts: String) -> Reading {
        func misses(_ reading: String, _ other: String) -> Bool {
            hasLostNegation(reading, in: other) || refuses(other, whatIsWantedIn: reading)
        }
        switch (misses(parts, whole), misses(whole, parts)) {
        case (true, true): return .neither
        case (true, false): return .whole
        case (false, true): return .parts
        case (false, false): break
        }
        func names(_ text: String) -> Int { plain(text).matches(of: try! Regex(exactName)).count }
        return names(whole) >= names(parts) ? .whole : .parts
    }

    /// What is refused may be misheard, so that only the 'no' tells. 'Stop'
    /// tells nothing here: it may be a misheard 'sort'.
    private static func hasLostNegation(_ reading: String, in other: String) -> Bool {
        func isNegated(_ text: String) -> Bool { matches("\\b(don't|do not|not|never|without|no)\\b", plain(text)) }
        return isNegated(other) && !isNegated(reading)
    }

    private static func refuses(_ text: String, whatIsWantedIn other: String) -> Bool {
        let instead = "\\bno (?=(\\w+ ){1,3}instead\\b)"
        let refused = FinderEvidence.steps(in: plain(text).replacingOccurrences(of: instead, with: "", options: .regularExpression)).refused
        return !refused.isDisjoint(with: FinderEvidence.steps(in: plain(other)).wanted)
    }

    /// Without the 'no' of 'no, by name' and 'no, sort by name', which asks
    /// for the name. 'No icons' keeps it.
    private static func withoutCorrections(_ text: String) -> String {
        plain(text).replacingOccurrences(
            of: "\\bno (?=(by|as|in|the|that|this|a|an|no|wait|sorry|actually|i mean|i meant)\\b|(\\w+ ){1,3}instead\\b"
                + "|(sort|order|arrange|show|make|put|switch|use|change)\\b.*\\b(by|as|to|in)\\b)",
            with: "", options: .regularExpression
        )
    }

    /// The end of 'sort by name, no icons', if it may also be 'no, icons'.
    private static func doubt(endingIn text: String) -> String? {
        let text = plain(text)
        guard let no = text.range(of: "\\bno (?!.*\\bno )", options: .regularExpression),
              case .doubtful = correction(in: String(text[no.lowerBound...])) else { return nil }
        return String(text[no.lowerBound...])
    }

    private static func isNegated(_ text: String) -> Bool {
        matches("\\b(don't|do not|not|never|without|stop)\\b", text)
    }

    /// 'Actually no, sword by tags'. 'No, I told him' is said to someone else.
    private static func takesBack(_ text: String) -> Bool {
        afterCue(text).map { !$0.isEmpty && !matches("^(\(story))\\b", $0) } ?? false
    }

    /// What it means to say one name, and nothing else, after a cue.
    private enum Correction {
        /// 'Sorry, I meant size', made whole.
        case wanted(String)
        /// 'Never mind the list' asks for nothing else.
        case takenBack
        /// 'No icons' and 'no, icons' sound the same.
        case doubtful(Question)
    }

    /// 'No, one size fits all' has more than a name in it and is none of these.
    private static func correction(in text: String) -> Correction? {
        guard let rest = afterCue(text) else { return nil }
        let cues = text.dropLast(rest.count).trimmingCharacters(in: .whitespaces)
        let name = rest.replacingOccurrences(
            of: "^(about |by |as |in |the |that |this |a |an )+|( please| instead)*$", with: "", options: .regularExpression
        )
        let whole: String, question: Question
        switch name {
        case "icon", "icons", "icon view", "icons view": (whole, question) = ("icon view", .whichView)
        case "list", "list view": (whole, question) = ("list view", .whichView)
        case "gallery", "gallery view": (whole, question) = ("gallery view", .whichView)
        case "column", "columns", "column view", "columns view": (whole, question) = ("column view", .whichView)
        case _ where matches("^(\(sortNames))$", name): (whole, question) = ("sort by \(name)", .sortByWhat)
        default: return nil
        }
        if matches("\\b(\(retraction))$", cues) {
            if matches("^(about )?(the|that|this) ", rest) { return .takenBack }
            return matches(" instead\\b", rest) ? .wanted(whole) : .doubtful(question)
        }
        // 'No the list' and 'no by size' are not English, so there was a pause.
        let isDoubtful = matches("\\bno$", cues) && !matches("^(by|as|in|the|that|this|a|an) | instead\\b", rest)
        return isDoubtful ? .doubtful(question) : .wanted(whole)
    }

    /// What follows 'sorry', 'no, wait' and the like. Nil without them.
    private static func afterCue(_ text: String) -> String? {
        let text = text + " "
        guard let lead = text.range(of: Self.lead, options: .regularExpression),
              matches("\\b(\(cue)) ", String(text[lead])) else { return nil }
        return text[lead.upperBound...].trimmingCharacters(in: .whitespaces)
    }

    private static func isAnswer(_ text: String, to question: Question) -> Bool {
        isOpen(text) || matches(sortAnswer, text)
            || question == .whichView && (text.contains(viewAnswer) || matches("^([a-z']+ ){1,3}view$", text))
            || (matches(exactName, text) || matches("\(lead)(by|as|in|into|to)\\b", text) && FinderEvidence.namesAnything(in: text))
                && !matches("\(lead)(\(story))\\b", text)
    }

    private static func isBegun(_ text: String) -> Bool {
        matches("\(lead)(\(wrapper) )?(\(changing))\\b", text)
    }

    /// Asks for something in Finder from its first word on. 'They lined the
    /// pumpkins up by size' has the words of a request and tells a story.
    private static func isInstruction(_ text: String) -> Bool {
        guard FinderPhraseParser.parse(text) != nil || requestShapes.contains(where: { matches($0, text) }) else {
            return false
        }
        return matches("\(lead)((\(wrapper) )?(\(verbs))|(\(wish)) (\(things)))\\b", text)
            || matches("\\b(\(finderOnly))\\b", text) && !matches("\(lead)(\(story))\\b", text)
    }

    /// 'By name', 'as a list'. Anyone in the room says that too, so it needs
    /// a request or a question to go on from.
    private static func isShort(_ text: String) -> Bool {
        (FinderPhraseParser.parse(text) != nil || requestShapes.contains { matches($0, text) })
            && matches("\(lead)(just |maybe |rather )?(\(ways)|(\(pronouns))( (folder|files?|window|ones?))?( \\w+ed)? (by|as|in|into|to)|name|size|kind|type|date|tags?|alphabet\\w*)\\b", text)
    }

    private static func isQuestion(_ text: String) -> Bool {
        matches("\(lead)(is|are|was|how|what|whats|what's|which|where|did|does|do|am)\\b", text)
            && matches("\\b(sorted|sorting|sort order|view|(sort|order|arrange|organize) (this|these|it|them|by|the|my))\\b", text)
            && matches("\\b(this|these|it|they|finder|folder|window|files|view|i)\\b", text)
    }

    /// Said before getting to the point.
    private static let lead = "^((\(fillers)|\(cue)|and|then|also|but|now|please|finder|you know|just|maybe|let's see) )*"
    /// The part of it that takes back what was said before.
    private static let cue = "actually|no|nope|wait|hold on|hang on|sorry|i mean|i meant|on second thought|instead|\(retraction)"
    /// These can also be about the very thing that is named next.
    private static let retraction = "never mind|nevermind|scratch that|forget it"
    private static let doubtful = "no|\(retraction)"
    /// The part of it that says nothing at all.
    private static let fillers = "um|uh|hmm|oh|ah|er|ok|okay|hey|alright|all right|right|so|well|lorelei|yeah|yes|great|good|perfect"
        + "|cool|nice|thanks|thank you"
    private static let wrapper = "(((can|could|would|will) (you|we|i)|do you think you (can|could)|would you mind|do you mind|go ahead and"
        + "|let's|lets|let me|i (want|need|wanna)( you)?( to)?|i'd (like|love|prefer|rather)( you)?( to)?"
        + "|i would (like|love|prefer|rather)( you)?( to)?|we need to|try|try to|how about|what about|why don't you|why don't we)"
        + "( please| just| maybe| also| quickly| go ahead and)*)"
    /// What one tells Finder to do with a view or an order.
    private static let verbs = "(sort|sorting|order|ordering|arrange|arranging|organize|organizing|group|grouping|reorder|re-sort|resort)"
        + "( (it|this|these|them|those|everything|all|all of (it|this|these|them)|by|in|into|as|according|alphabetically"
        + "|((the|my|all|all the|these|this|those|every) )?(whole |entire |finder |current |open )*(\(content))\\w*)\\b|$)"
        + "|line (this|these|it|them|everything|the files) up|list (this|these|it|them|everything|(the|my) files)"
        + "|show|see|view|switch|switching|change|changing|flip|make|put|putting|display|use|using|give me|turn|set|go|keep|leave|stay|pull|pop|bring|have (it|this|these|them|everything)|lay|sorting (just|and|but)|do (it|this|that|them|by|name|size|kind|date|icons|list|columns|gallery)"
        + "|forget|skip|cancel|drop|lose|scratch|scrap|ignore|stop|don't|do not|open|delete|remove|rename|move|copy|undo"
    /// The verbs that say nothing without a view or an order.
    private static let changing = "sort|sorting|sorted|order|ordering|arrange|arranging|organize|organizing|group|line (this|these|it|them)"
        + "|show|see|view|switch|switching|change|changing|flip|make|put|putting|pop|display|turn|set|list"
    /// What can stand between such a verb and how it should be.
    private static let objects = "me|it|this|these|them|those|that|everything|all|of|the|my|whole|entire|current|front|here|in|to|into"
        + "|over|back|up|out|on|please|just|sorted|ordered|arranged|(\(content))\\w*"
    /// What a folder holds. 'Sort the laundry by size' is not for Finder.
    private static let content = "file|folder|finder|window|item|thing|stuff|document|doc|pdf|photo|picture|image|video|song|download"
        + "|screenshot|app|content|icon|list|view|project|one|invoice|receipt|note|recording"
    /// Words nobody needs for anything else, so any verb will do.
    private static let finderOnly = "(icons?|list|columns?|gallery) view|date (last )?(opened|modified|created|added)|finder"
    /// How people begin to tell or ask something.
    private static let story = "(?!i (want|need|would)|i'd)(i|i'm|i've|i'll|he|she|we|they|you|it|its|it's|that's|there|my|our|his|her|their|the|a|an"
        + "|this (is|was|has)|these (are|were)|did|does|do (you|we|they|i)|has|have (you|we|they)|had|was|were|is|are|who|when|why"
        + "|if|because|remember|everyone|everybody|somebody|someone|nobody|people|mom|dad)"
    private static let wish = "\(wrapper)|i (want|need)|i'd (like|love|prefer|rather)|i would (like|love|prefer|rather)|how about|what about"
    private static let things = "\(ways)|\(pronouns)"
    /// 'This Saturday' and 'it drives me crazy' begin like that too.
    private static let pronouns = "this|these|it|everything"
    private static let ways = "(sorted|ordered|arranged|organized) by|by|as|in|into|to|with|not|icons?|list|columns?|gallery|grid|(an? |the )?(icons?|list|columns?|gallery|grid)"
        + "|newest|oldest|latest|biggest|largest|smallest|most recent"

    private static let requestShapes = [
        "\\b(sort|order|arrang|organi|group|line)\\w* .*\\b(by|according|alphabetical\\w*|when|together|first|last)\\b",
        "\\bby (\\w+ ){0,3}(name|size|kind|type|date|tags?|modified|created|added|opened)\\b",
        "\\b(as|to|into|in|use|show|just|want|make it) ((a|an|the|my|simple|plain) )*(icons?|list|rows?|table|columns|gallery|grid)\\b",
        "\\b(icons?|list|columns?|gallery|grid) (view|instead|please)\\b",
        "\\b(date (last )?(opened|modified|created|added)|(name|size|kind|type|tags?) instead)\\b",
        "\\b(finder|(this|these|the|my) (folder|files?|window|items))\\b",
        "\\b(the|this) (view|sort|sorting|order)\\b",
        "\\b(newest|oldest|latest|biggest|largest|smallest)\\b.*\\b(first|last|top)\\b",
        "\\b(sorting|sort (it|this|these|them))\\b",
        misheardView
    ]
    /// 'Switch to I can view', 'show this as a lift'. A view, whichever it is.
    private static let misheardView = "\\b(to|as|in|into) ([a-z']+ ){1,3}view$"
        + "|\\b(show|view|display) (this|these|it|them|everything) as an? \\w+$"
    /// 'Switch to' or 'show this folder as a', and then nothing.
    private static let viewToCome = "\(lead)(\(wrapper) )?((switch|change|flip)( (it|this|the view|(this|the) (folder|window)))? (to|into)"
        + "|(show|view|display|put) (me )?(this|the|these|my) (folder|files?|window) (as|in|into))( an?| the)?$"
    private static let viewAnswer = /^(?:(?:as|in|into|to|the|an|a|just|maybe) )*(?<name>icons?|list|columns?|gallery)(?: view)?(?: please| instead)*$/

    private static func isAddressed(_ text: String) -> Bool {
        matches(
            "\\b(finder|the view|(this|my) (folder|window)|(this|these|my) files?|(list|icons?|columns?|gallery) view"
                + "|as (a list|icons|columns)|(sort|sorted|order|ordered|arrange|arranged) (\\w+ )?by)\\b|\(misheardView)",
            text
        )
    }

    /// 'By' is easily heard as 'my'.
    private static let sortAnswer = "^(by |my |the |file )*(?!(no|not|never|without) )(\\w+ )?(\(sortKeys))( \\w+){0,2}$"
    /// Not 'no big deal' or 'listen', which only begin like one.
    private static let exactName = "\\b(\(sortKeys)|icons?|list|columns?|gallery)\\b"
    private static let sortKeys = "name|size|kind|type|date|tags?|modified|created|added|opened"
    /// The ones that say all there is to say.
    private static let sortNames = "name|size|kind|type|tags?|date (last )?(modified|created|added|opened)|last (modified|opened)"

    /// The recognizer ends every part with a period, also in mid-sentence.
    /// 'Do not sort these. By size.' would ask for the size.
    private static func open(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".,!?")))
    }

    /// 'Um' only means something at the end, where more is coming.
    private static func plain(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .joined(separator: " ")
            .replacingOccurrences(of: "\\b(um|uh|er|ah|hmm) (?=\\w)", with: "", options: .regularExpression)
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
}
