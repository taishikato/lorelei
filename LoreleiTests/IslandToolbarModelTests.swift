//
//  IslandToolbarModelTests.swift
//  LoreleiTests
//

import Foundation
import CoreGraphics
import Testing
@testable import Lorelei

struct IslandToolbarModelTests {

    @Test func activityMapsEveryRunStatus() {
        #expect(IslandActivity.activity(for: .idle) == .idle)
        #expect(IslandActivity.activity(for: .listening) == .listening)
        #expect(IslandActivity.activity(for: .transcribing) == .transcribing)
        #expect(IslandActivity.activity(for: .working("lorelei.set_text")) == .working)
        #expect(IslandActivity.activity(for: .needsApproval("Run command")) == .needsApproval)
        #expect(IslandActivity.activity(for: .finished(success: true)) == .finished(success: true))
        #expect(IslandActivity.activity(for: .finished(success: false)) == .finished(success: false))
    }

    @Test func pendingApprovalActivityTakesPrecedenceExceptWhileListening() {
        #expect(IslandActivity.activity(
            for: .listening,
            pendingApprovalTitle: "Computer Use"
        ) == .listening)
        #expect(IslandActivity.activity(
            for: .transcribing,
            pendingApprovalTitle: "Computer Use"
        ) == .needsApproval)
        #expect(IslandActivity.activity(
            for: .working("lorelei.set_text"),
            pendingApprovalTitle: "Computer Use"
        ) == .needsApproval)
        #expect(IslandActivity.activity(
            for: .idle,
            pendingApprovalTitle: "Computer Use"
        ) == .needsApproval)

        let statuses: [LoreleiRunStatus] = [
            .idle,
            .listening,
            .transcribing,
            .working("lorelei.set_text"),
            .needsApproval("Run command"),
            .finished(success: true),
            .finished(success: false)
        ]
        for status in statuses {
            #expect(
                IslandActivity.activity(for: status, pendingApprovalTitle: nil)
                    == IslandActivity.activity(for: status)
            )
        }
    }

    @Test func onlyIdleShowsNothing() {
        #expect(!IslandActivity.idle.isShown)
        for activity in [IslandActivity.listening, .transcribing, .working, .needsApproval, .finished(success: true), .finished(success: false)] {
            #expect(activity.isShown)
        }
    }

    @Test func notchWidthUsesBothAuxiliaryAreasAndClamps() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)

        let matched = IslandGeometry.notchWidth(
            screenFrame: screen,
            auxiliaryTopLeftWidth: 661,
            auxiliaryTopRightWidth: 661
        )
        #expect(matched == 190)

        let wide = IslandGeometry.notchWidth(
            screenFrame: screen,
            auxiliaryTopLeftWidth: 600,
            auxiliaryTopRightWidth: 600
        )
        #expect(wide == 260)

        let narrow = IslandGeometry.notchWidth(
            screenFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
            auxiliaryTopLeftWidth: 340,
            auxiliaryTopRightWidth: 340
        )
        #expect(narrow == 150)
    }

    @Test func notchWidthFallsBackWhenAuxiliaryMissing() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        #expect(
            IslandGeometry.notchWidth(
                screenFrame: screen,
                auxiliaryTopLeftWidth: nil,
                auxiliaryTopRightWidth: 661
            ) == IslandGeometry.fallbackNotchWidth
        )
        #expect(
            IslandGeometry.notchWidth(
                screenFrame: screen,
                auxiliaryTopLeftWidth: 661,
                auxiliaryTopRightWidth: nil
            ) == IslandGeometry.fallbackNotchWidth
        )
        #expect(
            IslandGeometry.notchWidth(
                screenFrame: screen,
                auxiliaryTopLeftWidth: nil,
                auxiliaryTopRightWidth: nil
            ) == IslandGeometry.fallbackNotchWidth
        )
    }

    @Test func islandHeightUsesSafeAreaOrFlatFallback() {
        let expectedWidth = 190 + IslandGeometry.edgeOverhang * 2
        let notched = IslandGeometry.islandSize(notchWidth: 190, safeAreaTop: 32)
        #expect(notched == CGSize(width: expectedWidth, height: 32))

        let flat = IslandGeometry.islandSize(notchWidth: 190, safeAreaTop: 0)
        #expect(flat == CGSize(width: expectedWidth, height: IslandGeometry.flatScreenIslandHeight))
    }

    @MainActor @Test func theVoiceSessionTakesThePlaceOfTheActivity() {
        let state = LoreleiToolbarExpansionState()
        #expect(state.showsIsland(during: .working) && !state.showsIsland(during: .idle))
        state.isVoiceSessionShown = true
        #expect(!state.showsIsland(during: .working))
        // An approval opens the panel.
        state.isExpanded = true
        #expect(state.showsIsland(during: .needsApproval))
    }

    @Test func windowSizeFitsShadowAndTray() {
        let island = CGSize(width: 190, height: 32)
        let window = IslandGeometry.windowSize(islandSize: island)
        #expect(window.width == island.width + IslandGeometry.shadowMargin * 2)
        #expect(window.height == island.height + IslandGeometry.trayHeight)
    }

    @Test func approvalGivesThePanelExtraHeight() {
        let plain = IslandGeometry.expandedPanelHeight(hasPendingApproval: false)
        let approving = IslandGeometry.expandedPanelHeight(hasPendingApproval: true)

        #expect(plain == IslandGeometry.expandedPanelSize.height)
        #expect(approving == plain + IslandGeometry.approvalPanelExtraHeight)
        // The approval block plus the Stop button need real room, or the
        // conversation is squeezed out exactly when it matters most.
        #expect(IslandGeometry.approvalPanelExtraHeight >= 120)
    }
}
