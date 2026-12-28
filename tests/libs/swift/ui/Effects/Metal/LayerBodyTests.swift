import EffectsLayout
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

@Suite(.gpu) struct LayerBodyTests {
    private static let dark = LayerLighting(lamps: [], room: LayerRoom(intensity: 0))

    private static func glass(index: Float = 1.5, dispersion: Float = 0) -> LayerMaterial {
        var material = LayerMaterial.glass(dispersion: dispersion)
        material.surface.ior = index
        return material
    }

    private static func pane(corners: EffectLength = 0, profile: LayerProfile = LayerProfile(dome: .share(0.24)), backing: LayerBacking = LayerBacking(), material: LayerMaterial = Self.glass()) -> LayerBody {
        LayerBody(outline: .rounded(.even(corners)), surface: LayerSurface(profile: profile, material: material, backing: backing, lighting: Self.dark))
    }

    private static let lens = LayerProfile(rise: 10, width: .share(0.125), cornerShare: 1)

    @Test(
        arguments: [
            Self.pane(corners: 24, material: Self.glass(dispersion: 4)), Self.pane(corners: 24, profile: Self.lens, backing: LayerBacking(thickness: 10), material: Self.glass(dispersion: 1.8))
        ]) func refractsInteriorWhilePreservingCornersAndPremultipliedAlpha(_ body: LayerBody) async throws
    {
        let side = 64
        let source = try GPU.current.device.texture(.rgba8, side, side) { x, y in ((x / 4) + (y / 4)).isMultiple(of: 2) ? SIMD4<UInt8>(110, 30, 20, 128) : SIMD4(40, 140, 220, 255) }
        let input = try source.raster(.rgba8).values
        let output = try await body.drawn(over: source, as: .rgba8).values
        let corners = [0, side - 1, side * (side - 1), side * side - 1]
        #expect(corners.allSatisfy { output[$0] == input[$0] })
        #expect(output.allSatisfy { pixel in Int(pixel.max()) <= Int(pixel.w) + 1 })
        #expect(zip(input, output).contains { before, after in abs(Int(before.w) - Int(after.w)) > 2 })
    }

    @Test(arguments: [Self.pane(material: Self.glass(index: 1)), Self.pane(corners: 8, profile: Self.lens, material: Self.glass(index: 1))]) func glassAsThinAsAirMovesNothing(_ body: LayerBody) async throws {
        let positions = try await body.sampledPositions(width: 128, height: 64)
        #expect(try positions.farthest() < 0.5)
    }

    @Test(
        arguments: [
            Self.pane(corners: 8), Self.pane(corners: 8, profile: Self.lens, backing: LayerBacking(thickness: 10)),
            Self.pane(corners: 8, profile: LayerProfile(rise: 10, width: 20), backing: LayerBacking(thickness: 10, distance: 12))
        ]) func mirroredPixelsLookAtMirroredPlaces(_ body: LayerBody) async throws
    {
        let positions = try await body.sampledPositions(width: 128, height: 64)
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

    @Test(arguments: [Self.pane(), Self.pane(profile: LayerProfile(rise: 8, width: 20), backing: LayerBacking(thickness: 8))]) func aLongBarNeverShowsItsOtherHalf(_ body: LayerBody) async throws {
        let positions = try await body.sampledPositions(width: 512, height: 16)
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
        let body = Self.pane(profile: LayerProfile(rise: 10, width: .points(depth)), backing: LayerBacking(thickness: 10, distance: 12))
        let positions = try await body.sampledPositions(width: 64, height: 64)
        let extent = SIMD2(Float(positions.width), Float(positions.height))
        func isInside(_ point: SIMD2<Float>) -> Bool { min(point.min(), (extent - point).min()) > Float(depth) + 1 }
        #expect(try positions.farthest(where: isInside) < 0.5)
        #expect(try positions.farthest { !isInside($0) } > 4)
    }

    @Test func aChamferShiftsTheViewByTheLawOfRefraction() async throws {
        let (thickness, rise, width) = (10.0, 4.0, 16.0)
        let profile = LayerProfile(rise: .points(rise), width: .points(width), section: effect_layer_section_chamfer)
        let positions = try await Self.pane(profile: profile, backing: LayerBacking(thickness: .points(thickness))).sampledPositions(width: 64, height: 64)
        let inward = 8.5
        let lean = atan(rise / width)
        let bent = lean - asin(sin(lean) / 1.5)
        let expected = inward + (thickness - rise + rise * inward / width) * tan(bent)
        #expect(abs(Double(positions[8, 32].x) - expected) < 0.05)
        #expect(abs(Double(positions[55, 32].x) - (64 - expected)) < 0.05)
    }

    @Test func aHairlineThrowsAsMuchShadowAsItHoldsBackLight() async throws {
        let (side, radius): (Int, Float) = (64, 12)
        let source = try GPU.current.device.texture(.rgba16, side, side) { x, _ in SIMD4<Float16>(0, 0, 0, x == side / 2 ? 1 : 0) }
        let shadowed = try await LayerBody.styles(.shadow(.black, radius: CGFloat(radius), offset: .zero, opacity: 1)).drawn(over: source, as: .rgba16)
        let beside = (20..<44).flatMap { y in [side / 2 - 1, side / 2 + 1].map { x in Float(shadowed[x, y].w) } }
        let deviation = radius / effect_layer_style_deviations
        let expected = exp(-0.5 / (deviation * deviation)) / (deviation * (2 * Float.pi).squareRoot())
        #expect(abs(beside.reduce(0, +) / Float(beside.count) - expected) < 0.01)
    }

    @Test func aPictureOnABodyLeavesTheMaterialWhereItIsClear() async throws {
        let source = try GPU.current.device.texture(.rgba16, 32, 32) { x, _ in x < 16 ? SIMD4<Float16>(1, 0, 0, 1) : SIMD4<Float16>.zero }
        let surface = LayerSurface(material: .opaque(.stated(Color(.sRGBLinear, red: 0, green: 0, blue: 1)), roughness: 1), content: .color, lighting: LayerLighting())
        let drawn = try await LayerBody(outline: .bounds, surface: surface).drawn(over: source, as: .rgba16)
        let (painted, bare) = (drawn[6, 16], drawn[26, 16])
        #expect(painted.x > 4 * painted.z)
        #expect(bare.z > 4 * bare.x)
        #expect(bare.w > 0.99)
    }
}

@Suite(.gpu) struct RippleTests {
    private static let size = (width: 128, height: 32)
    private static let wave = Ripple.Wave(style: .init(highlight: 0), origin: CGPoint(x: size.width / 2, y: size.height / 2))

    @Test func aRippleMovesNothingAheadOfItsFront() async throws {
        let time = 0.1
        let positions = try await Ripple(waves: [Self.wave]).sampledPositions(width: Self.size.width, height: Self.size.height, time: time)
        let origin = SIMD2(Float(Self.wave.origin.x), Float(Self.wave.origin.y))
        let front = Float(Self.wave.style.speed) * Float(time - Self.wave.startTime)
        #expect(try positions.farthest { simd_distance($0, origin) > front + 1 } < 0.5)
        #expect(try positions.farthest { simd_distance($0, origin) < front - 1 } > 1)
    }

    @Test(arguments: [true, false]) func aRippleDentsTheEdgeWhenItMovesTheOutline(_ movesOutline: Bool) async throws {
        let positions = try await Ripple(waves: [Self.wave], movesOutline: movesOutline).sampledPositions(width: Self.size.width, height: Self.size.height, time: 0.15)
        #expect((0..<positions.width).contains { x in positions[x, 0] == .zero } == movesOutline)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ComputeEffect {
    fileprivate func drawn<Texel: BitwiseCopyable & Sendable>(over source: any MTLTexture, as texels: Texels<Texel>, time: Double = 0) async throws -> Raster<Texel> {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let destination = try device.output(texels, source.width, source.height)
        let context = EffectContext(time: time, destination: .extendedLinearSRGB)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try encode(EffectTextures(source: source, destination: destination, session: ComputeEffectSession(device: device)), in: EffectFrame(covering: destination, context: context), into: &graph)
        }
        try #require(try await ring.awaitCompletion(ticket).error == nil)
        return try destination.raster(texels)
    }

    fileprivate func sampledPositions(width: Int, height: Int, time: Double = 0) async throws -> Raster<SIMD2<Float>> {
        let source = try GPU.current.device.texture(.rgba16, width, height) { x, y in SIMD4<Float16>((Float16(x) + 0.5) / Float16(width), (Float16(y) + 0.5) / Float16(height), 1, 1) }
        let extent = SIMD2(Float(width), Float(height))
        let positions = try await drawn(over: source, as: .rgba16, time: time).map { texel in texel.z > 0 ? SIMD2<Float>(texel.lowHalf) / Float(texel.z) * extent : .zero }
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
