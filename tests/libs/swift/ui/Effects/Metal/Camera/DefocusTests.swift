internal import CoreGraphics
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct DefocusTests {
    private static let size = CGSize(width: 96, height: 64)
    private static let context = EffectContext(pixelLength: 1, destination: .sRGB)

    private static func focused(at meters: Float) -> Defocus {
        Defocus(.depth(Following(.ramp(from: .zero, to: SIMD3(1, 0, 0)), at: [.init(0, 1), .init(0.4, 1), .init(0.6, 9), .init(1, 9)], blend: .linear, lane: .y))).with { defocus in
            defocus.look.lens.focus = Lens_focus(focal_length: 0.05, f_number: 1.4, sensor_height: 0.024, distance: meters, tilt: .zero, curvature: 0)
            (defocus.look.limit, defocus.look.strength) = (0.2, SIMD2(repeating: 4))
        }
    }

    private static func contrast(of picture: Raster<SIMD4<UInt8>>, in columns: Range<Int>) -> Double {
        let levels = columns.map { x in Double(picture[x, picture.height / 2].x) / 255 }
        return (levels.max() ?? 0) - (levels.min() ?? 0)
    }

    @MainActor private static func viewed(_ effect: Defocus?) throws -> Raster<SIMD4<UInt8>> {
        let pass = effect?.inlinePass(in: EffectFrame(size: size, context: context))
        let stripes = HStack(spacing: 0) { ForEach(0..<24, id: \.self) { index in index.isMultiple(of: 2) ? Color.white : Color.black } }
        let card = stripes.visualEffect { content, _ in content.applying(pass ?? .disabled, isEnabled: pass != nil) }
        return try Offscreen(scale: 1).raster(of: card, size: size)
    }

    private static func textured(_ effect: Defocus, over card: Raster<SIMD4<UInt8>>) async throws -> Raster<SIMD4<UInt8>> {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let source = try device.texture(.rgba8, card.width, card.height) { x, y in card[x, y] }
        let output = try device.output(.rgba8, card.width, card.height)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try effect.encode(EffectTextures(source: source, destination: output, session: ComputeEffectSession(device: device)), in: EffectFrame(covering: output, context: context), into: &graph)
        }
        _ = try await ticket.completion()
        return try output.raster(.rgba8)
    }

    @Test(.gpu, arguments: [(Float(1), 8..<32, 64..<88), (9, 64..<88, 8..<32)]) func aLensKeepsWhatLiesAtItsDistanceAndBlursTheRest(meters: Float, sharp: Range<Int>, soft: Range<Int>) async throws {
        let card = try await Self.viewed(nil)
        let pictures = try await [Self.viewed(Self.focused(at: meters)), Self.textured(Self.focused(at: meters), over: card)]
        #expect(pictures.map { picture in Self.contrast(of: picture, in: sharp) > 0.9 } == [true, true])
        #expect(pictures.map { picture in Self.contrast(of: picture, in: soft) < 0.4 } == [true, true])
    }
}
