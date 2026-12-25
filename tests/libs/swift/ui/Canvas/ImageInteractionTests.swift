internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Testing

@testable internal import Canvas

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct ImageInteractionTests {
    @Test func aPictureMovedAndScaledPastItsViewIsStatedInPartsOfThatView() {
        let view = ImageInteractionView()
        view.placement = CGRect(x: -100, y: 25, width: 400, height: 200)
        expectNoDifference(view.contentsRect(for: view.overlay), CGRect(x: 0, y: 0, width: 1, height: 1))
        view.setFrameSize(CGSize(width: 200, height: 100))
        expectNoDifference(view.contentsRect(for: view.overlay), CGRect(x: -0.5, y: view.overlay.isFlipped ? 0.25 : -1.25, width: 2, height: 2))
    }
}
