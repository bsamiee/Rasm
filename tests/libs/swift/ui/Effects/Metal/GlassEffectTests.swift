import Fixtures
import Foundation
@unsafe @preconcurrency import Metal
import Rendering
import ShadingLayout
import SwiftUI
import TestSupport
import Testing
import simd

@testable import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct GlassEffectTests {
    private static func glass(index: Float = 0, spread: Float = 0) -> metal_lens_glass { metal_lens_glass(curve: dielectric_n_bk7.index, index: index, spread: spread) }

    private static func pane(radius: Float = 0, refraction: GlassEffect.Refraction = .dome(glass: Self.glass())) -> GlassEffect.Clear {
        .init(cornerRadii: SIMD4(repeating: radius), tintOpacity: 0, rimOpacity: 0, refraction: refraction, frost: 0, specularStrength: 0, transmission: .clear)
    }

    private static func lens(radius: CGFloat, glass: metal_lens_glass = Self.glass()) -> GlassEffect.Lens {
        .init(cornerRadius: radius, thickness: 10, glass: glass, fresnelStrength: 0, tintOpacity: 0, rimOpacity: 0, transmission: .clear)
    }

    @Test(arguments: [Self.pane(radius: 24, refraction: .dome(bend: 0.18, glass: Self.glass(spread: 4))), Self.lens(radius: 24, glass: Self.glass(index: 1.52, spread: 1.8))] as [any DrawnEffect])
    func refractsInteriorWhilePreservingCornersAndPremultipliedAlpha(_ effect: any DrawnEffect) async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let side = 64
        let source = try device.texture(.rgba8, side, side) { x, y in ((x / 4) + (y / 4)).isMultiple(of: 2) ? SIMD4<UInt8>(110, 30, 20, 128) : SIMD4(40, 140, 220, 255) }
        let destination = try device.output(.rgba8, side, side)

        let ticket = try await ring.submit { graph throws(RenderingError) in
            try effect.encode(EffectTextures(source: source, destination: destination, session: ComputeEffectSession(device: device)), in: EffectFrame(covering: destination), into: &graph)
        }
        try #require(try await ring.awaitCompletion(ticket).error == nil)

        let input = try source.raster(.rgba8).values
        let output = try destination.raster(.rgba8).values
        let corners = [0, side - 1, side * (side - 1), side * side - 1]
        #expect(corners.allSatisfy { output[$0] == input[$0] })
        #expect(output.allSatisfy { pixel in Int(pixel.max()) <= Int(pixel.w) + 1 })
        #expect(zip(input, output).contains { before, after in abs(Int(before.w) - Int(after.w)) > 2 })
    }

    @Test(arguments: [Self.pane(refraction: .dome(glass: Self.glass(index: 1))), Self.lens(radius: 8, glass: Self.glass(index: 1))] as [any DrawnEffect]) func glassAsThinAsAirMovesNothing(
        _ effect: any DrawnEffect
    ) async throws {
        let positions = try await effect.sampledPositions(width: 128, height: 64)
        #expect(try positions.farthest() < 0.5)
    }

    @Test(arguments: [Self.pane(radius: 8), Self.pane(radius: 8, refraction: .rim()), Self.lens(radius: 8)] as [any DrawnEffect]) func mirroredPixelsLookAtMirroredPlaces(
        _ effect: any DrawnEffect
    ) async throws {
        let positions = try await effect.sampledPositions(width: 128, height: 64)
        let (width, height) = (positions.width, positions.height)
        #expect(try positions.farthest() > 1)
        let uneven = positions.values.indices.contains { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: width)
            let here = positions.values[index]
            let across = positions[width - 1 - x, y]
            let down = positions[x, height - 1 - y]
            let sideways = SIMD2<Float>(here.x + across.x - Float(width), here.y - across.y)
            let upright = SIMD2<Float>(here.x - down.x, here.y + down.y - Float(height))
            return max(simd_length(sideways), simd_length(upright)) > 0.5
        }
        #expect(!uneven)
    }

    @Test(arguments: [GlassEffect.Refraction.dome(glass: Self.glass()), .rim()]) func aLongBarNeverShowsItsOtherHalf(_ refraction: GlassEffect.Refraction) async throws {
        let positions = try await Self.pane(refraction: refraction).sampledPositions(width: 512, height: 16)
        let middle = Float(positions.height) / 2
        let crossed = positions.values.indices.contains { index in
            let row = Float(index / positions.width) + 0.5
            let read = positions.values[index].y
            return (row < middle) != (read < middle)
        }
        #expect(!crossed)
    }

    @Test func glassBentAtItsRimLeavesTheMiddleWhereItIs() async throws {
        let depth: CGFloat = 10
        let positions = try await Self.pane(refraction: .rim(pull: 12, depth: depth)).sampledPositions(width: 64, height: 64)
        let extent = SIMD2(Float(positions.width), Float(positions.height))
        func isInside(_ point: SIMD2<Float>) -> Bool { min(point.min(), (extent - point).min()) > Float(depth) + 1 }
        #expect(try positions.farthest(where: isInside) < 0.5)
        #expect(try positions.farthest { !isInside($0) } > 4)
    }

    @Test func aLensMovesNothingOutsideItsOutline() async throws {
        let side = 64
        let radius = Float(side) / 2
        let positions = try await Self.lens(radius: CGFloat(radius)).sampledPositions(width: side, height: side)
        let center = SIMD2<Float>(repeating: radius)
        #expect(try positions.farthest { simd_distance($0, center) > radius + 6 } < 0.05)
        #expect(try abs(positions.farthest { simd_distance($0, center) < radius - 2 } - 1.02) < 0.05)
    }
}

@Suite(.gpu) struct RippleTests {
    private static let size = (width: 128, height: 32)
    private static let wave = WarpEffect.Ripple.Wave(style: .init(highlight: 0), origin: CGPoint(x: size.width / 2, y: size.height / 2))

    @Test func aRippleMovesNothingAheadOfItsFront() async throws {
        let time = 0.1
        let positions = try await WarpEffect.Ripple(waves: [Self.wave]).sampledPositions(width: Self.size.width, height: Self.size.height, time: time)
        let origin = SIMD2(Float(Self.wave.origin.x), Float(Self.wave.origin.y))
        let front = Float(Self.wave.style.speed) * Float(time - Self.wave.startTime)
        #expect(try positions.farthest { simd_distance($0, origin) > front + 1 } < 0.5)
        #expect(try positions.farthest { simd_distance($0, origin) < front - 1 } > 1)
    }

    @Test(arguments: [true, false]) func aRippleDentsTheEdgeWhenItMovesTheOutline(_ movesOutline: Bool) async throws {
        let positions = try await WarpEffect.Ripple(waves: [Self.wave], movesOutline: movesOutline).sampledPositions(width: Self.size.width, height: Self.size.height, time: 0.15)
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
            try encode(
                EffectTextures(source: source, destination: destination, session: ComputeEffectSession(device: device)), in: EffectFrame(covering: destination, context: EffectContext(time: time)),
                into: &graph)
        }
        try #require(try await ring.awaitCompletion(ticket).error == nil)
        let extent = SIMD2(Float(width), Float(height))
        let positions = try destination.raster(.rgba16).map { texel in SIMD2<Float>(texel.lowHalf) * extent }
        try #require(positions.values.allSatisfy { $0.x.isFinite && $0.y.isFinite })
        return positions
    }
}

extension Raster<SIMD2<Float>> {
    fileprivate func farthest(where isRead: @escaping (SIMD2<Float>) -> Bool = { _ in true }) throws -> Float {
        let distances = values.indices.lazy.compactMap { index -> Float? in
            let (y, x) = index.quotientAndRemainder(dividingBy: width)
            let here = SIMD2(Float(x) + 0.5, Float(y) + 0.5)
            return isRead(here) ? simd_distance(values[index], here) : nil
        }
        return try #require(distances.max())
    }
}
