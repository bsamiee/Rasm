internal import AsyncAlgorithms
internal import Color
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Effects
internal import Foundation
internal import Metal
internal import OverlayLayout
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.metal4, .serialized) @MainActor struct HUDRenderingTests {
    private static let viewport = HUDOverlayViewport(size: CGSize(width: 64, height: 64), pixelScale: 1)

    private let device: any MTLDevice
    private let ring: FrameRing

    init() throws {
        device = try MetalDevice.current
        ring = try FrameRing(device: device, depth: .double)
    }

    private func render(_ passes: HUDPass..., viewport: HUDOverlayViewport = viewport, format: MTLPixelFormat = .rgba8Unorm) async throws -> any MTLTexture {
        try await Set(passes.map(\.shader)).async.reduce(()) { @Sendable [device] _, shader in
            _ = try await HUDPipelineRegistry.shared.entry(for: shader, pixelFormat: format, device: device).completed()
        }
        let target = try device.makeTexture(width: 64, height: 64, pixelFormat: format, usage: .renderTarget)
        let submission = try await ring.submit { graph throws(RenderingError) in try graph.hudPass(passes, viewport: viewport, target: target) }
        _ = try await ring.awaitCompletion(submission)
        return target
    }

    // --- [PROXIES]

    @Test(arguments: WindowProxyMode.allCases) func aProxyStartsAsItsWindowAndLeavesNothing(mode: WindowProxyMode) async throws {
        let texture = try device.makeTexture(width: 16, height: 8, usage: .shaderRead) { x, y in (4..<12).contains(x) ? SIMD4<UInt8>(255, UInt8(32 * y), 64, 255) : SIMD4<UInt8>(0, 0, 255, 255) }
        func proxy(_ progress: Float) -> HUDPass {
            let instance = WindowProxyInstanceInput(
                bounds: CGRect(x: 8, y: 8, width: 48, height: 48), targetBounds: CGRect(x: 24, y: 56, width: 16, height: 8), progress: progress, uvBounds: CGRect(x: 0.25, y: 0, width: 0.5, height: 1),
                flags: [.selected])
            return .windowProxies(WindowProxyPassInput(mode: mode, instances: [instance]), texture: texture)
        }
        let start = try await render(proxy(0))
        let center = try start.texel(32, 32)
        let edge = try start.texel(9, 32)
        let end = try await render(proxy(1))
        #expect(center.x >= 245 && center.w >= 250)
        #expect(edge.x >= 245 && edge.z < 180)
        #expect(abs(Int(center.y) - 115) <= 3)
        expectNoDifference(try end.texels().filter { $0 != .zero }, [])
    }

    @Test func aBurnGlowsInItsOwnColorAlone() async throws {
        let texture = try device.makeTexture(width: 8, height: 8, usage: .shaderRead) { _, _ in SIMD4<UInt8>(0, 0, 0, 255) }
        var style = WindowProxyStyle.standard
        style.burnColor = SIMD4(0, 1, 0, 1)
        style.hdrBoost = 0
        let instance = WindowProxyInstanceInput(bounds: CGRect(x: 8, y: 8, width: 48, height: 48), targetBounds: .zero, progress: 0.5)
        let image = try await render(.windowProxies(WindowProxyPassInput(style: style, mode: .burn, instances: [instance]), texture: texture))
        let pixels = try image.texels()
        #expect(pixels.contains { $0.y > 20 && $0.w > 20 })
        expectNoDifference(pixels.filter { $0.x > $0.y }, [])
    }

    @Test(arguments: [
        (EdgeDirection.bottom, SIMD2(30, 58), SIMD3<UInt8>(0, 0, 255)), (.top, SIMD2(30, 6), SIMD3(255, 0, 0)), (.left, SIMD2(6, 30), SIMD3(255, 0, 0)), (.right, SIMD2(58, 30), SIMD3(0, 255, 0))
    ]) func aGenieKeepsTheQuarterNearestItsTargetAndWaitsForItsTiming(edge: EdgeDirection, sample: SIMD2<Int>, expected: SIMD3<UInt8>) async throws {
        let texture = try device.makeTexture(width: 64, height: 64, usage: .shaderRead) { x, y -> SIMD4<UInt8> in
            switch (x < 32, y < 32) {
            case (true, true): SIMD4(255, 0, 0, 255)
            case (false, true): SIMD4(0, 255, 0, 255)
            case (true, false): SIMD4(0, 0, 255, 255)
            case (false, false): SIMD4(255, 255, 255, 255)
            }
        }
        let center = sample &+ (edge == .bottom || edge == .top ? SIMD2(2, 0) : SIMD2(0, 2))
        let instance = WindowProxyInstanceInput(
            bounds: CGRect(x: 16, y: 16, width: 32, height: 32), targetBounds: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8), progress: 0.45, cornerRadii: .uniform(2), edge: edge,
            flags: [])
        let actual = try await render(.windowProxies(WindowProxyPassInput(mode: .genie, instances: [instance], flags: []), texture: texture)).texel(sample.x, sample.y)
        #expect(actual.w >= 240)
        expected.indices.forEach { channel in #expect(abs(Int(actual[channel]) - Int(expected[channel])) <= 75) }
        var style = WindowProxyStyle.standard
        style.genieTiming = .init(near: 0.7...0.9, far: 0.9...1)
        style.shadowColor = .zero
        let delayed = try await render(.windowProxies(WindowProxyPassInput(style: style, mode: .genie, instances: [instance], flags: []), texture: texture))
        #expect(try delayed.texel(sample.x, sample.y) == .zero)
    }

    // --- [MENUS]

    @Test(arguments: [SIMD2<Float>(0, -1), SIMD2(1, 0), SIMD2(0, 1), SIMD2(-1, 0)]) func radialSelectionOnlyHighlightsTheChosenSector(axis: SIMD2<Float>) async throws {
        let center = SIMD2<Float>(32, 32)
        var uniforms = RadialMenuUniforms(
            frame: Self.viewport.frame(flags: .hasSelection, ambient: 0.5, reflectance: 0), primaryColor: SIMD4(0, 1, 0, 1), secondaryColor: SIMD4(0, 0, 1, 1), borderColor: .zero, glowColor: .zero,
            center: center, pointer: center + axis * 18, sectorAxis: axis, sectorCosine: cos(Float.pi / 8), commitRadius: 6, time: 0, progress: 1, innerRadius: 10, outerRadius: 26, cornerRadius: 26,
            borderWidth: 0, deadzoneRadius: 6, ringOrigin: 10, ringStepWidth: 0, rimIntensity: 0, entryScale: 1, ringIndex: 0, maxVisitedRing: 0, segmentCount: 32, rippleAmplitude: 0,
            rippleWidth: 0.35, tickStrength: 0.35, stepStrength: 0.25, pointerStrength: 0.5, pointerRadius: 0)
        func ring() async throws -> [SIMD2<Float>: SIMD4<UInt8>] {
            let image = try await render(.radialMenu(uniforms))
            expectNoDifference(try image.texel(32, 32).w, 0)
            return try Dictionary(
                uniqueKeysWithValues: [SIMD2<Float>(1, 0), SIMD2(0, 1), SIMD2(-1, 0), SIMD2(0, -1)].map { side in
                    let point = center + side * 18
                    return (side, try image.texel(Int(point.x), Int(point.y)))
                })
        }
        let diagonal = try await ring()
        expectNoDifference(diagonal[axis]?.snapped(to: SIMD4(0, 255, 0, 255), within: 3), SIMD4(0, 255, 0, 255))
        let unselected = diagonal.filter { $0.key != axis }
        #expect(unselected.values.allSatisfy { $0.x <= 3 && $0.w >= 245 && abs(Int($0.y) + Int($0.z) - 255) <= 3 && $0.z > 3 })
        let (lit, shaded) = (unselected.filter { $0.key.sum() > 0 }.values.map(\.y), unselected.filter { $0.key.sum() < 0 }.values.map(\.y))
        #expect(lit.allSatisfy { bright in shaded.allSatisfy { bright > $0 } })

        uniforms.frame = Self.viewport.frame(flags: .hasSelection, lighting: OverlayLighting(angleDegrees: 0), ambient: 0.5, reflectance: 0)
        let level = try await ring().filter { $0.key.x == 0 && $0.key != axis }.values.map(\.y)
        #expect(level.allSatisfy { abs(Int($0) - 128) <= 8 })
    }

    @Test func radialStepHighlightsOnlyTheActiveRing() async throws {
        let uniforms = RadialMenuUniforms(
            frame: Self.viewport.frame(flags: .hasSelection, ambient: 0.5, reflectance: 0), primaryColor: SIMD4(0, 0, 1, 1), secondaryColor: SIMD4(0, 0, 1, 1), borderColor: .zero,
            glowColor: SIMD4(0, 1, 0, 1), center: SIMD2(32, 32), pointer: SIMD2(32, 12), sectorAxis: SIMD2(0, -1), sectorCosine: 0.96, commitRadius: 5, time: 0, progress: 1, innerRadius: 10,
            outerRadius: 28, cornerRadius: 28, borderWidth: 0, deadzoneRadius: 5, ringOrigin: 6, ringStepWidth: 8, rimIntensity: 0, entryScale: 1, ringIndex: 1, maxVisitedRing: 2, segmentCount: 32,
            rippleAmplitude: 0, rippleWidth: 0.35, tickStrength: 0.35, stepStrength: 0.25, pointerStrength: 0.5, pointerRadius: 0)
        let image = try await render(.radialMenu(uniforms))
        #expect(try image.texel(32, 16).y > image.texel(32, 19).y)
    }

    // --- [BORDERS]

    private func bordered(
        _ style: FocusBorderStyle, glowRadius: Float = 0, alignment: ShaderBorderAlignment = .center, time: Float = 0, flags: OverlayFlags = [],
        _ edit: (inout FocusBorderConfiguration) -> Void = { _ in }
    ) async throws -> any MTLTexture {
        let instance = FocusBorderInstance(
            bounds: SIMD4(12, 12, 40, 40), cornerRadii: SIMD4(repeating: 4), primaryColor: SIMD4(1, 0, 0, 1), secondaryColor: SIMD4(0, 0, 1, 1), glowColor: SIMD4(0, 1, 0, 1), thickness: 2,
            glowRadius: glowRadius, progress: 1, animationSpeed: 1, railOffset: 0, railSpan: 0, alignment: alignment, flags: [])
        var configuration = FocusBorderConfiguration(style: style)
        configuration.hdrBoost = 0
        edit(&configuration)
        let image = try await render(.focusBorders(FocusBorderPassInput(instances: [instance], time: time, configuration: configuration, flags: flags, ramp: configuration.rampSamples)))
        expectNoDifference(try image.texel(32, 32), .zero)
        return image
    }

    @Test func aSolidBorderKeepsToItsStrokeAndAGlowReachesPastIt() async throws {
        let solid = try await bordered(.solid)
        let stroke = SIMD4<UInt8>(255, 0, 0, 255)
        expectNoDifference(try [solid.texel(32, 12), solid.texel(12, 32)].map { $0.snapped(to: stroke, within: 10) }, [stroke, stroke])
        expectNoDifference(try solid.texel(32, 8), .zero)
        let halo = try await bordered(.glow, glowRadius: 3).texel(32, 8)
        #expect(halo.y > 0 && halo.w > 0)
    }

    @Test func aRampTurnsWithTimeUnlessMotionIsReduced() async throws {
        func top(at time: Float, _ flags: OverlayFlags = []) async throws -> SIMD4<UInt8> {
            let image = try await bordered(.rotatingGradient, alignment: .outside, time: time, flags: flags) { configuration in
                (configuration.cyclesPerSecond, configuration.phaseInTurns) = (2, 0.25)
                configuration.colorRamp = .init(
                    stops: [.init(color: .init(gamut: .displayP3, linear: SIMD3(1, 0, 0)), location: 0), .init(color: .init(gamut: .displayP3, linear: SIMD3(0, 1, 0)), location: 1)],
                    interpolation: .displayP3Linear)
            }
            return try image.texel(32, 10)
        }
        let opening = try await top(at: 0)
        let later = try await top(at: 0.25)
        let reduced = try await top(at: 0.25, .reduceMotion)
        #expect(opening.y > opening.x && later.x > later.y)
        expectNoDifference(reduced, opening)
    }

    @Test(arguments: [(Float(0), UInt8(0)), (1, 255)]) func aDashCoversItsDutyOfTheStroke(duty: Float, coverage: UInt8) async throws {
        let image = try await bordered(.dashed) { $0.dashPattern = .init(periodInStrokeWidths: 8, duty: duty) }
        expectNoDifference(try SIMD4(repeating: image.texel(32, 12).w).snapped(to: SIMD4(repeating: coverage), within: 10), SIMD4(repeating: coverage))
    }

    // --- [ZONES]

    @Test func eachCornerKeepsItsOwnRadius() async throws {
        let zone = ZoneInstance(
            bounds: CGRect(origin: .zero, size: Self.viewport.size), fillColor: SIMD4(1, 0, 0, 1), accentColor: .zero, borderColor: .zero,
            cornerRadii: BezelRadii(topLeading: 0, topTrailing: 0, bottomLeading: 28, bottomTrailing: 0), borderWidth: 0, glowRadius: 0)
        var configuration = ZonePreviewConfiguration()
        configuration.appearance = .custom
        let image = try await render(.zoneQuads(ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: [zone], configuration: configuration)))
        expectNoDifference(try [(2, 2), (61, 2), (2, 61), (61, 61)].map { x, y in try image.texel(x, y).w > 0 }, [true, true, false, true])
    }

    @Test(arguments: [false, true]) func onlyTheZonesOfASliceAreDrawn(morphing: Bool) async throws {
        let zones = [CGRect(x: 2, y: 2, width: 12, height: 12), CGRect(x: 16, y: 24, width: 14, height: 16), CGRect(x: 34, y: 24, width: 14, height: 16), CGRect(x: 50, y: 50, width: 12, height: 12)]
            .map { bounds in
                ZoneInstance(
                    bounds: bounds, fillColor: SIMD4(0, 0.5, 1, 1), accentColor: SIMD4(0, 0.5, 1, 1), borderColor: .zero, cornerRadii: .uniform(2), borderWidth: 0, glowRadius: 0,
                    flags: morphing ? [.active, .spanned] : [])
            }
        var configuration = ZonePreviewConfiguration()
        (configuration.morphK, configuration.shadowFeather, configuration.hdrBoost, configuration.appearance) = (12, 0, 0, .system)
        func slice(_ offset: UInt32, count: UInt32 = .max) -> HUDPass {
            let input = ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: zones, configuration: configuration, zoneOffset: offset, zoneCount: count)
            return morphing ? .zoneField(input) : .zoneQuads(input)
        }
        let image = try await render(slice(1, count: 2), slice(5))
        expectNoDifference(try image.texel(8, 8).w, 0)
        expectNoDifference(try image.texel(56, 56).w, 0)
        #expect(try image.texel(23, 32).w >= 245)
        #expect(try image.texel(41, 32).w >= 245)
        expectNoDifference(try image.texel(32, 32).w > 0, morphing)
        let suffix = try await render(slice(3))
        expectNoDifference(try suffix.texel(41, 32).w, 0)
        #expect(try suffix.texel(56, 56).w >= 245)
    }

    @Test func aGuideDrawsOverThePreviewWithoutClearingIt() async throws {
        let lower = CGRect(x: 8, y: 40, width: 48, height: 20)
        let zone = ZoneInstance(
            bounds: lower.flippedTopLeft(in: CGRect(origin: .zero, size: Self.viewport.size)), fillColor: SIMD4(1, 0, 0, 1), accentColor: SIMD4(1, 0, 0, 1), borderColor: .zero, cornerRadii: .zero,
            borderWidth: 0, glowRadius: 0)
        let guide = TilingGuideInstance(
            bounds: lower.overlayBounds, primaryColor: SIMD4(1, 1, 1, 1), secondaryColor: SIMD4(0, 1, 0, 1), pointer: SIMD2(48, 50), lineWidth: 2, centerRatio: Float(DropZone.centerHalfFraction),
            cornerRadius: 4, grip: 6, progress: 1, kind: .dropZone, activeSector: 2)
        var configuration = ZonePreviewConfiguration()
        configuration.appearance = .custom
        let image = try await render(.zoneQuads(ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: [zone], configuration: configuration)), .tilingGuides([guide]))
        #expect(try image.texel(32, 14).x >= 245)
        expectNoDifference(try image.texel(16, 50).w, 0)
        let highlight = try image.texel(48, 50)
        #expect(highlight.y >= 90 && highlight.w >= 90)
    }

    @Test func aNarrowGlowOnASixKDisplayStaysFiniteInHalfPrecision() async throws {
        let viewport = HUDOverlayViewport(size: CGSize(width: 6_016, height: 3_384), pixelScale: 2)
        let bounds = CGRect(x: 4_000, y: 2_000, width: 1_900, height: 1_300)
        let border = FocusBorderInstance(
            bounds: bounds.overlayBounds, cornerRadii: SIMD4(repeating: 64), primaryColor: SIMD4(0.2, 0.7, 1, 1), secondaryColor: SIMD4(0.8, 0.3, 1, 1), glowColor: SIMD4(0.3, 0.9, 1, 0.8),
            thickness: 120, glowRadius: 0.02, progress: 1, animationSpeed: 1, railOffset: 0, railSpan: 0, alignment: .outside, flags: [])
        let zone = ZoneInstance(
            bounds: bounds, fillColor: SIMD4(0.1, 0.3, 0.8, 0.7), accentColor: SIMD4(0.4, 0.8, 1, 0.8), borderColor: SIMD4(1, 1, 1, 0.9), cornerRadii: .uniform(64), borderWidth: 2, glowRadius: 0.02,
            sensitivityHalo: 6, flags: [.active, .continuousCorners], shadowOffset: SIMD2(0, 4))
        var configuration = FocusBorderConfiguration(style: .glow)
        configuration.hdrBoost = 0.5
        let image = try await render(
            .zoneQuads(ZonePassInput(glowColor: SIMD4(0.2, 0.8, 1, 0.9), shadowColor: SIMD4(0, 0, 0, 0.5), instances: [zone])),
            .focusBorders(FocusBorderPassInput(instances: [border], configuration: configuration)), viewport: viewport, format: .rgba16Float)
        let pixels = try image.texels(as: SIMD4<Float16>.self)
        expectNoDifference(pixels.filter { pixel in pixel.indices.contains { !pixel[$0].isFinite } }, [])
        #expect(pixels[50 * image.width + 41].w > 0.5)
        #expect(pixels[50 * image.width + 52].w > 0.5)
        expectNoDifference(pixels[4 * image.width + 4].w, 0)
    }
}
