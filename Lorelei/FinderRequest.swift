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

    /// This goal, with the parts it does not mention taken from the one it
    /// corrects: 'as a list, by size' then 'actually, by name'.
    func completed(by earlier: FinderGoal) -> FinderGoal {
        FinderGoal(view: view ?? earlier.view, sort: sort ?? earlier.sort)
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
        let folder: String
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
    case change(FinderGoal)
    case question
    case stop
    /// Something Lorelei cannot do in Finder. Nothing is changed, not even
    /// the part it could do.
    case unsupported
}

/// Reads the plain ways of asking, with no model and no wait. It answers
/// only when it knows every word, so 'Sort by size and delete the first' or
/// 'Don't sort by size' is never half understood: those return nil and go
/// to the model.
nonisolated enum FinderPhraseParser {
    private enum Meaning {
        case view(FinderView)
        case sort(FinderSort)
        /// Takes back what came before, so something must replace it.
        case correction
        /// Closes a correction: 'by name instead'.
        case instead
        case filler
    }

    private static let phrases: [[String]: Meaning] = {
        var table: [[String]: Meaning] = [:]
        func add(_ meaning: Meaning, _ list: [String]) {
            for phrase in list { table[phrase.split(separator: " ").map(String.init)] = meaning }
        }
        add(.view(.icons), ["icon", "icons"])
        add(.view(.list), ["list"])
        add(.view(.columns), ["column", "columns"])
        add(.view(.gallery), ["gallery"])
        add(.sort(.name), ["by name", "by file name", "by filename", "name order", "alphabetically", "alphabetical order"])
        add(.sort(.kind), ["by kind", "by type", "by file type"])
        add(.sort(.size), ["by size", "by file size", "size order"])
        add(.sort(.tags), ["by tag", "by tags"])
        for (key, words) in [
            (FinderSort.dateModified, ["modified", "last modified"]),
            (.dateCreated, ["created"]),
            (.dateAdded, ["added"]),
            (.dateLastOpened, ["last opened"])
        ] {
            for word in words { add(.sort(key), ["by date \(word)", "by \(word)", "by \(word) date"]) }
        }
        add(.sort(.dateModified), ["by modification date"])
        add(.sort(.dateCreated), ["by creation date"])
        add(.correction, ["actually", "no", "wait", "never mind", "i mean", "sorry"])
        add(.instead, ["instead", "rather"])
        add(.filler, [
            "show", "switch", "change", "make", "set", "put", "use", "display", "view", "see", "sort", "sorted",
            "order", "ordered", "arrange", "arranged", "organize", "organized",
            "this", "these", "it", "them", "that", "the", "a", "an", "my", "me", "here",
            "folder", "window", "files", "file", "items", "everything",
            "to", "as", "in", "into", "with", "and", "then", "also", "now", "please", "just", "ok", "okay", "hey",
            "lorelei", "um", "uh", "hmm", "oh", "go", "ahead", "sorting",
            "can you", "could you", "would you", "will you", "can we", "could we", "i want", "i'd like", "let's"
        ])
        // 'Sort this list by size' is about the items, not the view.
        for verb in orderingVerbs {
            for word in itemPointers { add(.filler, ["\(verb) \(word) list"]) }
        }
        return table
    }()
    private static let orderingVerbs = ["sort", "sorting", "order", "arrange", "organize"]
    private static let itemPointers = ["this", "the", "my", "these", "those", "that"]
    private static let longestPhrase = phrases.keys.map(\.count).max() ?? 1

    static func isFiller(_ words: [String]) -> Bool {
        words.allSatisfy { word in
            if case .filler = phrases[[word]] { return true }
            return false
        }
    }

    static func parse(_ transcript: String) -> FinderGoal? {
        let words = transcript.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map(String.init)
        var goal = FinderGoal()
        // A second value for the same thing is only clear after a correction.
        var viewIsSettled = false
        var sortIsSettled = false
        var awaitsReplacement = false
        var index = 0
        while index < words.count {
            let match = (1...longestPhrase).reversed().lazy.compactMap { length -> (Meaning, Int)? in
                guard index + length <= words.count,
                      let meaning = phrases[Array(words[index ..< index + length])] else { return nil }
                return (meaning, length)
            }.first
            guard let (meaning, length) = match else { return nil }
            switch meaning {
            case .view(let view):
                guard !namesItems(words, at: index) else { return nil }
                guard !viewIsSettled || goal.view == view else { return nil }
                // 'By size, no wait, as a list': is the size still wanted?
                guard !awaitsReplacement || goal.view != nil else { return nil }
                goal.view = view
                viewIsSettled = true
                awaitsReplacement = false
            case .sort(let sort):
                guard !sortIsSettled || goal.sort == sort else { return nil }
                guard !awaitsReplacement || goal.sort != nil else { return nil }
                goal.sort = sort
                sortIsSettled = true
                awaitsReplacement = false
            case .correction:
                // 'No icons' and 'No, icons' sound the same.
                if goal.isEmpty, words[index] == "no" { return nil }
                viewIsSettled = false
                sortIsSettled = false
                awaitsReplacement = !goal.isEmpty
            case .instead:
                viewIsSettled = false
                sortIsSettled = false
            case .filler:
                break
            }
            index += length
        }
        // 'Sort by size, never mind.' takes it back without a replacement.
        return goal.isEmpty || awaitsReplacement ? nil : goal
    }

    /// Whether 'icons', 'columns' or 'list' may mean what is in the window
    /// rather than how it looks: 'Sort the icons', 'List these files'.
    private static func namesItems(_ words: [String], at index: Int) -> Bool {
        let next = index + 1 < words.count ? words[index + 1] : nil
        if words[index] == "list", let next,
           itemPointers.contains(next) || ["them", "it", "files", "items", "everything"].contains(next) {
            return true
        }
        guard next != "view", index > 0 else { return false }
        return itemPointers.contains(words[index - 1]) || orderingVerbs.contains(words[index - 1])
    }
}

/// Holds the model to the user's words. The model picks the nearest thing
/// Finder can do ('date taken' becomes 'date created') and sometimes adds a
/// view nobody mentioned, so each value it returns needs a word that means
/// it. A missing word here costs an unanswered request, never a wrong change.
nonisolated enum FinderEvidence {
    private static let views: [FinderView: [String]] = [
        .icons: ["icon", "grid", "thumbnail", "tile"],
        .list: ["list", "row", "table"],
        .columns: ["column"],
        .gallery: ["gallery", "preview", "filmstrip"]
    ]
    private static let sorts: [FinderSort: [String]] = [
        .name: ["name", "alphabet", "title", "letter", "a to z"],
        .kind: ["kind", "type", "format"],
        .size: ["size", "big", "large", "small", "heav", "space", "storage"],
        .dateModified: ["modif", "changed", "edited", "edits", "updated", "saved", "worked on", "touched"],
        .dateCreated: ["creation", "created", "made"],
        .dateAdded: ["added", "arriv", "put into", "put in this", "put in here", "landed", "showed up", "came in"],
        .dateLastOpened: ["opened", "used", "viewed", "looked at"],
        .tags: ["tag", "label"]
    ]
    /// Finder's own direction is all Lorelei can give.
    private static let directions = [
        "reverse", "backwards", "ascending", "descending", "z to a", "smallest", "oldest", "newest", "latest",
        "biggest first", "largest first", "recent first", "ones first", "files first", "on top", "at the top"
    ]

    /// Nil when the user did not say what the model claims, or said more.
    static func supported(_ goal: FinderGoal, by transcript: String) -> FinderGoal? {
        func mentions(_ stems: [String], in words: [String]) -> Bool {
            let text = " " + words.joined(separator: " ")
            return stems.contains { text.contains(" " + $0) }
        }
        let words = wanted(transcript.lowercased().split { !$0.isLetter }.map(String.init))
        guard !mentions(directions, in: words) else { return nil }

        var goal = goal
        let sortStems = goal.sort.flatMap { sorts[$0] } ?? []
        if goal.sort != nil, !mentions(sortStems, in: words) { return nil }
        var viewStems = goal.view.flatMap { views[$0] } ?? []
        if goal.view != nil, !mentions(viewStems, in: words) {
            goal.view = nil
            viewStems = []
        }
        guard !goal.isEmpty else { return nil }
        // They spoke of a view and the model missed it: half a change is wrong.
        if goal.view == nil, mentions(Array(views.values.joined()), in: words) { return nil }

        // 'Sort by name and open the first one': a part that names nothing in
        // the goal asks for something else.
        let parts = words.split { ["and", "then", "also", "plus"].contains($0) }.map(Array.init)
        guard parts.allSatisfy({
            mentions(sortStems + viewStems, in: $0) || FinderPhraseParser.isFiller($0)
        }) else { return nil }
        return goal
    }

    /// Leaves out what follows 'instead of' and 'rather than'.
    private static func wanted(_ words: [String]) -> [String] {
        let end = words.indices.dropLast().first {
            ["instead of", "rather than"].contains("\(words[$0]) \(words[$0 + 1])")
        }
        return Array(words[..<(end ?? words.endIndex)])
    }
}
