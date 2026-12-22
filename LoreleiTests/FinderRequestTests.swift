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
        // Only half of it.
        ("Show this as a table, ordered by when it was edited.", FinderGoal(sort: .dateModified)),
        ("Show this as a list, ordered by popularity.", FinderGoal(view: .list)),
        ("Show this as a list by popularity.", FinderGoal(view: .list)),
        // Something else as well.
        ("Sort by name and show the path bar.", FinderGoal(sort: .name)),
        ("Sort by name and open the first one.", FinderGoal(sort: .name)),
        ("Sort by name and add a tag to the first file.", FinderGoal(sort: .name)),
        ("Sort by name and change the label to red.", FinderGoal(sort: .name)),
        ("Sort by name, delete the first one.", FinderGoal(sort: .name)),
        ("Switch to list view and sort by download count.", FinderGoal(view: .list)),
        // A direction.
        ("Sort by size, smallest first.", FinderGoal(sort: .size)),
        ("Sort by size in reverse.", FinderGoal(sort: .size)),
        ("Sort by size, descending.", FinderGoal(sort: .size)),
        ("Sort by size from small to large.", FinderGoal(sort: .size)),
        ("Sort by size, larger items first.", FinderGoal(sort: .size))
    ])
    func refuses(_ transcript: String, _ claimed: FinderGoal) {
        #expect(FinderEvidence.request(claimed, from: transcript) == .unsupported)
    }

    @Test(arguments: [
        ("Never mind sorting by size.", FinderGoal(sort: .size)),
        ("Never mind the list view.", FinderGoal(view: .list)),
        ("Show this in list view. Actually, no list view.", FinderGoal(view: .list)),
        ("Show icons, no icons please.", FinderGoal(view: .icons)),
        ("I'd rather not sort by date modified.", FinderGoal(sort: .dateModified)),
        ("Don't sort by size.", FinderGoal(sort: .size)),
        ("Keep it in list view.", FinderGoal(view: .list))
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
        ("Show the file names as icons.", FinderGoal(view: .icons), change(.set(.icons))),
        ("Icons, no sorting.", FinderGoal(view: .icons), change(.set(.icons), .calledOff)),
        ("Just show icons, not by size.", FinderGoal(view: .icons), change(.set(.icons), .calledOff))
    ])
    func tellsCalledOffFromUnmentioned(_ transcript: String, _ claimed: FinderGoal, _ request: FinderRequest) {
        #expect(FinderEvidence.request(claimed, from: transcript) == request)
    }

    @Test func modelAnswersOutsideTheListsAreUnsupported() {
        let text = "Show this as a list."
        #expect(FinderAnswer(kind: .change, view: .list, sort: .unlisted, extra: .no).request(from: text) == .unsupported)
        #expect(FinderAnswer(kind: .change, view: .list, sort: .none, extra: .yes).request(from: text) == .unsupported)
        #expect(FinderAnswer(kind: .change, view: .none, sort: .none, extra: .no).request(from: text) == .unsupported)
        #expect(FinderAnswer(kind: .change, view: .list, sort: .none, extra: .no).request(from: text)
            == .change(FinderAsk(view: .set(.list))))
    }
}
