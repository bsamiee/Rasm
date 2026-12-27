import Fixtures
import Foundation
@unsafe @preconcurrency import Metal
import Rendering
import ShadingLayout
import SwiftUI
import TestSupport
import Testing

@testable import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct GlassEffectTests {
    private static let clear = GlassEffect.Transmission(transmittance: SIMD3(repeating: 1), recessOpacity: 0)

    private static func glass(index: Float = 0, spread: Float = 0) -> metal_lens_glass { metal_lens_glass(curve: dielectric_n_bk7.index, index: index, spread: spread) }

    private static func pane(radius: Float = 0, refraction: GlassEffect.Refraction = .dome(glass: Self.glass())) -> GlassEffect.Clear {
        .init(cornerRadii: SIMD4(repeating: radius), tintOpacity: 0, rimOpacity: 0, refraction: refraction, frost: 0, specularStrength: 0, transmission: Self.clear)
    }

    private static func lens(radius: CGFloat, glass: metal_lens_glass = Self.glass()) -> GlassEffect.Lens {
        .init(cornerRadius: radius, thickness: 10, glass: glass, fresnelStrength: 0, tintOpacity: 0, rimOpacity: 0, transmission: Self.clear)
    }

    @Test(arguments: [Self.pane(radius: 24, refraction: .dome(bend: 0.18, glass: Self.glass(spread: 4))), Self.lens(radius: 24, glass: Self.glass(index: 1.52, spread: 1.8))] as [any DrawnEffect])
    func refractsInteriorWhilePreservingCornersAndPremultipliedAlpha(_ effect: any DrawnEffect) async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let side = 64
        let source = try device.texture(.rgba8, side, side) { x, y in ((x / 4) + (y / 4)).isMultiple(of: 2) ? SIMD4<UInt8>(110, 30, 20, 128) : SIMD4(40, 140, 220, 255) }
        let destination = try device.output(.rgba8, side, side)

        let ticket = try await ring.submit { graph throws(RenderingError) in
            try effect.encode(source: source, destination: destination, context: .idle, budget: .full, session: ComputeEffectSession(device: device), into: &graph)
        }
        #expect(try await ring.awaitCompletion(ticket).error == nil)

        let input = try source.raster(.rgba8).values
        let output = try destination.raster(.rgba8).values
        let corners = [0, side - 1, side * (side - 1), side * side - 1]
        #expect(corners.allSatisfy { output[$0] == input[$0] })
        let invalidAlpha = output.indices.filter { index in Int(max(output[index].x, output[index].y, output[index].z)) > Int(output[index].w) + 1 }
        #expect(invalidAlpha.isEmpty)
        #expect(zip(input, output).contains { before, after in abs(Int(before.w) - Int(after.w)) > 2 })
    }

    @Test(arguments: [Self.pane(refraction: .dome(glass: Self.glass(index: 1))), Self.lens(radius: 8, glass: Self.glass(index: 1))] as [any DrawnEffect]) func glassAsThinAsAirMovesNothing(
        _ effect: any DrawnEffect
    ) async throws {
        let positions = try await effect.sampledPositions(width: 128, height: 64)
        #expect(positions.farthest { _, _ in true } < 0.5)
    }

    @Test(arguments: [Self.pane(radius: 8), Self.pane(radius: 8, refraction: .rim()), Self.lens(radius: 8)] as [any DrawnEffect]) func mirroredPixelsLookAtMirroredPlaces(
        _ effect: any DrawnEffect
    ) async throws {
        let positions = try await effect.sampledPositions(width: 128, height: 64)
        let (width, height) = (positions.width, positions.height)
        #expect(positions.farthest { _, _ in true } > 1)
        let uneven = positions.values.indices.filter { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: width)
            let here = positions.values[index]
            let across = positions[width - 1 - x, y]
            let down = positions[x, height - 1 - y]
            let sideways = SIMD2<Float>(here.x + across.x - Float(width), here.y - across.y)
            let upright = SIMD2<Float>(here.x - down.x, here.y + down.y - Float(height))
            return max(hypot(sideways.x, sideways.y), hypot(upright.x, upright.y)) > 0.5
        }
        #expect(uneven.isEmpty)
    }

    @Test(arguments: [GlassEffect.Refraction.dome(glass: Self.glass()), .rim()]) func aLongBarNeverShowsItsOtherHalf(_ refraction: GlassEffect.Refraction) async throws {
        let positions = try await Self.pane(refraction: refraction).sampledPositions(width: 512, height: 16)
        let middle: Float = 8
        let crossed = positions.values.indices.filter { index in
            let row = Float(index / positions.width) + 0.5
            let read = positions.values[index].y
            return (row < middle) != (read < middle)
        }
        #expect(crossed.isEmpty)
    }

    @Test func glassBentAtItsRimLeavesTheMiddleWhereItIs() async throws {
        let positions = try await Self.pane(refraction: .rim(pull: 12, depth: 10)).sampledPositions(width: 64, height: 64)
        let isInside: (Int, Int) -> Bool = { x, y in 11..<53 ~= x && 11..<53 ~= y }
        #expect(positions.farthest(where: isInside) < 0.5)
        #expect(positions.farthest { x, y in !isInside(x, y) } > 4)
    }

    @Test func aLensMovesNothingOutsideItsOutline() async throws {
        let positions = try await Self.lens(radius: 32).sampledPositions(width: 64, height: 64)
        let radius: (Int, Int) -> Float = { x, y in hypot(Float(x) + 0.5 - 32, Float(y) + 0.5 - 32) }
        #expect(positions.farthest { x, y in radius(x, y) > 38 } < 0.05)
        #expect(abs(positions.farthest { x, y in radius(x, y) < 30 } - 1.02) < 0.05)
    }
}

@Suite(.gpu) struct RippleTests {
    private static let wave = WarpEffect.Ripple.Wave(style: .init(highlight: 0), origin: CGPoint(x: 64, y: 16))

    @Test func aRippleMovesNothingAheadOfItsFront() async throws {
        let positions = try await WarpEffect.Ripple(waves: [Self.wave]).sampledPositions(width: 128, height: 32, time: 0.1)
        let radius: (Int, Int) -> Float = { x, y in hypot(Float(x) + 0.5 - 64, Float(y) + 0.5 - 16) }
        #expect(positions.farthest { x, y in radius(x, y) > 25 } < 0.5)
        #expect(positions.farthest { x, y in radius(x, y) < 23 } > 1)
    }

    @Test(arguments: [true, false]) func aRippleDentsTheEdgeWhenItMovesTheOutline(_ movesOutline: Bool) async throws {
        let positions = try await WarpEffect.Ripple(waves: [Self.wave], movesOutline: movesOutline).sampledPositions(width: 128, height: 32, time: 0.15)
        #expect((0..<positions.width).contains { x in positions[x, 0] == .zero } == movesOutline)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ComputeEffect {
    fileprivate func sampledPositions(width: Int, height: Int, time: Double = 0) async throws -> Raster<SIMD2<Float>> {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let source = try device.texture(.rgba16, width, height) { x, y in SIMD4<Float16>((Float16(x) + 0.5) / Float16(width), (Float16(y) + 0.5) / Float16(height), 0, 1) }
        let destination = try device.output(.rgba16, width, height)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try encode(source: source, destination: destination, context: EffectContext(time: time), budget: .full, session: ComputeEffectSession(device: device), into: &graph)
        }
        #expect(try await ring.awaitCompletion(ticket).error == nil)
        let extent = SIMD2(Float(width), Float(height))
        return try destination.raster(.rgba16).map { texel in SIMD2(Float(texel.x), Float(texel.y)) * extent }
    }
}

extension Raster<SIMD2<Float>> {
    fileprivate func farthest(where isRead: (_ x: Int, _ y: Int) -> Bool) -> Float {
        let moves: [Float] = values.indices.map { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: width)
            let here = SIMD2(Float(x) + 0.5, Float(y) + 0.5)
            let move = values[index] - here
            return isRead(x, y) ? hypot(move.x, move.y) : 0
        }
        return moves.max() ?? 0
    }
}
