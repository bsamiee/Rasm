internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceLumaSensorTests {
    @Test func theLuminanceOfAnImageIsReadInLinearLightWhereItCovers() async throws {
        let picture = try CGImage.drawn(width: 4, height: 3) { context in
            context.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 3))
        }
        let measured = try #require(try await SurfaceLumaSensor.measureLuminance(of: picture))
        let clear = try await SurfaceLumaSensor.measureLuminance(of: .drawn(width: 2, height: 2))
        #expect(abs(measured - pow((0.5 + 0.055) / 1.055, 2.4)) < 0.005)
        expectNoDifference(clear, nil)
    }

    @Test func aSurfaceChangesItsPolarityOnlyPastTheFarSideOfItsBand() {
        var hysteresis = LumaHysteresis(initial: .dark)
        let readings = [0.55, 0.60, 0.45, 0.40, .nan].map { luminance in hysteresis.update(luminance: luminance) }
        #expect(readings == [.dark, .light, .light, .dark, .dark])
    }
}
