internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing
internal import WindowServer

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let toolbar = CGRect(x: 100, y: 228, width: 800, height: 40)
private let closeButton = CGRect(x: 480, y: 218, width: 14, height: 16)

private let surfaces: [(surface: ActionStep.PressSurface, starts: Bool)] = [
    (window(at: 500, 227), true), (window(at: 500, 228), false), (window(at: 500, 228, bars: [toolbar]), true), (window(at: 500, 268, bars: [toolbar]), false),
    (window(at: 500, 210, bars: [toolbar], responsive: true), false), (window(at: 500, 240, bars: [toolbar], responsive: true), false), (window(at: 500, 200, titled: 0), false),
    (window(at: 103, 500, resizable: true, responsive: true), true), (window(at: 104, 500, resizable: true, responsive: true), false), (window(at: 896, 500, resizable: true), true),
    (window(at: 895, 500, resizable: true), false), (window(at: 103, 500), false), (panel(at: 210), true), (panel(at: 253), true), (panel(at: 254), false)
]

private func window(at x: Double, _ y: Double, titled: CGFloat = 28, bars: [CGRect] = [], resizable: Bool = false, responsive: Bool = false) -> ActionStep.PressSurface {
    .init(point: CGPoint(x: x, y: y), window: CGRect(x: 100, y: 200, width: 800, height: 600), titled: titled, parts: [], bars: bars, resizable: resizable, responsive: responsive)
}

private func panel(at y: Double) -> ActionStep.PressSurface {
    .init(point: CGPoint(x: 900, y: y), window: CGRect(x: 460, y: 198, width: 880, height: 448), titled: 28, parts: [closeButton], bars: [], resizable: true, responsive: false)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct PointerTests {
    @Test(arguments: surfaces) func startsAWindowSessionOnlyOnUnansweredChromeOrAResizeEdge(surface: ActionStep.PressSurface, starts: Bool) {
        expectNoDifference(surface.startsWindowSession(within: 4), starts)
    }

    @Test(
        arguments: [
            (.zero, CGPoint(x: 0, y: 1117), nil), (nil, CGPoint(x: 0, y: 1117), nil), (CGRect(x: 100, y: 200, width: 60, height: 20), CGPoint(x: 0, y: 1117), SIMD2(130, 210)),
            (CGRect(x: 100, y: 200, width: 60, height: 20), CGPoint(x: 110, y: 205), SIMD2(110, 205))
        ] as [(CGRect?, CGPoint?, SIMD2<Double>?)]) func aimsAtAPointInsideTheElementFrameOrNowhere(frame: CGRect?, activation: CGPoint?, aimed: SIMD2<Double>?)
    { expectNoDifference(ActionStep.Sample.center(of: frame, preferring: activation)?.at, aimed) }

    @Test(arguments: [false, true]) func aHoverIsProvenByItsPixelsOnlyWhereTheyAreAsked(isAsked: Bool) {
        let readBack = ActionStep.ReadBack(of: Input<ActionStep.Sample>(.hover), observing: isAsked ? [.pixels] : [])
        expectNoDifference([readBack.pixels != nil, readBack.posting != nil], [isAsked, !isAsked])
    }

    @Test func writesACustomCursorBesideItsTag() throws {
        let tree = InterfaceTree(
            sequence: 0, containers: [], located: [:],
            pointer: .init(
                cursor: .custom(digest: Data([0xAB, 0xCD, 0x12, 0x34]), hotSpot: CGPoint(x: 4, y: 6), size: CGSize(width: 24, height: 24)), draggingFrame: CGRect(x: 10, y: 20, width: 40, height: 40)))
        let cursor = try JSONValue(encoding: tree)["pointer"]?["cursor"]
        expectNoDifference(cursor?["_tag"], .string("custom"))
        expectNoDifference(cursor?["digest"], .string("q80SNA=="))
    }
}
