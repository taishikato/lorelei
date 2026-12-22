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
        ("Icons by kind, no, by date added.", FinderGoal(view: .icons, sort: .dateAdded)),
        ("Sort by name instead.", FinderGoal(sort: .name))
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
        "Put this list in alphabetical order.",
        "List these files by size.",
        "Show it as a list. Actually, no.",
        "Sort by size, no wait, show it as a list.",
        ""
    ])
    func leavesTheRestToTheModel(_ transcript: String) {
        #expect(FinderPhraseParser.parse(transcript) == nil)
    }
}

@MainActor
struct FinderEvidenceTests {
    @Test func refusesASortTheUserDidNotName() {
        #expect(FinderEvidence.supported(FinderGoal(sort: .dateCreated), by: "Sort by date taken.") == nil)
        #expect(FinderEvidence.supported(FinderGoal(sort: .size), by: "Order the photos by resolution.") == nil)
    }

    @Test func dropsAViewTheUserDidNotMention() {
        #expect(FinderEvidence.supported(FinderGoal(view: .list, sort: .name), by: "Alphabetize this.")
            == FinderGoal(sort: .name))
    }

    @Test func refusesARequestWithAnotherActionInIt() {
        #expect(FinderEvidence.supported(FinderGoal(sort: .name), by: "Sort by name and show the path bar.") == nil)
    }

    @Test(arguments: [
        "Sort by name and open the first one.",
        "Sort by name and add a tag to the first file.",
        "Sort by name and change the label to red."
    ])
    func ordinaryVerbsAreNotEvidence(_ transcript: String) {
        #expect(FinderEvidence.supported(FinderGoal(sort: .name), by: transcript) == nil)
    }

    @Test func refusesASortNamedInPassing() {
        #expect(FinderEvidence.supported(
            FinderGoal(sort: .dateModified), by: "Change the sort to date created."
        ) == nil)
        #expect(FinderEvidence.supported(FinderGoal(sort: .dateAdded), by: "Put them in order by date.") == nil)
        #expect(FinderEvidence.supported(FinderGoal(sort: .size), by: "Sort by name instead of size.") == nil)
        #expect(FinderEvidence.supported(FinderGoal(sort: .name), by: "Sort by name instead of size.")
            == FinderGoal(sort: .name))
    }

    @Test(arguments: ["Sort by size, smallest first.", "Sort by size in reverse.", "Sort by size, descending."])
    func refusesADirection(_ transcript: String) {
        #expect(FinderEvidence.supported(FinderGoal(sort: .size), by: transcript) == nil)
    }

    @Test func acceptsAnOpeningPhraseBeforeAnd() {
        #expect(FinderEvidence.supported(FinderGoal(sort: .size), by: "Go ahead and put the biggest files in order.")
            == FinderGoal(sort: .size))
    }

    @Test func refusesHalfOfWhatTheUserAskedFor() {
        #expect(FinderEvidence.supported(
            FinderGoal(sort: .dateModified), by: "Show this as a table, ordered by when it was edited."
        ) == nil)
    }

    @Test func modelAnswersOutsideTheListsAreUnsupported() {
        #expect(FinderAnswer(kind: .change, view: .list, sort: .unlisted, extra: .no).request == .unsupported)
        #expect(FinderAnswer(kind: .change, view: .list, sort: .none, extra: .yes).request == .unsupported)
        #expect(FinderAnswer(kind: .change, view: .none, sort: .none, extra: .no).request == .unsupported)
        #expect(FinderAnswer(kind: .change, view: .list, sort: .none, extra: .no).request
            == .change(FinderGoal(view: .list)))
    }
}
