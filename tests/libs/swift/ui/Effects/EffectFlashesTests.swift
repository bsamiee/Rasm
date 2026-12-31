internal import CoreGraphics
internal import CustomDump
internal import ImagingLayout
internal import Interface
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectFlashesTests {
    enum Flash: String, CaseIterable, Codable { case lightning, glitch, limited }

    @Test(arguments: Flash.allCases) func anEffectWithoutFlashesAsksForNoFramesAndKeepsItsPlace(_ flash: Flash) {
        let source: any InlineSurfaceEffect =
            switch flash {
            case .lightning: Lightning()
            case .glitch: BlockGlitch()
            case .limited: Lightning().limited(mix: 0.5)
            }
        let effect = EffectChain.buildExpression(source)
        let steady = effect.withoutFlashes
        #expect(effect.drivers.contains(.clock))
        #expect(!steady.drivers.contains(.clock))
        let places = [steady, effect].map { chain in EffectResolution(chain, in: EffectFrame(size: CGSize(width: 100, height: 100))).passes.map(\.id) }
        expectNoDifference(places[0], places[1])
    }

    @Test func lightningStrikesNoMoreThanTheThreeTimesASecondWCAGAllows() {
        let storm = Lightning()
        #expect(storm.flashesPerSecond * Double(storm.strokes) <= 3)
    }

    @Test(arguments: [Float.zero, 3]) func aTapeWithoutFlashesKeepsItsViewAndHoldsItsShutterShut(distance: Float) {
        let given = {
            var view = imaging_display_viewing()
            (view.distance, view.shutter) = (distance, 0.5)
            return view
        }()
        let still = PlayedVideo(view: given).withoutFlashes
        let face = DisplayFace(view: given).withoutFlashes
        let tape = PlayedVideo(view: given, changes: EffectChanges { video, _ in video.view = given }).withoutFlashes
        var moved = tape
        tape.changes?(&moved, at: 1)
        let views = [still.view, face.view, tape.view, moved.view]
        #expect(still.changes == nil)
        expectNoDifference(views.map { view in view?.shutter }, [0, 0, 0, 0])
        #expect(views.allSatisfy { view in distance > 0 ? view?.distance == distance : (view?.distance ?? 0) > 0 })
    }
}
