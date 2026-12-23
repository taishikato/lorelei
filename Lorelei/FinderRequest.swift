//
//  FinderRequest.swift
//  Lorelei
//
//  What a spoken request asks of the front Finder window, and the next step
//  that gets the window there. No accessibility and no model here.
//

import Foundation

nonisolated enum FinderView: String, CaseIterable, Sendable {
    case icons, list, columns, gallery
}

nonisolated enum FinderSort: String, CaseIterable, Sendable {
    case name, kind, size, dateModified, dateCreated, dateAdded, dateLastOpened, tags
}

/// How the user wants the window to end up. Nil means 'leave it as it is'.
nonisolated struct FinderGoal: Equatable, Sendable {
    var view: FinderView?
    var sort: FinderSort?

    var isEmpty: Bool { view == nil && sort == nil }

    func without(_ part: FinderPart) -> FinderGoal {
        FinderGoal(view: part == .view ? nil : view, sort: part == .sort ? nil : sort)
    }
}

nonisolated enum FinderPart: Sendable {
    case view, sort
}

/// What one utterance says about the view, or about the sort order. The
/// difference between the first two only shows in a correction: after 'as a
/// list, by size', 'actually, icons' still wants the size order, and
/// 'forget the sort, just icons' does not.
nonisolated enum FinderWish<Value: Equatable & Sendable>: Equatable, Sendable {
    case unmentioned
    case calledOff
    case set(Value)

    func resolved(after earlier: Value?) -> Value? {
        switch self {
        case .unmentioned: return earlier
        case .calledOff: return nil
        case .set(let value): return value
        }
    }
}

nonisolated struct FinderAsk: Equatable, Sendable {
    var view: FinderWish<FinderView>
    var sort: FinderWish<FinderSort>

    init(view: FinderWish<FinderView> = .unmentioned, sort: FinderWish<FinderSort> = .unmentioned) {
        self.view = view
        self.sort = sort
    }

    init(_ goal: FinderGoal) {
        self.init(view: goal.view.map { .set($0) } ?? .unmentioned, sort: goal.sort.map { .set($0) } ?? .unmentioned)
    }

    /// How the window should end up, given the request this one corrects.
    func goal(after earlier: FinderGoal? = nil) -> FinderGoal {
        FinderGoal(view: view.resolved(after: earlier?.view), sort: sort.resolved(after: earlier?.sort))
    }
}

/// One change to the window. View comes before sort: Finder keeps a sort
/// order per view, so sorting first would sort the view being left.
nonisolated enum FinderStep: Hashable, Sendable {
    case view(FinderView)
    case sort(FinderSort)
}

/// What the front Finder window shows right now.
nonisolated struct FinderWindowState: Equatable, Sendable {
    /// The same window can move to another folder or tab, so both count.
    struct Place: Equatable, Sendable {
        let windowID: Int
        /// Nil when Finder does not tell which folder it is. Two of those
        /// may differ, so nothing is changed there.
        let folder: String?
    }

    var place: Place
    var view: FinderView?
    var sort: FinderSort?
    var available: Set<FinderStep>
}

extension FinderGoal {
    nonisolated func nextStep(from state: FinderWindowState) -> FinderStep? {
        if let view, state.view != view { return .view(view) }
        if let sort, state.sort != sort { return .sort(sort) }
        return nil
    }
}

nonisolated enum FinderRequest: Equatable, Sendable {
    case change(FinderAsk)
    case question
    case stop
    /// A view or an order was asked for and it is not clear which one. The
    /// rest is clear, so one more word is enough.
    case incomplete(FinderAsk, FinderPart)
    /// Something Lorelei cannot do in Finder. Nothing is changed, not even
    /// the part it could do.
    case unsupported
    /// The user corrected themselves and the new part was not understood.
    /// What they said before it no longer counts.
    case unclear
}

/// Reads the plainest ways of asking, with no model and no wait. It accepts
/// whole sentences of one shape, 'show/sort ... and ...', and nothing else:
/// negations, questions and anything unusual return nil and go to the model.
nonisolated enum FinderPhraseParser {
    private static let views: [(String, FinderView)] = [
        ("icons?", .icons), ("list", .list), ("columns?", .columns), ("gallery", .gallery)
    ]
    private static let sorts: [(String, FinderSort)] = [
        ("by (?:file )?name|alphabetically|(?:in )?alphabetical order", .name),
        ("by (?:kind|type|file type)", .kind),
        ("by (?:file )?size", .size),
        ("by (?:date (?:last )?modified|(?:last )?modified date|modification date)", .dateModified),
        ("by (?:date created|creation date)", .dateCreated),
        ("by date added", .dateAdded),
        ("by (?:date )?last opened(?: date)?", .dateLastOpened),
        ("by tags?", .tags)
    ]

    private static let opener = pattern(
        "(?:ok|okay|hey|lorelei|um|uh|hmm|oh|please|now|actually|go ahead and|(?:can|could|would|will) you"
            + "|i want(?: to)?|i'd like(?: to)?|give me|let's)"
    )
    private static let object = "(?:me )?(?:(?:this|these|it|them|everything)|(?:this|the|my|these) (?:folder|window|files|items))"
    private static let showVerb = "(?:show|switch|change|make|set|put|display|use|turn)"
    private static let sortVerb = "(?:sort|sorted|order|ordered|arrange|arranged|organize|organized)"

    /// 'Show this list' and 'sort the icons' may mean the items, so a view
    /// needs 'as', 'in' or 'to' before it, 'view' after it, or no object.
    private static let viewClauses = views.map { word, view in
        (pattern(
            "(?:(?:\(showVerb) )?(?:\(object) )?(?:to|as|in|into) (?:an? )?\(word)(?: view)?"
                + "|(?:\(showVerb) )?(?:\(object) )?(?:(?:to|as|in|into) )?(?:the )?\(word) view"
                + "|(?:\(showVerb) )?\(word))"
        ), view)
    }
    private static let sortClauses = sorts.map { words, sort in
        (pattern("(?:(?:\(sortVerb)|put) (?:\(object) |(?:this|the|my) list )?)?(?:\(words))"), sort)
    }
    private static let joiner = pattern("(?:and then|and also|and|then)")
    /// Not a bare 'no': 'no icons' and 'no, icons' sound the same.
    private static let correction = pattern("(?:no wait|wait|actually|sorry|i mean)")
    private static let closer = pattern("(?:please|instead|now|for me|thanks|thank you)")

    private static func pattern(_ words: String) -> Regex<Substring> {
        try! Regex("\(words)(?: |$)", as: Substring.self)
    }

    static func parse(_ transcript: String) -> FinderGoal? {
        var rest = transcript.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .joined(separator: " ")[...]
        func skip(_ pattern: Regex<Substring>) -> Bool {
            guard let match = rest.prefixMatch(of: pattern), !match.output.isEmpty else { return false }
            rest = rest[match.range.upperBound...]
            return true
        }

        while skip(opener) {}
        var goal = FinderGoal()
        var isCorrection = false
        while true {
            if let view = viewClauses.first(where: { skip($0.0) })?.1 {
                // A correction replaces a value; otherwise each is said once.
                guard isCorrection ? goal.view != nil && goal.view != view : goal.view == nil else { return nil }
                goal.view = view
            } else if let sort = sortClauses.first(where: { skip($0.0) })?.1 {
                guard isCorrection ? goal.sort != nil && goal.sort != sort : goal.sort == nil else { return nil }
                goal.sort = sort
            } else {
                return nil
            }
            while skip(closer) {}
            if rest.isEmpty { return goal }
            isCorrection = skip(correction)
            if !isCorrection { _ = skip(joiner) }
        }
    }
}

/// Holds the model to the user's words. The model picks the nearest thing
/// Finder can do ('date taken' becomes 'date created'), adds a view nobody
/// mentioned, or keeps a value the user took back. A phrase missing here
/// costs an unanswered request, never a wrong change.
nonisolated enum FinderEvidence {
    private static let views: [FinderView: String] = [
        .icons: "icon|grid|thumbnail|tile",
        .list: "list|row|table",
        .columns: "column",
        .gallery: "gallery|preview|filmstrip"
    ]
    private static let sorts: [FinderSort: String] = [
        .name: "name|alphabet|title|letter|a to z",
        .kind: "kind|type|format",
        .size: "size|big|large|small|heav|space|storage",
        .dateModified: "modif|changed|edited|edits|updated|saved|worked on|touched",
        .dateCreated: "creation|created|made",
        .dateAdded: "added|arriv|put into|put in this|put in here|landed|showed up|came in",
        .dateLastOpened: "opened|used|viewed|looked at",
        .tags: "tag|label"
    ]
    private static let anyView = "view|" + views.values.joined(separator: "|")
    private static let sorting = "sort|order|arrang|organi"
    private static let anySort = sorting + "|size|name|kind|type|date|tag"
    /// Whether anything in it says how the window should look.
    static func namesAnything(in transcript: String) -> Bool {
        has("\\b(\(views.values.joined(separator: "|"))|\(sorts.values.joined(separator: "|"))|date)", in: normalized(transcript))
    }
    /// Whether it asks for something else, or for a direction.
    static func asksForMore(in transcript: String) -> Bool {
        has("\\b(\(direction)|\(count)|\(otherAction))", in: normalized(transcript))
    }
    /// What the words ask for, and what they say not to do.
    static func steps(in transcript: String) -> (wanted: Set<FinderStep>, refused: Set<FinderStep>) {
        let text = normalized(transcript)
        var wanted: Set<FinderStep> = [], refused: Set<FinderStep> = []
        func sort(_ step: FinderStep, _ words: String, topic: String, among all: [String]) {
            let others = all.filter { $0 != words }.joined(separator: "|")
            switch evidence(for: words, topic: topic, others: others, in: text) {
            case .said: wanted.insert(step)
            case .calledOff: refused.insert(step)
            case .kept, .missing: break
            }
        }
        for (view, words) in views { sort(.view(view), words, topic: "view", among: Array(views.values)) }
        for (order, words) in sorts { sort(.sort(order), words, topic: sorting, among: Array(sorts.values)) }
        return (wanted, refused)
    }
    private static let callingOff = "never mind|nevermind|forget|dont|do not|not|never|stop|skip|cancel|drop|leave|without"
    /// Finder's own direction is all Lorelei can give.
    private static let direction = [
        "reverse", "backwards", "ascending", "descending", "z to a", "on top", "at the top",
        "smallest", "oldest", "newest", "latest",
        "(small|larg|big|heav|old|new|recent|earl)\\w* (\\w+ )?(first|last|to)\\b"
    ].joined(separator: "|")
    /// Finder has no order by count. 'Opened' alone would pass for a date.
    /// With 'a' before it, 'least' counts nothing.
    private static let count = "how many|how often|number of|count|frequent|(?<!\\ba )(most|least) (?!recent)"
    private static let otherAction = "delete|remove|rename|copy|duplicate|trash|close|hide|email|send|share|zip"
        + "|compress|eject|print|move|undo|open (the|it|this|that)\\b|new folder|(side|tool|path|status|tab) ?bar"
    /// Words that take back everything, wherever they stand.
    private static let all = "(all|everything|(the|that) whole (thing|lot)|both)( (of )?(it|that|this|those|them))?( stuff)?"
    /// Words that take back what was said just before.
    private static let that = "(it|that|this|those|them|what i (just )?(said|asked)( for)?|i (said|asked)( anything| that)?|(the|my) (last|previous|earlier) (one|request))"
    /// The words allowed next keep out 'forget that list view', which takes
    /// back one thing.
    private static let takingBack = "(?<!dont )\\b("
        + "(never ?mind|forget|scratch|scrap|cancel|stop|drop|skip|ignore|leave|dont do)( about)? (\(all)|\(that))( alone)?"
        + "|never ?mind|start (over|again)|dont bother|(stop|cancel)(?= ?(,|$)))"
        + "(?= ?(,|$)| (and|then|but|just|instead|please|actually|now|show|switch|make|change|give|use|go|i|id|lets|can|could"
        + "|(sort|order|arrange|put) (it|them|this|these|by|everything))\\b)"
    private static let correction = "\\b(actually|wait|hold on|sorry|i mean|no(?= ,))\\b"
    /// 'As a lift' can only be a view. 'In a minute' is none.
    private static let lostView = "\\b(show|view|see|display|put|make|turn|switch|change|set) .*\\b(as|in|into|to) an? "
        + "(?!([a-z]+ ){0,2}(\(anyView)))(?!([a-z]+ )?(order|way|sequence|hurry|minute|second|moment)\\b)[a-z]+"
    private static let filler = "um|uh|hey|ok|okay|please|now|just|go|ahead|lorelei|can|could|would|you|so"
    private static let question = "^((um|uh|hey|so|ok|okay|,) )*(did|is|are|was|were|does|do you|which|when|where"
        + "|what is|whats|what view|how (do|does|can|could|would|should|is|are)|can you see|do i|am i)\\b"

    /// The request the user's words support, given what the model made of it.
    /// `unlisted` is what the model says they want and Finder has not.
    static func request(
        _ claimed: FinderGoal, unlisted: Set<FinderPart> = [], from transcript: String
    ) -> FinderRequest {
        var missing = unlisted
        if missing.contains(.sort), !has("\\b(\(anySort)|by)", in: normalized(transcript)) { return .unsupported }
        let text = normalized(transcript)
        if has(question, in: text) { return .question }
        guard !has("\\b(\(direction)|\(count)|\(otherAction))", in: text) else { return .unsupported }

        guard agreesWithCorrection(claimed, in: text) else { return .unclear }

        // Only what follows 'forget all that' counts. What went before is
        // called off: these words if they name something, else the request
        // being corrected.
        var takenBack = "", rest = text
        while let match = rest.range(of: takingBack, options: .regularExpression) {
            takenBack += rest[..<match.upperBound] + " , "
            rest = String(rest[match.upperBound...])
        }
        func isTakenBack(_ topic: String) -> Bool {
            guard !takenBack.isEmpty else { return false }
            return has("\\b(\(topic))", in: takenBack) || has("\\b\(all)( alone)? ,", in: takenBack)
                || !has("\\b(\(anyView)|\(anySort))", in: takenBack)
        }

        var ask = FinderAsk(
            view: isTakenBack(anyView) ? .calledOff : .unmentioned,
            sort: isTakenBack(anySort) ? .calledOff : .unmentioned
        )
        let keepsSort = has("\\bkeep ((?!(and|then|but) )[a-z]+ ){0,3}(\(anySort))", in: rest)
        // The model can still report a sort that was taken back, and makes
        // one up for 'keep the sort'.
        if let sort = claimed.sort, let words = sorts[sort],
           has("\\b(\(words))", in: rest) || !(keepsSort || has("\\b(\(words))", in: takenBack)) {
            let others = sorts.values.filter { $0 != words }.joined(separator: "|")
            switch evidence(for: words, topic: sorting, others: others, in: rest) {
            case .said: ask.sort = .set(sort)
            case .calledOff: ask.sort = .calledOff
            case .kept: ask.sort = .unmentioned
            case .missing:
                // The model can make one up when only the view was misheard.
                if has("\\b(\(anySort)|by\\b)", in: rest) || !has(lostView, in: rest) { missing.insert(.sort) }
            }
        } else if has("\\b((\(callingOff)) ([a-z]+ ){0,2}|no )(\(anySort))", in: rest) {
            missing.remove(.sort)
            ask.sort = .calledOff
        } else if keepsSort {
            ask.sort = .unmentioned
        } else if has("\\b(\(sorting)|by\\b)", in: rest) {
            // An order the model could not name.
            missing.insert(.sort)
        }
        if let view = claimed.view, let words = views[view], has("\\b(\(words))", in: rest) {
            let others = views.values.filter { $0 != words }.joined(separator: "|")
            switch evidence(for: words, topic: "view", others: others, in: rest) {
            case .said: ask.view = .set(view)
            case .calledOff: ask.view = .calledOff
            case .kept, .missing: ask.view = .unmentioned
            }
        } else if has("\\b(\(anyView))", in: rest) {
            if has("\\bkeep\\b", in: rest) {
                ask.view = .unmentioned
            } else if has("\\b((dont|do not|never) ([a-z]+ ){0,6}|(\(callingOff)|no) ([a-z]+ ){0,2})(\(anyView))", in: rest) {
                ask.view = .calledOff
                missing.remove(.view)
            } else {
                // They spoke of a view and the model missed it: half a
                // change is wrong.
                missing.insert(.view)
            }
        } else if has(lostView, in: rest) {
            missing.insert(.view)
        }

        let goal = ask.goal()
        // An order alone that Finder has not is better refused than asked
        // for. There are only four views to choose from.
        if missing.count > 1 || missing == [.sort] && goal.view == nil { return .unsupported }
        guard !goal.isEmpty || !missing.isEmpty else { return .stop }
        // 'Sort by name and open the first one': a part that names nothing in
        // the goal asks for something else.
        let wanted = [goal.view.flatMap { views[$0] }, goal.sort.flatMap { sorts[$0] }].compactMap { $0 }
            .joined(separator: "|")
        func namesWanted(_ part: some StringProtocol) -> Bool { !wanted.isEmpty && has("\\b(\(wanted))", in: part) }
        let parts = rest.replacingOccurrences(of: "\\b(and|then|also|plus)\\b", with: "&", options: .regularExpression)
            .split(separator: "&")
        guard parts.allSatisfy({
            namesWanted($0)
                || has("\\b(\(callingOff)|keep)\\b.*\\b(\(anyView)|\(anySort))", in: $0)
                || has("^((\(filler)|,)? ?)*$", in: $0)
                || missing == [.view] && (has(lostView, in: $0) || has("\\b(\(anyView))", in: $0))
                || missing == [.sort] && has("\\b(\(anySort)|by)\\b", in: $0)
        }) else { return .unsupported }
        return missing.first.map { .incomplete(ask, $0) } ?? .change(ask)
    }

    /// After 'actually' or 'no wait' only the rest can say what is wanted.
    /// When that was misheard the model falls back on what came before, the
    /// one thing the user no longer wants.
    private static func agreesWithCorrection(_ claimed: FinderGoal, in text: String) -> Bool {
        var rest = text[...]
        while let match = rest.range(of: correction, options: .regularExpression) {
            rest = rest[match.upperBound...]
        }
        guard rest.startIndex != text.startIndex, has("[a-z]", in: rest) else { return true }
        let views = views.filter { has("\\b(\($0.value))", in: rest) }.map(\.key)
        let sorts = sorts.filter { has("\\b(\($0.value))", in: rest) }.map(\.key)
        if let view = claimed.view, !views.isEmpty, !views.contains(view) { return false }
        if let sort = claimed.sort, !sorts.isEmpty, !sorts.contains(sort) { return false }
        return !views.isEmpty || !sorts.isEmpty || has("\\b(\(anyView)|\(anySort)|\(callingOff)|keep)", in: rest)
    }

    private enum Evidence { case said, calledOff, kept, missing }

    /// Whether the words still stand after the last time they or their topic
    /// were called off: 'by name, no, leave the sorting' does not want a sort.
    /// Calling off one of the others, 'a list, not icons', leaves them alone.
    private static func evidence(for words: String, topic: String, others: String, in text: String) -> Evidence {
        guard has("\\b(\(words))", in: text) else { return .missing }
        if has("\\bkeep ([a-z]+ ){0,3}(\(topic)|\(words))", in: text) { return .kept }
        let object = "(\(topic)|\(words))[a-z]*\\b(?! ((it|them|this|these|the|my|files|folder) ){0,3}by (?!([a-z]+ ){0,2}(\(words))))"
        let refused = "(dont|do not|not|never)( (use|show|view|put|make|turn|switch|change|display|have|it|them|this|these|the|my|files?"
            + "|folder|window|as|an?|in|into|to|over|by|about|date|last))* "
        let calledOff = "\\b(\(refused)|(\(callingOff)) ((?!(\(others)))[a-z]+ ){0,2}|no (date (last )?)?)\(object)"
            + "( (it|them|this|these|the|my|files|folder)){0,3}( by( [a-z]+){1,2})?"
        var rest = text[...]
        while let match = rest.range(of: calledOff, options: .regularExpression) {
            rest = rest[match.upperBound...]
        }
        return has("\\b(\(words))", in: rest) ? .said : .calledOff
    }

    /// Lowercase words, with every pause as ' , ', without what follows
    /// 'instead of', and with items named as items: 'sort the icons'.
    private static func normalized(_ transcript: String) -> String {
        var text = transcript.lowercased().filter { !"'’".contains($0) }
        for (from, to) in [
            ("[^a-z0-9]*[,.;:!?][^a-z0-9]*", " , "),
            ("[^a-z0-9,]+", " "),
            // The recognizer sometimes puts a comma there, nobody pauses.
            ("\\b(not|dont|without|dont use) , ", "$1 "),
            ("\\b(instead of|rather than) [^,]*", ""),
            ("\\bwhy dont you\\b", "please"),
            ("\\b(sort|sorting|order|arrange|organize|put)(( this| the| my| these| those| that| all)*)"
                + " (icons|columns|list)\\b(?! view)", "$1 items"),
            ("\\bfiles? list\\b", "files"),
            ("\\blist (this|the|my|these|those|that|them|files|items|everything|all)\\b", "show items")
        ] {
            text = text.replacingOccurrences(of: from, with: to, options: .regularExpression)
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func has(_ pattern: String, in text: some StringProtocol) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
}
