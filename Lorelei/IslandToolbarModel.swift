//
//  IslandToolbarModel.swift
//  Lorelei
//
//  Pure geometry and activity helpers for the island toolbar.
//

import CoreGraphics
import Foundation

nonisolated enum IslandActivity: Equatable, Sendable {
    case idle
    case listening
    case transcribing
    case working
    case finished(success: Bool)

    static func activity(for status: LoreleiRunStatus) -> IslandActivity {
        switch status {
        case .idle:
            .idle
        case .listening:
            .listening
        case .transcribing:
            .transcribing
        case .working:
            .working
        case .finished(let success):
            .finished(success: success)
        }
    }

    var isShown: Bool { self != .idle }
}

nonisolated enum IslandGeometry {
    static let trayWidth: CGFloat = 132
    static let trayHeight: CGFloat = 40
    static let trayCornerRadius: CGFloat = 17
    static let islandBottomRadius: CGFloat = 14
    static let shadowMargin: CGFloat = 12
    static let expandedPanelSize = CGSize(width: 460, height: 268)
    static let minNotchWidth: CGFloat = 150
    static let maxNotchWidth: CGFloat = 260
    static let fallbackNotchWidth: CGFloat = 190
    static let flatScreenIslandHeight: CGFloat = 24

    /// Physical notch width from screen auxiliary top areas when both sides
    /// are present; otherwise the fallback. Clamped to 150...260.
    static func notchWidth(
        screenFrame: CGRect,
        auxiliaryTopLeftWidth: CGFloat?,
        auxiliaryTopRightWidth: CGFloat?
    ) -> CGFloat {
        guard let left = auxiliaryTopLeftWidth, let right = auxiliaryTopRightWidth else {
            return fallbackNotchWidth
        }
        let raw = screenFrame.width - left - right
        return min(max(raw, minNotchWidth), maxNotchWidth)
    }

    /// The island extends slightly past the physical cutout on each side so
    /// hairline mismatches between the computed and real notch width are
    /// absorbed, and the island reads as a deliberate extension of the notch
    /// (owner-observed sliver during visual QA).
    static let edgeOverhang: CGFloat = 4

    /// Island body size. Height matches the menu-bar/notch safe area when
    /// present; flat screens use a compact 24pt bar.
    static func islandSize(notchWidth: CGFloat, safeAreaTop: CGFloat) -> CGSize {
        let height = safeAreaTop > 0 ? safeAreaTop : flatScreenIslandHeight
        return CGSize(width: notchWidth + edgeOverhang * 2, height: height)
    }

    static func windowSize(islandSize: CGSize) -> CGSize {
        CGSize(width: islandSize.width + shadowMargin * 2, height: islandSize.height + trayHeight)
    }
}
