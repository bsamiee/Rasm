internal import CustomDump
internal import Foundation
internal import MacOSSPI
internal import QuartzCore
internal import SwiftUI
internal import Testing

@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

struct BackdropTests {
    // --- [MATERIAL]

    @Test func aBackdropKeepsTheSystemsNormalizingFilterAndItsOwnUntilOneIsRefused() throws {
        let sampled = CABackdropLayer()
        sampled.filters = ["sdrNormalize", "gaussianBlur", "colorSaturate"].compactMap { type in CAFilter(type: type) }
        let normalizing = (sampled.filters as? [CAFilter])?.first
        let shown = try #require(sampled.sample(Backdrop(blurRadius: 16, saturation: 1.8), in: .zero))
        expectNoDifference(shown.map(\.type), ["sdrNormalize", "colorSaturate", "gaussianBlur", "colorBrightness"])
        #expect(shown.first === normalizing)
        expectNoDifference(layerFilterNumber(shown[2], for: ca_filter_input_radius()), 16)
        expectNoDifference(sampled.scale, 0.25)
        let again = try #require(sampled.sample(Backdrop(blurRadius: 16, saturation: 1.8), in: .zero))
        expectNoDifference(again.map(ObjectIdentifier.init), shown.map(ObjectIdentifier.init))
        #expect(sampled.sample(Backdrop(blurRadius: .nan), in: .zero) == nil)
        expectNoDifference((sampled.filters as? [CAFilter])?.map(ObjectIdentifier.init), shown.map(ObjectIdentifier.init))
        expectNoDifference(sampled.scale, 0.25)
    }

    @Test(arguments: [(4, 1), (8, 1), (16, 0.25), (64, 0.125)] as [(Double, Double)]) func aSmallRadiusIsBlurredFromASharpCapture(radius: Double, scale: Double) {
        expectNoDifference(Backdrop(blurRadius: radius).captureScale, scale)
    }

    // --- [FADE]

    @Test(arguments: [false, true]) func aBlurFallsFromTheTopOfItsSideWithTheCubeOfTheDistance(isMirrored: Bool) throws {
        let backdrop = Backdrop(fade: EdgeInsets(top: 0, leading: 20, bottom: 127, trailing: 0))
        let mask = try #require(backdrop.mask(in: CGSize(width: 100, height: 254), isMirrored: isMirrored))
        let bytes = try #require(mask.dataProvider?.data as Data?)
        let strength = { (row: Int, column: Int) in Int(bytes[row * mask.bytesPerRow + column * 4 + 3]) }
        let (faded, whole) = isMirrored ? (127, 0) : (0, 127)
        expectNoDifference([0, 63, 95, 127].map { row in strength(row, whole) }, [255, 255, 33, 0])
        expectNoDifference(strength(0, faded), 0)
    }

    @Test func aFadingBlurIsFittedAgainOnlyWhenItsLayerChangesSize() throws {
        let sampled = CABackdropLayer()
        let backdrop = Backdrop(fade: EdgeInsets(top: 0, leading: 0, bottom: 24, trailing: 0))
        let size = CGSize(width: 100, height: 48)
        let shown = try [false, false, true].map { isRefitted in try #require(sampled.sample(backdrop, in: size, isRefitted: isRefitted)) }
        expectNoDifference(shown[0].map(\.type), ["colorSaturate", "variableBlur", "colorBrightness"])
        #expect(layerFilterHasMask(shown[0][1]))
        expectNoDifference(shown[1].map(ObjectIdentifier.init), shown[0].map(ObjectIdentifier.init))
        #expect(shown[2][1] !== shown[0][1])
    }

    // --- [WITHIN_WINDOW]

    @Test func everyBackdropUnderALayerSamplesItsOwnWindow() {
        let (root, near, card, deep) = (CALayer(), CABackdropLayer(), CALayer(), CABackdropLayer())
        (root.sublayers, card.sublayers) = ([near, card], [deep])
        (near.windowServerAware, deep.windowServerAware) = (true, true)
        root.keepBackdropsWithinWindow()
        expectNoDifference([near.windowServerAware, deep.windowServerAware], [false, false])
    }

    // --- [LUMINANCE]

    @Test func aSilentLayerIsPutInAgainFiveTimesInARowAndACoveredOneNever() {
        var silence = SilenceWatch()
        let covered = (0..<9).map { _ in silence.needsRestart(after: 0, isVisible: false) }
        let restarts = [0, 0, 0, 0, 0, 0, 3, 0].map { readings in silence.needsRestart(after: readings, isVisible: true) }
        expectNoDifference(covered, Array(repeating: false, count: 9))
        expectNoDifference(restarts, [true, true, true, true, true, false, false, true])
    }
}
