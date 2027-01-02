internal import CoreGraphics
internal import Effects
internal import Interface
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct RadialMenuLayerTests {
    @Test func theCanvasIncludesUnopenedSubmenusAndScalesThePointer() {
        let style = RadialMenuStyle(metrics: .init(slotRadius: 40))
        let tracking = RadialMenuSession<Int>.Tracking([RadialItem(1, children: [RadialItem(2)])], style: style)
        let size = style.sectors.canvasSize(for: tracking, pixelLength: 0.5, overscan: 2) { _ in [] }
        #expect(size == CGSize(width: 206, height: 206))
    }

    @Test(arguments: [(-1, 0, 0), (0.5, 0.5, 0.25), (2, 1, 1)] as [(Float, Float, Float)]) func ambientLightCanExceedTheStrokeShade(ambient: Float, shade: Float, intensity: Float) throws {
        let lighting = OverlayLighting(ambient: ambient)
        let glass = try #require(lighting.glass(thickness: 3, strength: 0.5))
        #expect(lighting.shade(or: 0.3) == shade)
        #expect(glass.lighting?.room.intensity == intensity)
        #expect(glass.profile.rise == glass.backing.thickness)
        #expect(lighting.glass(thickness: 0, strength: 1) == nil)
    }
}
