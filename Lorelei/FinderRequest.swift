//
//  FinderRequest.swift
//  Lorelei
//

import Foundation

nonisolated enum FinderView: String, CaseIterable, Sendable {
    case icons, list, columns, gallery
}

nonisolated enum FinderSort: String, CaseIterable, Sendable {
    case name, kind, size, dateModified, dateCreated, dateAdded, dateLastOpened, tags
}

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

    func goal(after earlier: FinderGoal? = nil) -> FinderGoal {
        FinderGoal(view: view.resolved(after: earlier?.view), sort: sort.resolved(after: earlier?.sort))
    }
}

/// View comes before sort: Finder keeps a sort order per view, so sorting
/// first would sort the view being left.
nonisolated enum FinderStep: Hashable, Sendable {
    case view(FinderView)
    case sort(FinderSort)
}

nonisolated struct FinderWindowState: Equatable, Sendable {
    struct Place: Equatable, Sendable {
        let windowID: Int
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
    case incomplete(FinderAsk, FinderPart)
    case unsupported
    case unclear
}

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
    static func namesAnything(in transcript: String) -> Bool {
        has("\\b(\(views.values.joined(separator: "|"))|\(sorts.values.joined(separator: "|"))|date)", in: normalized(transcript))
    }
    static func asksForMore(in transcript: String) -> Bool {
        has("\\b(\(direction)|\(orderByCount)|\(otherAction))", in: normalized(transcript))
    }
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
    private static let direction = [
        "reverse", "backwards", "ascending", "descending", "z to a", "on top", "at the top",
        "smallest", "oldest", "newest", "latest",
        "(small|larg|big|heav|old|new|recent|earl)\\w* (\\w+ )?(first|last|to)\\b"
    ].joined(separator: "|")
    private static let orderByCount = "how many|how often|number of|count|frequent|(?<!\\ba )(most|least) (?!recent)"
    private static let otherAction = "delete|remove|rename|copy|duplicate|trash|close|hide|email|send|share|zip"
        + "|compress|eject|print|move|undo|open (the|it|this|that)\\b|new folder|(side|tool|path|status|tab) ?bar"
    private static let all = "(all|everything|(the|that) whole (thing|lot)|both)( (of )?(it|that|this|those|them))?( stuff)?"
    private static let that = "(it|that|this|those|them|what i (just )?(said|asked)( for)?|i (said|asked)( anything| that)?|(the|my) (last|previous|earlier) (one|request))"
    private static let takingBack = "(?<!dont )\\b("
        + "(never ?mind|forget|scratch|scrap|cancel|stop|drop|skip|ignore|leave|dont do)( about)? (\(all)|\(that))( alone)?"
        + "|never ?mind|start (over|again)|dont bother|(stop|cancel)(?= ?(,|$)))"
        + "(?= ?(,|$)| (and|then|but|just|instead|please|actually|now|show|switch|make|change|give|use|go|i|id|lets|can|could"
        + "|(sort|order|arrange|put) (it|them|this|these|by|everything))\\b)"
    private static let correction = "\\b(actually|wait|hold on|sorry|i mean|no(?= ,))\\b"
    private static let neverAView = "order|way|sequence|hurry|minute|second|moment"
    private static let unrecognizedView = "\\b(show|view|see|display|put|make|turn|switch|change|set) .*\\b(as|in|into|to) an? "
        + "(?!([a-z]+ ){0,2}(\(anyView)))(?!([a-z]+ )?(\(neverAView))\\b)[a-z]+"
    private static let filler = "um|uh|hey|ok|okay|please|now|just|go|ahead|lorelei|can|could|would|you|so"
    private static let question = "^((um|uh|hey|so|ok|okay|,) )*(did|is|are|was|were|does|do you|which|when|where"
        + "|what is|whats|what view|how (do|does|can|could|would|should|is|are)|can you see|do i|am i)\\b"

    static func request(
        _ claimed: FinderGoal, unlisted: Set<FinderPart> = [], from transcript: String
    ) -> FinderRequest {
        var missing = unlisted
        if missing.contains(.sort), !has("\\b(\(anySort)|by)", in: normalized(transcript)) { return .unsupported }
        let text = normalized(transcript)
        if has(question, in: text) { return .question }
        guard !has("\\b(\(direction)|\(orderByCount)|\(otherAction))", in: text) else { return .unsupported }

        guard agreesWithCorrection(claimed, in: text) else { return .unclear }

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
                if has("\\b(\(anySort)|by\\b)", in: rest) || !has(unrecognizedView, in: rest) { missing.insert(.sort) }
            }
        } else if has("\\b((\(callingOff)) ([a-z]+ ){0,2}|no )(\(anySort))", in: rest) {
            missing.remove(.sort)
            ask.sort = .calledOff
        } else if keepsSort {
            ask.sort = .unmentioned
        } else if has("\\b(\(sorting)|by\\b)", in: rest) {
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
                missing.insert(.view)
            }
        } else if has(unrecognizedView, in: rest) {
            missing.insert(.view)
        }

        let goal = ask.goal()
        if missing.count > 1 || missing == [.sort] && goal.view == nil { return .unsupported }
        guard !goal.isEmpty || !missing.isEmpty else { return .stop }
        let wanted = [goal.view.flatMap { views[$0] }, goal.sort.flatMap { sorts[$0] }].compactMap { $0 }
            .joined(separator: "|")
        func namesWanted(_ part: some StringProtocol) -> Bool { !wanted.isEmpty && has("\\b(\(wanted))", in: part) }
        let parts = rest.replacingOccurrences(of: "\\b(and|then|also|plus)\\b", with: "&", options: .regularExpression)
            .split(separator: "&")
        guard parts.allSatisfy({
            namesWanted($0)
                || has("\\b(\(callingOff)|keep)\\b.*\\b(\(anyView)|\(anySort))", in: $0)
                || has("^((\(filler)|,)? ?)*$", in: $0)
                || missing == [.view] && (has(unrecognizedView, in: $0) || has("\\b(\(anyView))", in: $0))
                || missing == [.sort] && has("\\b(\(anySort)|by)\\b", in: $0)
        }) else { return .unsupported }
        return missing.first.map { .incomplete(ask, $0) } ?? .change(ask)
    }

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
