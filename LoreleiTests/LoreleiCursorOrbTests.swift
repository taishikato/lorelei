//
//  LoreleiCursorOrbTests.swift
//  LoreleiTests
//

import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import Lorelei

struct LoreleiCursorOrbTests {
    @Test func appKitPointConvertsAXFrameCenterToBottomLeftOrigin() async throws {
        let point = LoreleiCursorOrbGeometry.appKitPoint(
            fromAXFrameCenter: CGRect(x: 100, y: 50, width: 20, height: 10),
            primaryScreenHeight: 1000
        )

        #expect(point == CGPoint(x: 110, y: 945))
    }

    @Test func appKitPointConvertsFrameNearTopOfScreen() async throws {
        let point = LoreleiCursorOrbGeometry.appKitPoint(
            fromAXFrameCenter: CGRect(x: 12, y: 0, width: 40, height: 20),
            primaryScreenHeight: 900
        )

        #expect(point == CGPoint(x: 32, y: 890))
    }

    @Test func appKitPointPreservesNegativeXOnSecondaryScreens() async throws {
        let point = LoreleiCursorOrbGeometry.appKitPoint(
            fromAXFrameCenter: CGRect(x: -220, y: 300, width: 60, height: 80),
            primaryScreenHeight: 1200
        )

        #expect(point == CGPoint(x: -190, y: 860))
    }

    @Test func travelDurationUsesFloorCeilingAndDistanceScale() async throws {
        #expect(LoreleiCursorOrbGeometry.travelDuration(from: .zero, to: .zero) == 0.18)
        #expect(LoreleiCursorOrbGeometry.travelDuration(from: .zero, to: CGPoint(x: 5000, y: 0)) == 0.45)
        #expect(LoreleiCursorOrbGeometry.travelDuration(from: .zero, to: CGPoint(x: 660, y: 0)) == 0.3)
    }

    @MainActor
    @Test func executorDoesNotVisualizeStaleElementLookup() async throws {
        let executor = AXDesktopActionExecutor()
        let visualizer = RecordingDesktopActionVisualizer()
        executor.visualizer = visualizer

        let outcome = await executor.perform(.press, elementID: "e99", isTurnCurrent: { true })

        #expect(outcome == DesktopActionOutcome(
            success: false,
            message: DesktopActionError.staleElementID("e99").toolMessage
        ))
        #expect(visualizer.animatedFrames.isEmpty)
    }

    /// The orb animation takes up to half a second. A turn stopped or
    /// replaced during it must not press the element or set its text.
    @MainActor
    @Test(arguments: [(setsText: false, abandons: true), (false, false), (true, true), (true, false)])
    func executorChecksTheTurnAgainAfterTheAnimation(setsText: Bool, abandons: Bool) async throws {
        let mutations = StringRecorder()
        let executor = AXDesktopActionExecutor(
            hasAccessibilityPermission: { true },
            elementIO: AXDesktopElementIO(
                frame: { _ in CGRect(x: 10, y: 10, width: 40, height: 20) },
                performAction: { _, action in
                    mutations.record("perform:\(action as String)")
                    return .success
                },
                setAttributeValue: { _, attribute, _ in
                    mutations.record("set:\(attribute as String)")
                    return .success
                }
            )
        )
        let ownership = TurnOwnership()
        let visualizer = RecordingDesktopActionVisualizer(onAnimate: {
            if abandons {
                ownership.isCurrent = false
            }
        })
        executor.visualizer = visualizer
        let elementID = executor.registerElementForTesting(AXUIElementCreateApplication(getpid()))

        let outcome: DesktopActionOutcome
        if setsText {
            outcome = await executor.setText(
                "hello",
                elementID: elementID,
                mode: .replace,
                isTurnCurrent: { ownership.isCurrent }
            )
        } else {
            outcome = await executor.perform(.press, elementID: elementID, isTurnCurrent: { ownership.isCurrent })
        }

        #expect(visualizer.animatedFrames.count == 1)
        if abandons {
            #expect(outcome == .abandonedTurn)
            #expect(mutations.values.isEmpty)
        } else {
            #expect(outcome == DesktopActionOutcome(success: true, message: "ok"))
            #expect(mutations.values == [setsText ? "set:AXValue" : "perform:AXPress"])
        }
    }
}

@MainActor
private final class RecordingDesktopActionVisualizer: DesktopActionVisualizing {
    var animatedFrames: [CGRect] = []
    private let onAnimate: @MainActor () -> Void

    init(onAnimate: @escaping @MainActor () -> Void = {}) {
        self.onAnimate = onAnimate
    }

    func animateAction(toAXFrame frame: CGRect) async {
        animatedFrames.append(frame)
        onAnimate()
    }

    func concealForScreenshot() {}

    func revealAfterScreenshot() {}
}
