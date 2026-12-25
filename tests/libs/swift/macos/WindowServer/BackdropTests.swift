internal import CustomDump
internal import MacOSSPI
internal import QuartzCore
internal import Testing

@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

struct BackdropTests {
    // --- [MATERIAL]

    @Test func aBackdropKeepsTheSystemsNormalizingFilterAndReplacesTheRest() throws {
        let (root, sampled, tint) = (CALayer(), CABackdropLayer(), CALayer())
        (root.sublayers, sampled.filters) = ([sampled, tint], ["sdrNormalize", "gaussianBlur", "colorSaturate"].compactMap { type in CAFilter(type: type) })
        root.show(Backdrop(blurRadius: 16, saturation: 1.8))
        let filters = try #require(sampled.filters as? [CAFilter])
        expectNoDifference(filters.map(\.type), ["sdrNormalize", "colorSaturate", "gaussianBlur", "colorBrightness"])
        expectNoDifference(filters[2].value(forKey: "inputRadius") as? Double, 16)
        expectNoDifference(sampled.scale, 0.25)
        expectNoDifference([sampled.isHidden, tint.isHidden], [false, true])
    }

    @Test func theSameBackdropShownAgainKeepsItsFilters() throws {
        let (root, sampled) = (CALayer(), CABackdropLayer())
        root.sublayers = [sampled]
        root.show(Backdrop(blurRadius: 16))
        let first = try #require(sampled.filters as? [CAFilter])
        root.show(Backdrop(blurRadius: 16))
        let second = try #require(sampled.filters as? [CAFilter])
        expectNoDifference(second.map(ObjectIdentifier.init), first.map(ObjectIdentifier.init))
    }

    @Test(arguments: [(4, 1), (8, 1), (16, 0.25), (64, 0.125)] as [(Double, Double)]) func aSmallRadiusIsBlurredFromASharpCapture(radius: Double, scale: Double) {
        expectNoDifference(Backdrop(blurRadius: radius).captureScale, scale)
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

    @Test func aSilentLayerIsPutInAgainFiveTimesInARow() {
        var silence = SilenceWatch()
        let restarts = (0..<7).map { _ in silence.needsRestart(after: 0, isVisible: true) }
        expectNoDifference(restarts, [true, true, true, true, true, false, false])
    }

    @Test func aReadingStartsTheCountAgain() {
        var silence = SilenceWatch()
        let restarts = [0, 0, 0, 0, 0, 3, 0].map { readings in silence.needsRestart(after: readings, isVisible: true) }
        expectNoDifference(restarts, [true, true, true, true, true, false, true])
    }

    @Test func aCoveredWindowIsNotSilent() {
        var silence = SilenceWatch()
        let covered = (0..<9).map { _ in silence.needsRestart(after: 0, isVisible: false) }
        let uncovered = silence.needsRestart(after: 0, isVisible: true)
        expectNoDifference(covered, Array(repeating: false, count: 9))
        expectNoDifference(uncovered, true)
    }
}
