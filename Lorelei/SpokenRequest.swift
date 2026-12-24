//
//  SpokenRequest.swift
//  Lorelei
//

import Foundation

nonisolated struct SpokenRequest: Sendable {
    enum Meaning: Equatable, Sendable {
        case nothing
        case unfinished
        case request(String, isAddressed: Bool)
        case goOn
        case unclear
        case stop
        case endSession
    }

    enum Question: String, Sendable {
        case sortByWhat = "Sort by what?"
        case whichView = "Which view?"
        case again = "Say that again?"

        init(about part: FinderPart) { self = part == .view ? .whichView : .sortByWhat }

        var part: FinderPart? {
            switch self {
            case .whichView: .view
            case .sortByWhat: .sort
            case .again: nil
            }
        }
    }

    private var unfinished: Unfinished?
    private struct Unfinished {
        var text = ""
        var before = ""
        var began: ContinuousClock.Instant?
        var asks: ContinuousClock.Instant
        var until: ContinuousClock.Instant
    }

    private var last: (text: String, began: ContinuousClock.Instant, ended: ContinuousClock.Instant, isForFinder: Bool, isTopic: Bool)?
    private var talk: (text: String, began: ContinuousClock.Instant, ended: ContinuousClock.Instant)?
    private(set) var question: Question?
    private var stopped: ContinuousClock.Instant?

    private let patience: Duration
    private static let sameBreath = Duration.milliseconds(1500)
    private static let sameTopic = Duration.seconds(30)
    private static let correcting = Duration.seconds(4)

    init(patience: Duration = .milliseconds(1500)) {
        self.patience = patience
    }

    var isAsking: Bool { question != nil }

    var asksAt: ContinuousClock.Instant? { unfinished?.asks }

    mutating func hear(
        _ words: String, began: ContinuousClock.Instant, ended: ContinuousClock.Instant, isMoreComing: Bool = false,
        together: HeardSpeech.Together? = nil
    ) -> Meaning {
        let spoken = Self.plain(words)
        let isLostNegation = spoken.isEmpty && Self.isNegated(Self.plain(together?.words ?? ""))
        guard !spoken.isEmpty || isLostNegation else { return .nothing }
        let isRestOfStop = stopped.map { $0.duration(to: began) < Self.sameBreath } ?? false
        stopped = nil
        if Self.endings.contains(spoken) || isRestOfStop && Self.matches("^listen(ing)?( now| please)?$", spoken) {
            forget()
            return .endSession
        }
        if Self.stops.contains(spoken) || [spoken, Self.plain(together?.words ?? "")].contains(where: {
            Self.matches("\\b(stop|cancel that|never ?mind|forget it)( please)?$", $0)
        }) {
            forget()
            stopped = ended
            return .stop
        }

        if let unfinished, began > unfinished.until {
            let text = Self.plain(unfinished.text)
            if !text.isEmpty, !Self.isBegun(text), !Self.matches("\(Self.lead)$", text + " ") { last = nil }
            self.unfinished = nil
        }
        let isSameBreath = last.map { $0.ended.duration(to: began) < Self.sameBreath } ?? false
        let isThanks = (unfinished?.text ?? "").isEmpty && isSameBreath
            && (Self.matches("^(please|thanks|thank you|for me)( (please|thanks|thank you))?$", spoken) || Self.isReason(spoken))
        if Self.matches("^((\(Self.fillers)) )+$", spoken + " "), !isThanks {
            let until = max(unfinished?.until ?? ended, ended + patience)
            var waiting = unfinished ?? Unfinished(asks: until, until: until)
            waiting.asks = ended + patience
            waiting.until = until
            unfinished = waiting
            return .unfinished
        }
        if let question, !Self.isAnswer(spoken, to: question) { dropQuestion() }
        if isThanks { return .goOn }

        var text = words, before: String? = ""
        if let old = unfinished, began > old.asks, Self.isBegun(spoken), spoken.wholeMatch(of: Self.viewAnswer) == nil,
           case let half = Self.plain(old.text), Self.isBegun(half), !Self.isNegated(half) {
            unfinished = nil
        }
        let startsOver = unfinished.map { question != nil || Self.isBegun(Self.plain($0.text)) && !Self.isNegated(Self.plain($0.text)) } ?? false
            && Self.correction(in: spoken) != nil
        let isCorrecting = unfinished.map { Self.matches("\(Self.lead)$", Self.plain($0.text) + " ") } ?? false
        if let unfinished, !unfinished.text.isEmpty, !startsOver {
            let first = Self.plain(unfinished.text)
            // 'No' and then a pause is not 'no icons'. The recognizer's
            // commas do not tell the two apart, a pause does.
            let pause = isCorrecting && Self.matches("\\b(\(Self.doubtful))$", first) ? " wait, "
                : Self.matches("\\b(no|wait|actually|sorry)$", first) ? ", " : " "
            before = Self.open(unfinished.text) + pause
            text = Self.open(unfinished.text) + pause + words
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
                text = together.words
                before = nil
            }
        } else if let last, isSameBreath, Self.matches("^view\\b", spoken),
                  Self.matches("\\b(icons?|list|columns?|gallery)$", Self.plain(last.text)) {
            text = Self.open(last.text) + " " + words
            before = nil
        } else if let last, isSameBreath, Self.matches("\\b(\(Self.negation))\\b", Self.plain(last.text)),
                  FinderEvidence.namesAnything(in: spoken), !Self.isInstruction(spoken),
                  !Self.matches("\(Self.lead)(\(Self.story))\\b", spoken) {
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

        let goesOn = isSameBreath && [sentence, spoken].contains { Self.matches("^(and|then|also|but)\\b", $0) }
        guard goesOn || Self.isInstruction(sentence)
                || hasTopic && (Self.isShort(sentence) || isCorrecting && Self.isShort(spoken)) || Self.isQuestion(sentence)
        else {
            let isAboutFinder = Self.matches(Self.exactName, sentence)
                && Self.matches("\\b(by|my|as|view|instead|i (mean|meant))\\b", sentence)
            if isCorrecting || isAboutFinder, Self.takesBack(sentence),
               let last, last.isForFinder, last.ended.duration(to: began) < Self.correcting {
                forget()
                if isAboutFinder, !Self.isNegated(sentence) { question = .again }
                return .unclear
            }
            last = nil
            talk = (text, began, ended)
            return .nothing
        }
        question = nil
        let isAddressed = isSameBreath || Self.isAddressed(sentence)
        last = (text, began, ended, goesOn || Self.isAddressed(sentence), !Self.isNegated(sentence))
        return .request(text, isAddressed: isAddressed)
    }

    mutating func settle(_ outcome: FinderOutcome) {
        switch outcome {
        case .done, .already: last?.isTopic = true
        case .unclear, .stopped: last?.isTopic = false
        case .incomplete(let part) where last?.isForFinder == true: question = Question(about: part)
        default: if last?.isForFinder == false { last?.isTopic = false }
        }
    }

    var wholeRequest: String? {
        guard let text = unfinished?.text, case let sentence = Self.plain(text),
              !Self.isOpen(sentence), Self.isInstruction(sentence) else { return nil }
        return text
    }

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
        unfinished?.until = .now + .seconds(60)
        question = .sortByWhat
        return question
    }

    mutating func askAgain(after earlier: String) -> Question {
        let next: Question = Self.matches("\\b(sort|order|arrange|organize)|\\bby\\b", Self.plain(earlier))
            ? .sortByWhat : .again
        question = next
        return next
    }

    private mutating func askAgain() -> Meaning {
        forget()
        question = .again
        return .unclear
    }

    mutating func dropQuestion() {
        if question != nil { unfinished = nil }
        question = nil
    }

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
    private static let openEnds = [
        "actually", "wait", "no", "hold on", "sorry", "i mean", "um", "uh", "and", "then", "or", "but", "by", "as",
        "in", "into", "to", "with", "the", "a", "an", "my", "of", "scratch that", "don't", "do not", "not", "without", "you know",
        "by date", "by file", "how", "what", "which", "when", "their", "its", "each", "every"
    ].joined(separator: "|")
    private static let talkEnds = [
        "said", "says", "say", "saying", "told", "tell", "tells", "asked", "ask", "asks", "(?<!for )me", "him", "her", "us", "i",
        "he", "she", "we", "they", "was", "were", "is", "are", "be", "been", "that", "if", "because", "should", "could",
        "would", "can", "will", "must", "might", "have", "had", "has", "just", "gonna", "wanna", "always", "usually"
    ].joined(separator: "|")
    private static let openings: Set<String> = [
        "please", "sort", "sort this", "sort these", "order",
        "arrange", "organize", "show", "show me", "show this", "show this folder", "switch", "change", "make",
        "make it", "put", "i want", "can you", "could you", "would you", "this", "this folder"
    ]

    private static func isOpen(_ text: String) -> Bool {
        openings.contains(text)
            || matches("\(lead)(\(wrapper) )?(\(changing))( (\(objects)))*$", text)
                && !FinderEvidence.namesAnything(in: text) && !FinderEvidence.asksForMore(in: text)
            || matches("\\b(\(openEnds)|\\w+n't)$", text)
            || matches("\\b(said|says|told|tells|asked|asks)( \\w+){0,3}$", text)
            || matches("\\b(\(talkEnds))$", text) && !matches("\(lead)(\(wrapper) )?(\(verbs))\\b", text)
    }

    private static func isReason(_ text: String) -> Bool {
        matches("^(so|so that|because) (i|we) (can|could|need|want|have)\\b", text)
            && !matches("\\b(\(negation)|actually|wait|instead|sorry)\\b", text) && !requestShapes.contains { matches($0, text) }
    }

    private enum Reading { case whole, parts, neither }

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

    private static func hasLostNegation(_ reading: String, in other: String) -> Bool {
        func saysNo(_ text: String) -> Bool { matches("\\b(don't|do not|not|never|without|no)\\b", plain(text)) }
        return saysNo(other) && !saysNo(reading)
    }

    private static func refuses(_ text: String, whatIsWantedIn other: String) -> Bool {
        let instead = "\\bno (?=(\\w+ ){1,3}instead\\b)"
        let refused = FinderEvidence.steps(in: plain(text).replacingOccurrences(of: instead, with: "", options: .regularExpression)).refused
        return !refused.isDisjoint(with: FinderEvidence.steps(in: plain(other)).wanted)
    }

    private static func withoutCorrections(_ text: String) -> String {
        plain(text).replacingOccurrences(
            of: "\\bno (?=(by|as|in|the|that|this|a|an|no|wait|sorry|actually|i mean|i meant)\\b|(\\w+ ){1,3}instead\\b"
                + "|(sort|order|arrange|show|make|put|switch|use|change)\\b.*\\b(by|as|to|in)\\b)",
            with: "", options: .regularExpression
        )
    }

    private static func doubt(endingIn text: String) -> String? {
        let text = plain(text)
        guard let no = text.range(of: "\\bno (?!.*\\bno )", options: .regularExpression),
              case .doubtful = correction(in: String(text[no.lowerBound...])) else { return nil }
        return String(text[no.lowerBound...])
    }

    private static func isNegated(_ text: String) -> Bool {
        matches("\\b(don't|do not|not|never|without|stop)\\b", text)
    }

    private static func takesBack(_ text: String) -> Bool {
        afterCue(text).map { !$0.isEmpty && !matches("^(\(story))\\b", $0) } ?? false
    }

    private enum Correction {
        case wanted(String)
        case takenBack
        case doubtful(Question)
    }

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
        let isDoubtful = matches("\\bno$", cues) && !matches("^(by|as|in|the|that|this|a|an) | instead\\b", rest)
        return isDoubtful ? .doubtful(question) : .wanted(whole)
    }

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

    private static func isInstruction(_ text: String) -> Bool {
        guard FinderPhraseParser.parse(text) != nil || requestShapes.contains(where: { matches($0, text) }) else {
            return false
        }
        return matches("\(lead)((\(wrapper) )?(\(verbs))|(\(wish)) (\(things)))\\b", text)
            || matches("\\b(\(finderOnly))\\b", text) && !matches("\(lead)(\(story))\\b", text)
    }

    private static func isShort(_ text: String) -> Bool {
        (FinderPhraseParser.parse(text) != nil || requestShapes.contains { matches($0, text) })
            && matches("\(lead)(just |maybe |rather )?(\(ways)|(\(pronouns))( (folder|files?|window|ones?))?( \\w+ed)? (by|as|in|into|to)|name|size|kind|type|date|tags?|alphabet\\w*)\\b", text)
    }

    private static func isQuestion(_ text: String) -> Bool {
        matches("\(lead)(is|are|was|how|what|whats|what's|which|where|did|does|do|am)\\b", text)
            && matches("\\b(sorted|sorting|sort order|view|(sort|order|arrange|organize) (this|these|it|them|by|the|my))\\b", text)
            && matches("\\b(this|these|it|they|finder|folder|window|files|view|i)\\b", text)
    }

    private static let lead = "^((\(fillers)|\(cue)|and|then|also|but|now|please|finder|you know|just|maybe|let's see) )*"
    private static let cue = "actually|no|nope|wait|hold on|hang on|sorry|i mean|i meant|on second thought|instead|\(retraction)"
    private static let retraction = "never mind|nevermind|scratch that|forget it"
    private static let doubtful = "no|\(retraction)"
    private static let fillers = "um|uh|hmm|oh|ah|er|ok|okay|hey|alright|all right|right|so|well|lorelei|yeah|yes|great|good|perfect"
        + "|cool|nice|thanks|thank you"
    private static let wrapper = "(((can|could|would|will) (you|we|i)|do you think you (can|could)|would you mind|do you mind|go ahead and"
        + "|let's|lets|let me|i (want|need|wanna)( you)?( to)?|i'd (like|love|prefer|rather)( you)?( to)?"
        + "|i would (like|love|prefer|rather)( you)?( to)?|we need to|try|try to|how about|what about|why don't you|why don't we)"
        + "( please| just| maybe| also| quickly| go ahead and)*)"
    private static let verbs = "(sort|sorting|order|ordering|arrange|arranging|organize|organizing|group|grouping|reorder|re-sort|resort)"
        + "( (it|this|these|them|those|everything|all|all of (it|this|these|them)|by|in|into|as|according|alphabetically"
        + "|((the|my|all|all the|these|this|those|every) )?(whole |entire |finder |current |open )*(\(content))\\w*)\\b|$)"
        + "|line (this|these|it|them|everything|the files) up|list (this|these|it|them|everything|(the|my) files)"
        + "|show|see|view|switch|switching|change|changing|flip|make|put|putting|display|use|using|give me|turn|set|go|keep|leave|stay|pull|pop|bring|have (it|this|these|them|everything)|lay|sorting (just|and|but)|do (it|this|that|them|by|name|size|kind|date|icons|list|columns|gallery)"
        + "|forget|skip|cancel|drop|lose|scratch|scrap|ignore|stop|don't|do not|open|delete|remove|rename|move|copy|undo"
    private static let changing = "sort|sorting|sorted|order|ordering|arrange|arranging|organize|organizing|group|line (this|these|it|them)"
        + "|show|see|view|switch|switching|change|changing|flip|make|put|putting|pop|display|turn|set|list"
    private static let objects = "me|it|this|these|them|those|that|everything|all|of|the|my|whole|entire|current|front|here|in|to|into"
        + "|over|back|up|out|on|please|just|sorted|ordered|arranged|(\(content))\\w*"
    private static let content = "file|folder|finder|window|item|thing|stuff|document|doc|pdf|photo|picture|image|video|song|download"
        + "|screenshot|app|content|icon|list|view|project|one|invoice|receipt|note|recording"
    private static let finderOnly = "(icons?|list|columns?|gallery) view|date (last )?(opened|modified|created|added)|finder"
    private static let story = "(?!i (want|need|would)|i'd)(i|i'm|i've|i'll|he|she|we|they|you|it|its|it's|that's|there|my|our|his|her|their|the|a|an"
        + "|this (is|was|has)|these (are|were)|did|does|do (you|we|they|i)|has|have (you|we|they)|had|was|were|is|are|who|when|why"
        + "|if|because|remember|everyone|everybody|somebody|someone|nobody|people|mom|dad)"
    private static let wish = "\(wrapper)|i (want|need)|i'd (like|love|prefer|rather)|i would (like|love|prefer|rather)|how about|what about"
    private static let things = "\(ways)|\(pronouns)"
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
    private static let misheardView = "\\b(to|as|in|into) ([a-z']+ ){1,3}view$"
        + "|\\b(show|view|display) (this|these|it|them|everything) as an? \\w+$"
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

    private static let sortAnswer = "^(by |my |the |file )*(?!(no|not|never|without) )(\\w+ )?(\(sortKeys))( \\w+){0,2}$"
    private static let exactName = "\\b(\(sortKeys)|icons?|list|columns?|gallery)\\b"
    private static let sortKeys = "name|size|kind|type|date|tags?|modified|created|added|opened"
    private static let sortNames = "name|size|kind|type|tags?|date (last )?(modified|created|added|opened)|last (modified|opened)"

    /// The recognizer ends every part with a period, also in mid-sentence.
    private static func open(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".,!?")))
    }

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
