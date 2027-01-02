internal import CustomDump
internal import Foundation
internal import MacOSSPI
internal import QuartzCore
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct BackdropTests {
    @Test func aBackdropKeepsTheSystemsNormalizingFilterAndItsOwnUntilOneIsRefused() throws {
        let sampled = CABackdropLayer()
        sampled.filters = [.sdrNormalize, .gaussianBlur, .colorSaturate].compactMap { (type: CAFilterType) in CAFilter.make(type, numbers: [:], mask: nil) }
        let normalizing = (sampled.filters as? [CAFilter])?.first
        let shown = try #require(sampled.sample(BackdropConfiguration(blurRadius: 16, saturation: 1.8), in: .zero))
        let expected: [CAFilterType] = [.sdrNormalize, .colorSaturate, .gaussianBlur, .colorBrightness]
        #expect(shown.elementsEqual(expected) { $0.matches($1, numbers: [:]) })
        #expect(shown.first === normalizing)
        #expect(shown[2].matches(.gaussianBlur, numbers: [.radius: 16, .normalizeEdges: true]))
        expectNoDifference(sampled.captureScale?.doubleValue, 0.25)
        let again = try #require(sampled.sample(BackdropConfiguration(blurRadius: 16, saturation: 1.8), in: .zero))
        expectNoDifference(again.map(ObjectIdentifier.init), shown.map(ObjectIdentifier.init))
        #expect(sampled.sample(BackdropConfiguration(blurRadius: .nan), in: .zero) == nil)
        expectNoDifference((sampled.filters as? [CAFilter])?.map(ObjectIdentifier.init), shown.map(ObjectIdentifier.init))
        expectNoDifference(sampled.captureScale?.doubleValue, 0.25)
    }

    @Test(arguments: [(4, 1), (8, 1), (16, 0.25), (64, 0.125)] as [(Double, Double)]) func aSmallRadiusIsBlurredFromASharpCapture(radius: Double, scale: Double) {
        expectNoDifference(BackdropConfiguration(blurRadius: radius).captureScale, scale)
    }

    @Test(arguments: [false, true]) func aBlurFallsFromTheTopOfItsSideWithTheCubeOfTheDistance(isMirrored: Bool) throws {
        let backdrop = BackdropConfiguration(fade: EdgeInsets(top: 0, leading: 20, bottom: 127, trailing: 0))
        let mask = try #require(backdrop.mask(in: CGSize(width: 100, height: 254), isMirrored: isMirrored))
        let bytes = try #require(mask.dataProvider?.data as Data?)
        let strength = { (row: Int, column: Int) in Int(bytes[row * mask.bytesPerRow + column * 4 + 3]) }
        let (faded, whole) = isMirrored ? (127, 0) : (0, 127)
        expectNoDifference([0, 63, 95, 127].map { row in strength(row, whole) }, [255, 255, 33, 0])
        expectNoDifference(strength(0, faded), 0)
    }

    @Test func aFadingBlurIsFittedAgainOnlyWhenItsLayerChangesSize() throws {
        let sampled = CABackdropLayer()
        let backdrop = BackdropConfiguration(fade: EdgeInsets(top: 0, leading: 0, bottom: 24, trailing: 0))
        let size = CGSize(width: 100, height: 48)
        let shown = try [false, false, true].map { isRefitted in try #require(sampled.sample(backdrop, in: size, isRefitted: isRefitted)) }
        let expected: [CAFilterType] = [.colorSaturate, .variableBlur, .colorBrightness]
        #expect(shown[0].elementsEqual(expected) { $0.matches($1, numbers: [:]) })
        #expect(shown[0][1].hasMask)
        expectNoDifference(shown[1].map(ObjectIdentifier.init), shown[0].map(ObjectIdentifier.init))
        #expect(shown[2][1] !== shown[0][1])
        let refused = BackdropConfiguration(blurRadius: backdrop.blurRadius * 2, fade: backdrop.fade, maskSamples: .max)
        #expect(sampled.sample(refused, in: size, isRefitted: true) == nil)
        expectNoDifference((sampled.filters as? [CAFilter])?.map(ObjectIdentifier.init), shown[2].map(ObjectIdentifier.init))
        expectNoDifference(sampled.captureScale?.doubleValue, backdrop.captureScale)
    }

    @Test func everyBackdropUnderALayerSamplesItsOwnWindow() {
        let (root, near, card, deep) = (CALayer(), CABackdropLayer(), CALayer(), CABackdropLayer())
        (root.sublayers, card.sublayers) = ([near, card], [deep])
        [near, deep].forEach { $0.setWindowServerAware(true) }
        root.keepBackdropsWithinWindow()
        expectNoDifference([near, deep].map { $0.isWindowServerAware?.boolValue }, [false, false])
    }

    @Test func aSilentLayerIsPutInAgainFiveTimesInARowAndACoveredOneNever() {
        var silence = SilenceWatch()
        let covered = (0..<9).map { _ in silence.needsRestart(after: 0, isVisible: false) }
        let restarts = [0, 0, 0, 0, 0, 0, 3, 0].map { readings in silence.needsRestart(after: readings, isVisible: true) }
        expectNoDifference(covered, Array(repeating: false, count: 9))
        expectNoDifference(restarts, [true, true, true, true, true, false, false, true])
    }
}
