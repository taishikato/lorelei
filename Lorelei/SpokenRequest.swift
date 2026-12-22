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
        case stop
        case endSession
    }

    enum Question: String, Sendable {
        case sortByWhat = "Sort by what?"
        case again = "Say that again?"
    }

    /// Words that wait for the rest of their sentence.
    private(set) var unfinished = ""
    /// The last request, in case the next words turn out to be its end.
    private var last: (text: String, ended: ContinuousClock.Instant)?
    private var question: Question?

    /// Parts closer than this can still be one sentence.
    private static let sameBreath = Duration.milliseconds(1500)

    mutating func hear(
        _ words: String, began: ContinuousClock.Instant, ended: ContinuousClock.Instant, isMoreComing: Bool = false
    ) -> Meaning {
        // 'Stop', and after a short pause what they want instead.
        let words = words.replacingOccurrences(
            of: "^(stop|cancel that|never ?mind|forget it)[.,!]? +(?=(show|sort|make|put|switch|use|as)\\b)", with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        let spoken = Self.plain(words)
        guard !spoken.isEmpty else { return .nothing }
        if Self.endings.contains(spoken) {
            forget()
            return .endSession
        }
        // Said right after a request, it is heard as one sentence with it.
        if Self.stops.contains(spoken) || Self.matches("\\b(stop|cancel that|never ?mind|forget it)( please)?$", spoken) {
            forget()
            return .stop
        }

        // 'No' and then a pause is not 'no icons'.
        let pause = Self.matches("\\b(no|wait|actually|sorry)$", Self.plain(unfinished)) ? ", " : " "
        var text = unfinished.isEmpty ? words : unfinished + pause + words
        if unfinished.isEmpty, let last, last.ended.duration(to: began) < Self.sameBreath,
           Self.matches("\\b(\(Self.negation))\\b", Self.plain(last.text)) {
            // 'Do not sort these', 'by size'. Alone the rest says the opposite.
            text = last.text + " " + words
        }
        if question == .sortByWhat, Self.matches("^(by |the |file )*(\\w+ )?(\(Self.sortKeys))( \\w+)?$", spoken) {
            text = "sort by " + Self.stripped("^by ", spoken)
        }
        let sentence = Self.plain(text)
        if isMoreComing || Self.openings.contains(sentence) || Self.matches("\\b(\(Self.openEnds))$", sentence) {
            unfinished = text
            return .unfinished
        }
        unfinished = ""
        // 'And open the first one', right after a request, is one as well.
        let goesOn = last.map { $0.ended.duration(to: began) < Self.sameBreath } ?? false
        guard Self.isRequest(sentence) || goesOn && Self.matches("^(and|then|also|but)\\b", sentence) else {
            last = nil
            return .nothing
        }
        question = nil
        last = (text, ended)
        return .request(text, isAddressed: goesOn || Self.isAddressed(sentence))
    }

    /// The next words repeat what was heard so far, before a short pause.
    mutating func hearAgain() {
        unfinished = ""
        last = nil
    }

    /// The rest of the sentence did not come. What to ask, if it matters.
    /// 'Sword by' over a request can only have been 'sort by'.
    mutating func giveUpWaiting(isCorrecting: Bool) -> Question? {
        defer { unfinished = "" }
        let text = Self.plain(unfinished)
        guard Self.matches("\\bby( file| date)?$", text),
              isCorrecting || Self.matches("\\b(sort|order|arrang|organi|actually|wait|instead)", text) else { return nil }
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

    /// The question is no longer on screen.
    mutating func dropQuestion() {
        question = nil
    }

    mutating func forget() {
        self = SpokenRequest()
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
        "in", "into", "to", "with", "the", "a", "an", "my", "of", "don't", "do not", "not", "without", "you know",
        "by date", "by file"
    ].joined(separator: "|")
    /// Nothing yet on their own, but a fine end to a sentence.
    private static let openings: Set<String> = [
        "hmm", "ok", "okay", "hey", "please", "lorelei", "hey lorelei", "sort", "sort this", "sort these", "order",
        "arrange", "organize", "show", "show me", "show this", "show this folder", "switch", "change", "make",
        "make it", "put", "i want", "can you", "could you", "would you", "this", "this folder"
    ]

    /// Shaped like something one asks of Finder. 'Wrong size' and 'the third
    /// column' are said all day.
    private static func isRequest(_ text: String) -> Bool {
        FinderPhraseParser.parse(text) != nil || requestShapes.contains { matches($0, text) }
    }

    private static let requestShapes = [
        "\\b(sort|order|arrang|organi|group|line)\\w* .*\\b(by|according|alphabetical\\w*|when|together|first|last)\\b",
        "\\bby (\\w+ ){0,3}(name|size|kind|type|date|tags?|modified|created|added|opened)\\b",
        "\\b(as|to|into|in|use|show|just|want|make it) ((a|an|the|my|simple|plain) )*(icons?|list|rows?|table|columns|gallery|grid)\\b",
        "\\b(icons?|list|columns?|gallery|grid) (view|instead|please)\\b",
        "\\b(finder|(this|these|the|my) (folder|files?|window|items))\\b",
        "\\b(the|this) (view|sort|sorting|order)\\b",
        "\\b(newest|oldest|latest|biggest|largest|smallest)\\b.*\\b(first|last|top)\\b",
        "\\b(sorting|sort (it|this|these|them))\\b"
    ]

    private static func isAddressed(_ text: String) -> Bool {
        matches(
            "\\b(finder|(this|my) (folder|window)|(this|these|my) files?|(list|icons?|columns?|gallery) view"
                + "|as (a list|icons|columns)|(sort|sorted|order|ordered|arrange|arranged) (\\w+ )?by)\\b",
            text
        )
    }

    private static let sortKeys = "name|size|kind|type|date|tags?|modified|created|added|opened"

    private static func stripped(_ pattern: String, _ text: String) -> String {
        text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
    }

    private static func plain(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .joined(separator: " ")
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
}
