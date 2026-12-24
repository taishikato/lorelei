//
//  FinderRequestInterpreter.swift
//  Lorelei
//
//  Turns a spoken request into a FinderRequest with Apple's on-device model.
//

import Foundation
import FoundationModels

@MainActor
protocol FinderRequestInterpreting: AnyObject {
    /// Loads the model while the user is still speaking.
    func prewarm()
    func interpret(_ transcript: String) async throws -> FinderRequest
}

/// The model says what the user wants, including things Lorelei cannot do
/// (`unlisted`, `extra`). Whether to act is decided in Swift.
@Generable
nonisolated struct FinderAnswer: Equatable {
    @Generable
    nonisolated enum Kind: String { case change, question, leave }
    @Generable
    nonisolated enum View: String { case none, icons, list, columns, gallery, unlisted }
    @Generable
    nonisolated enum Sort: String {
        case none, name, kind, size, dateModified, dateCreated, dateAdded, dateLastOpened, tags, unlisted
    }
    @Generable
    nonisolated enum Extra: String { case no, yes }

    // The model writes these in order; naming the kind first keeps it from
    // turning questions into changes.
    var kind: Kind
    var view: View
    var sort: Sort
    var extra: Extra

    func request(from transcript: String) -> FinderRequest {
        switch kind {
        case .question: return .question
        case .leave: return .stop
        case .change:
            guard extra == .no else { return .unsupported }
            var unlisted: Set<FinderPart> = []
            if view == .unlisted { unlisted.insert(.view) }
            if sort == .unlisted { unlisted.insert(.sort) }
            let goal = FinderGoal(
                view: FinderView(rawValue: view.rawValue),
                sort: FinderSort(rawValue: sort.rawValue)
            )
            return FinderEvidence.request(goal, unlisted: unlisted, from: transcript)
        }
    }
}

@MainActor
final class AppleFinderRequestInterpreter: FinderRequestInterpreting {
    private var warmSession: LanguageModelSession?

    func prewarm() {
        let session = LanguageModelSession(instructions: Self.instructions)
        session.prewarm()
        warmSession = session
    }

    func interpret(_ transcript: String) async throws -> FinderRequest {
        if let goal = FinderPhraseParser.parse(transcript) {
            return .change(FinderAsk(goal))
        }
        // A session keeps its history, so each request gets a new one.
        let session = warmSession ?? LanguageModelSession(instructions: Self.instructions)
        warmSession = nil
        return try await session.respond(
            to: transcript,
            generating: FinderAnswer.self,
            // The examples already show the shape; repeating it costs time.
            includeSchemaInPrompt: false,
            options: Self.options
        ).content.request(from: transcript)
    }

#if compiler(>=6.4)
    private static let options = GenerationOptions(samplingMode: .greedy)
#else
    private static let options = GenerationOptions(sampling: .greedy)
#endif

    static let instructions = """
    The user talks to an assistant about the front Finder window. Report what they finally want. \
    Do not judge whether it is possible.
    kind: change if they want something done now, including polite requests and corrections. question if they \
    only want to know something or learn how. leave if they want nothing done, or take the request back.
    view: none, icons, list, columns, gallery or unlisted. How the window should look. unlisted for any other \
    look. none if they do not ask for one.
    sort: none, name, kind, size, dateModified, dateCreated, dateAdded, dateLastOpened, tags or unlisted. What to \
    order the items by. unlisted for any other key, even when a listed key is similar. none if they do not ask.
    extra: yes if they ask for any other action, such as opening, deleting, renaming, hiding or closing something. \
    Otherwise no.

    Examples
    Put these in columns, ordered by when I last opened them.
    {"kind": "change", "view": "columns", "sort": "dateLastOpened", "extra": "no"}
    Would you mind sorting my files by tag?
    {"kind": "change", "view": "none", "sort": "tags", "extra": "no"}
    Gallery, no wait, icons please.
    {"kind": "change", "view": "icons", "sort": "none", "extra": "no"}
    Order by kind, hmm, last opened instead.
    {"kind": "change", "view": "none", "sort": "dateLastOpened", "extra": "no"}
    Order them by who made them.
    {"kind": "change", "view": "none", "sort": "unlisted", "extra": "no"}
    Sort by the date on the invoice.
    {"kind": "change", "view": "none", "sort": "unlisted", "extra": "no"}
    Show columns and make a new folder.
    {"kind": "change", "view": "columns", "sort": "none", "extra": "yes"}
    Move this to the trash.
    {"kind": "change", "view": "none", "sort": "none", "extra": "yes"}
    Is this the gallery view?
    {"kind": "question", "view": "none", "sort": "none", "extra": "no"}
    Where do I click to sort by kind?
    {"kind": "question", "view": "none", "sort": "none", "extra": "no"}
    Leave the columns alone.
    {"kind": "leave", "view": "none", "sort": "none", "extra": "no"}
    Don't show me tags order.
    {"kind": "leave", "view": "none", "sort": "none", "extra": "no"}
    Forget it.
    {"kind": "leave", "view": "none", "sort": "none", "extra": "no"}
    """
}
