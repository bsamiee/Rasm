internal import EffectsLayout
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import ShadingLayout
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct LayerBodyTests {
    private static let dark = LayerLighting(lamps: [], room: LayerRoom(intensity: 0))
    private static let lens = LayerProfile(rise: 10, width: .share(0.125), cornerShare: 1)

    private static func glass(index: Float = 1.5, dispersion: Float = 0) -> LayerMaterial {
        var material = LayerMaterial.glass(dispersion: dispersion)
        material.surface.ior = index
        return material
    }

    private static func pane(
        corners: EffectLength = 0, profile: LayerProfile = LayerProfile(dome: .share(0.24)), backing: LayerBacking = LayerBacking(), material: LayerMaterial = Self.glass()
    ) -> LayerBody { LayerBody(outline: .rounded(.even(corners)), surface: LayerSurface(profile: profile, material: material, backing: backing, lighting: Self.dark)) }

    @Test(arguments: [
        Self.pane(corners: 24, material: Self.glass(dispersion: 4)), Self.pane(corners: 24, profile: Self.lens, backing: LayerBacking(thickness: 10), material: Self.glass(dispersion: 1.8))
    ]) func refractsInteriorWhilePreservingCornersAndPremultipliedAlpha(_ body: LayerBody) async throws {
        let (side, radius) = (64, 24.0)
        let source = try GPU.current.device.texture(.rgba8, side, side) { x, y in ((x / 4) + (y / 4)).isMultiple(of: 2) ? SIMD4<UInt8>(110, 30, 20, 128) : SIMD4(40, 140, 220, 255) }
        let input = try source.raster(.rgba8).values
        let output = try await body.drawn(over: source, as: .rgba8).values
        let beyond = input.indices.filter { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: side)
            let into = [x, y].map { place in max(radius - min(Double(place) + 0.5, Double(side - place) - 0.5), 0) }
            return hypot(into[0], into[1]) > radius + 4
        }
        #expect(beyond.count > 4)
        #expect(beyond.allSatisfy { index in output[index] == input[index] })
        #expect(output.allSatisfy { pixel in Int(pixel.max()) <= Int(pixel.w) + 1 })
        #expect(zip(input, output).contains { before, after in abs(Int(before.w) - Int(after.w)) > 2 })
    }

    @Test(arguments: [Self.pane(material: Self.glass(index: 1)), Self.pane(corners: 8, profile: Self.lens, material: Self.glass(index: 1))]) func glassAsThinAsAirMovesNothing(
        _ body: LayerBody
    ) async throws {
        let positions = try await body.sampledPositions(width: 128, height: 64)
        #expect(try positions.farthest() < 0.5)
    }

    @Test(arguments: [
        Self.pane(corners: 8), Self.pane(corners: 8, profile: Self.lens, backing: LayerBacking(thickness: 10)),
        Self.pane(corners: 8, profile: LayerProfile(rise: 10, width: 20), backing: LayerBacking(thickness: 10, distance: 12))
    ]) func mirroredPixelsLookAtMirroredPlaces(_ body: LayerBody) async throws {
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
        let profile = LayerProfile(rise: .points(rise), width: .points(width), section: .chamfer)
        let positions = try await Self.pane(profile: profile, backing: LayerBacking(thickness: .points(thickness))).sampledPositions(width: 64, height: 64)
        let inward = 8.5
        let lean = atan(rise / width)
        let bent = lean - asin(sin(lean) / 1.5)
        let expected = inward + (thickness - rise + rise * inward / width) * tan(bent)
        #expect(abs(Double(positions[8, 32].x) - expected) < 0.05)
        #expect(abs(Double(positions[55, 32].x) - (64 - expected)) < 0.05)
    }
}
