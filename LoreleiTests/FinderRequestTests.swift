//
//  FinderRequestTests.swift
//  LoreleiTests
//
//  What counts as a clear Finder request, and what does not.
//

import Foundation
import Testing
@testable import Lorelei

@MainActor
struct FinderPhraseParserTests {
    @Test(arguments: [
        ("Show this folder as a list and sort by size.", FinderGoal(view: .list, sort: .size)),
        ("Actually, sort by name.", FinderGoal(sort: .name)),
        ("Sort by date created.", FinderGoal(sort: .dateCreated)),
        ("Can you switch to gallery view?", FinderGoal(view: .gallery)),
        ("Sort by size, no wait, by kind.", FinderGoal(sort: .kind)),
        ("Sort this list by size.", FinderGoal(sort: .size)),
        ("Arrange my list by size.", FinderGoal(sort: .size)),
        ("Make this list view.", FinderGoal(view: .list)),
        ("Icons, sorted by name.", FinderGoal(view: .icons, sort: .name)),
        ("Put it in the list view and sort by name.", FinderGoal(view: .list, sort: .name)),
        ("Icons by kind, no wait, by date added.", FinderGoal(view: .icons, sort: .dateAdded)),
        ("Could you put these files in alphabetical order, please?", FinderGoal(sort: .name)),
        ("Sort by name instead.", FinderGoal(sort: .name)),
        ("I want gallery view, ordered by date modified.", FinderGoal(view: .gallery, sort: .dateModified))
    ])
    func readsPlainRequests(_ transcript: String, _ goal: FinderGoal) {
        #expect(FinderPhraseParser.parse(transcript) == goal)
    }

    /// Anything it does not fully understand goes to the model.
    @Test(arguments: [
        "Don't sort by size.",
        "Sort by size and delete the biggest one.",
        "Is this sorted by name?",
        "How do I sort by date added?",
        "Sort by date taken.",
        "Sort by name by size.",
        "Never mind.",
        "Sort by size, never mind.",
        "No icons.",
        "Wait, no list view.",
        "Sort the icons by name.",
        "Sort the columns by name.",
        "List these files by size.",
        "Show this list by size.",
        "Never mind sorting by size.",
        "Never mind the list view.",
        "Can you see the list view?",
        "Show this in list view. Actually, no list view.",
        "Sort by size, actually by size.",
        "Show it as a list. Actually, no.",
        "Sort by size, no wait, show it as a list.",
        ""
    ])
    func leavesTheRestToTheModel(_ transcript: String) {
        #expect(FinderPhraseParser.parse(transcript) == nil)
    }
}

/// What the model claims, held against the words. The claims are ones the
/// real model made for these sentences, or could.
@MainActor
struct FinderEvidenceTests {
    nonisolated static func change(
        _ view: FinderWish<FinderView> = .unmentioned, _ sort: FinderWish<FinderSort> = .unmentioned
    ) -> FinderRequest {
        .change(FinderAsk(view: view, sort: sort))
    }

    @Test(arguments: [
        // Not what was named.
        ("Sort by date taken.", FinderGoal(sort: .dateCreated)),
        ("Order the photos by resolution.", FinderGoal(sort: .size)),
        ("Change the sort to date created.", FinderGoal(sort: .dateModified)),
        ("Put them in order by date.", FinderGoal(sort: .dateAdded)),
        ("Sort by name instead of size.", FinderGoal(sort: .size)),
        ("Sort everything here by how many times I've opened it.", FinderGoal(sort: .dateLastOpened)),
        ("Sort by most used.", FinderGoal(sort: .dateLastOpened)),
        // Only half of it.
        ("Keep the list and order by popularity.", FinderGoal(view: .list, sort: .name)),
        ("Show this as a tree, ordered by popularity.", FinderGoal()),
        // Something else as well.
        ("Sort by name and show the path bar.", FinderGoal(sort: .name)),
        ("Sort by name and open the first one.", FinderGoal(sort: .name)),
        ("Sort by name and add a tag to the first file.", FinderGoal(sort: .name)),
        ("Sort by name and change the label to red.", FinderGoal(sort: .name)),
        ("Sort by name, delete the first one.", FinderGoal(sort: .name)),
        ("Switch to list view and sort by download count.", FinderGoal(view: .list)),
        ("Switch to Colin view and open the first one.", FinderGoal(view: .icons)),
        // A direction.
        ("Sort by size, smallest first.", FinderGoal(sort: .size)),
        ("Sort by size in reverse.", FinderGoal(sort: .size)),
        ("Sort by size, descending.", FinderGoal(sort: .size)),
        ("Sort by size from small to large.", FinderGoal(sort: .size)),
        ("Sort by size, larger items first.", FinderGoal(sort: .size)),
        // Another part of the window.
        ("Show the sidebar in list view.", FinderGoal(view: .list)),
        // Taken back, then something Lorelei cannot name.
        ("Sort by name, forget that, sort by popularity.", FinderGoal(sort: .name)),
        ("Undo that and sort by name.", FinderGoal(sort: .name))
    ])
    func refuses(_ transcript: String, _ claimed: FinderGoal) {
        #expect(FinderEvidence.request(claimed, from: transcript) == .unsupported)
    }

    /// One half was misheard or Finder has no such thing. Half a change is
    /// wrong, and so is refusing all of it.
    @Test(arguments: [
        ("Show this folder as a lift and sort by tags.", FinderGoal(sort: .tags), FinderPart.view, FinderGoal(sort: .tags)),
        ("Show this folder as a lift sorted by kind", FinderGoal(sort: .kind), .view, FinderGoal(sort: .kind)),
        ("Show this folder as a lisp.", FinderGoal(sort: .size), .view, FinderGoal()),
        ("Switch to I can view.", FinderGoal(view: .icons), .view, FinderGoal()),
        ("Set this folder to Colin view", FinderGoal(), .view, FinderGoal()),
        ("Show this as a table, ordered by when it was edited.", FinderGoal(sort: .dateModified), .view, FinderGoal(sort: .dateModified)),
        ("Show this as a list, ordered by popularity.", FinderGoal(view: .list), .sort, FinderGoal(view: .list)),
        ("Show this as a list by popularity.", FinderGoal(view: .list), .sort, FinderGoal(view: .list))
    ])
    func asksForTheHalfThatIsMissing(_ transcript: String, _ claimed: FinderGoal, _ part: FinderPart, _ rest: FinderGoal) {
        guard case .incomplete(let ask, let missing) = FinderEvidence.request(claimed, from: transcript) else {
            Issue.record("'\(transcript)' is half clear")
            return
        }
        #expect(missing == part)
        #expect(ask.goal() == rest)
    }

    @Test(arguments: [
        ("Don't show this as a list.", FinderGoal(view: .list)), ("Do not show this folder as a list.", FinderGoal(view: .list)),
        ("Please don't switch this over to icon view.", FinderGoal(view: .icons)), ("Not as a list.", FinderGoal(view: .list)),
        ("Don't sort these by date modified.", FinderGoal(sort: .dateModified)), ("Not by date modified.", FinderGoal(sort: .dateModified)),
        ("No date modified.", FinderGoal(sort: .dateModified)), ("Never show this as a list.", FinderGoal(view: .list))
    ])
    func aRefusalMissesNothing(_ transcript: String, _ claimed: FinderGoal) {
        #expect(FinderEvidence.request(FinderGoal(), from: transcript) == .stop)
        #expect(FinderEvidence.request(claimed, from: transcript) == .stop)
    }

    @Test(arguments: [
        ("Never mind sorting by size.", FinderGoal(sort: .size)),
        ("Never mind the list view.", FinderGoal(view: .list)),
        ("Show this in list view. Actually, no list view.", FinderGoal(view: .list)),
        ("Show icons, no icons please.", FinderGoal(view: .icons)),
        ("I'd rather not sort by date modified.", FinderGoal(sort: .dateModified)),
        ("Don't sort by size.", FinderGoal(sort: .size)),
        ("Keep it in list view.", FinderGoal(view: .list)),
        ("Sort by size, never mind.", FinderGoal(sort: .size)),
        ("Show icons and sort by name, no, forget all of that.", FinderGoal(view: .icons, sort: .name))
    ])
    func takingItBackIsNotAChange(_ transcript: String, _ claimed: FinderGoal) {
        #expect(FinderEvidence.request(claimed, from: transcript) == .stop)
    }

    @Test(arguments: [
        ("Can you see the list view?", FinderGoal(view: .list)),
        ("Did you sort this by name?", FinderGoal(sort: .name))
    ])
    func aQuestionIsNotAChange(_ transcript: String, _ claimed: FinderGoal) {
        #expect(FinderEvidence.request(claimed, from: transcript) == .question)
    }

    @Test(arguments: [
        ("Alphabetize this.", FinderGoal(view: .list, sort: .name), change(.unmentioned, .set(.name))),
        ("Sort the icons by name.", FinderGoal(view: .icons, sort: .name), change(.unmentioned, .set(.name))),
        ("Sort the columns by size.", FinderGoal(view: .columns, sort: .size), change(.unmentioned, .set(.size))),
        ("Go ahead and put the biggest files in order.", FinderGoal(sort: .size), change(.unmentioned, .set(.size))),
        ("Sort by name instead of size.", FinderGoal(sort: .name), change(.unmentioned, .set(.name))),
        ("Sort by most recently opened.", FinderGoal(sort: .dateLastOpened), change(.unmentioned, .set(.dateLastOpened))),
        ("Why don't you sort by size?", FinderGoal(sort: .size), change(.unmentioned, .set(.size))),
        ("Don't use icons, use a list.", FinderGoal(view: .list), change(.set(.list))),
        ("Use a list, not icons.", FinderGoal(view: .list), change(.set(.list))),
        ("Show icons, forget the list view.", FinderGoal(view: .icons), change(.set(.icons))),
        ("Sort by name, don't sort by size.", FinderGoal(sort: .name), change(.unmentioned, .set(.name))),
        ("No, list view would be better.", FinderGoal(view: .list), change(.set(.list))),
        ("No, sort by name.", FinderGoal(sort: .name), change(.unmentioned, .set(.name)))
    ])
    func keepsWhatTheWordsSupport(_ transcript: String, _ claimed: FinderGoal, _ request: FinderRequest) {
        #expect(FinderEvidence.request(claimed, from: transcript) == request)
    }

    /// Unmentioned keeps what the earlier request asked; called off does not.
    @Test(arguments: [
        ("Actually, icons please.", FinderGoal(view: .icons), change(.set(.icons))),
        ("Actually, don't sort them, just switch to gallery view.",
         FinderGoal(view: .gallery), change(.set(.gallery), .calledOff)),
        ("Actually, forget the sort, just show icons.", FinderGoal(view: .icons), change(.set(.icons), .calledOff)),
        ("Sort these by name, no wait, leave the sorting alone and just switch to icon view.",
         FinderGoal(view: .icons, sort: .name), change(.set(.icons), .calledOff)),
        ("Forget the list view, just sort by name.", FinderGoal(sort: .name), change(.calledOff, .set(.name))),
        ("Keep the list view but sort by name.", FinderGoal(sort: .name), change(.unmentioned, .set(.name))),
        ("Actually, icons, but keep the sort.", FinderGoal(view: .icons), change(.set(.icons))),
        // The model makes up a sort here.
        ("Actually, icons, but keep the sort.", FinderGoal(view: .icons, sort: .name), change(.set(.icons))),
        ("Actually, just switch to gallery view without sorting.",
         FinderGoal(view: .gallery), change(.set(.gallery), .calledOff)),
        ("Show the file names as icons.", FinderGoal(view: .icons), change(.set(.icons))),
        ("Icons, no sorting.", FinderGoal(view: .icons), change(.set(.icons), .calledOff)),
        ("Just show icons, not by size.", FinderGoal(view: .icons), change(.set(.icons), .calledOff))
    ])
    func tellsCalledOffFromUnmentioned(_ transcript: String, _ claimed: FinderGoal, _ request: FinderRequest) {
        #expect(FinderEvidence.request(claimed, from: transcript) == request)
    }

    /// Taking the whole request back leaves nothing of it to carry over,
    /// except what the same words ask to keep.
    @Test(arguments: [
        ("Forget all of that, show icons instead.", FinderGoal(view: .icons), change(.set(.icons), .calledOff)),
        ("Forget all that, sort by name.", FinderGoal(sort: .name), change(.calledOff, .set(.name))),
        ("Never mind, just show icons.", FinderGoal(view: .icons), change(.set(.icons), .calledOff)),
        ("Cancel that whole thing and just use gallery view.", FinderGoal(view: .gallery), change(.set(.gallery), .calledOff)),
        ("Wait, scratch that. Sort by name.", FinderGoal(sort: .name), change(.calledOff, .set(.name))),
        ("Forget what I said, show icons.", FinderGoal(view: .icons), change(.set(.icons), .calledOff)),
        ("Actually forget it just sort by name", FinderGoal(sort: .name), change(.calledOff, .set(.name))),
        ("Forget I said anything, I want icons.", FinderGoal(view: .icons), change(.set(.icons), .calledOff)),
        ("Leave everything alone, just sort by name.", FinderGoal(sort: .name), change(.calledOff, .set(.name))),
        ("Start over, show icons.", FinderGoal(view: .icons), change(.set(.icons), .calledOff)),
        ("Stop. Just show icons.", FinderGoal(view: .icons), change(.set(.icons), .calledOff)),
        ("Don't do that, show icons.", FinderGoal(view: .icons), change(.set(.icons), .calledOff)),
        ("Forget all that, show icons but keep the sort.", FinderGoal(view: .icons), change(.set(.icons))),
        ("Forget all that, sort by name but keep the view.", FinderGoal(sort: .name), change(.unmentioned, .set(.name))),
        // The model may still report what was taken back.
        ("Show icons and sort by name, forget all that, just a list.",
         FinderGoal(view: .list, sort: .name), change(.set(.list), .calledOff))
    ])
    func takingAllOfItBackKeepsNothing(_ transcript: String, _ claimed: FinderGoal, _ request: FinderRequest) {
        #expect(FinderEvidence.request(claimed, from: transcript) == request)
    }

    /// 'That' right after a wish means the wish, not the request before it.
    @Test(arguments: [
        ("Sort by size, scratch that, by name.", FinderGoal(sort: .name), change(.unmentioned, .set(.name))),
        ("Gallery, never mind, icons.", FinderGoal(view: .icons), change(.set(.icons))),
        ("Show icons and sort by name. Scratch that, show columns.",
         FinderGoal(view: .columns), change(.set(.columns), .calledOff)),
        ("Make it icons instead.", FinderGoal(view: .icons), change(.set(.icons))),
        ("Wait, no, sort by name.", FinderGoal(sort: .name), change(.unmentioned, .set(.name))),
        ("Don't cancel that, show icons too.", FinderGoal(view: .icons), change(.set(.icons)))
    ])
    func takingPartOfItBackKeepsTheRest(_ transcript: String, _ claimed: FinderGoal, _ request: FinderRequest) {
        #expect(FinderEvidence.request(claimed, from: transcript) == request)
    }

    @Test func modelAnswersOutsideTheListsAreUnsupported() {
        let text = "Show this as a list."
        #expect(FinderAnswer(kind: .change, view: .list, sort: .unlisted, extra: .no).request(from: text) == .unsupported)
        #expect(FinderAnswer(kind: .change, view: .list, sort: .none, extra: .yes).request(from: text) == .unsupported)
        #expect(FinderAnswer(kind: .change, view: .none, sort: .none, extra: .no).request(from: text) == .incomplete(FinderAsk(), .view))
        #expect(FinderAnswer(kind: .change, view: .none, sort: .unlisted, extra: .no).request(from: "Sort by color.") == .unsupported)
        #expect(FinderAnswer(kind: .change, view: .list, sort: .none, extra: .no).request(from: text)
            == .change(FinderAsk(view: .set(.list))))
    }
}

/// A misheard correction must not fall back on what it corrects.
struct FinderCorrectionEvidenceTests {
    /// Nobody pauses there, but the recognizer sometimes writes a comma.
    @Test(arguments: ["Not, by size.", "Actually not, by size", "Don't, sort by size."]) func aCommaDoesNotUndoANegation(_ words: String) {
        #expect(FinderEvidence.request(FinderGoal(sort: .size), from: words) == .stop)
    }

    @Test(arguments: ["Sort by size, actually thought my aim", "Sort by size. Wait, sorry, it by tame"])
    func aCorrectionNobodyUnderstoodIsUnclear(_ transcript: String) {
        #expect(FinderEvidence.request(FinderGoal(sort: .size), from: transcript) == .unclear)
    }

    @Test func aNegationInOneSentenceHolds() {
        #expect(FinderEvidence.request(FinderGoal(sort: .size), from: "Do not sort these files By size.") != .change(FinderAsk(FinderGoal(sort: .size))))
    }

    @Test func aCorrectionThatWasUnderstoodCounts() {
        #expect(FinderEvidence.request(FinderGoal(sort: .name), from: "Sort by size, actually by name")
            == .change(FinderAsk(FinderGoal(sort: .name))))
    }
}
