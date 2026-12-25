internal import AsyncAlgorithms
internal import Color
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Effects
internal import Fixtures
internal import Foundation
internal import Metal
internal import OverlayLayout
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) @MainActor struct HUDRenderingTests {
    private static let viewport = HUDOverlayViewport(size: CGSize(width: 64, height: 64), pixelScale: 1)

    private let device: any MTLDevice
    private let ring: FrameRing

    init() throws {
        device = try GPU.current.device
        ring = try FrameRing(device: device, depth: .double)
    }

    private func render<Value>(_ passes: HUDPass..., viewport: HUDOverlayViewport = viewport, as texels: Texels<Value> = Texels<SIMD4<UInt8>>.rgba8) async throws -> Raster<Value> {
        try await Set(passes.map(\.shader)).async.reduce(()) { @Sendable [device] _, shader in
            _ = try await HUDPipelineRegistry.shared.entry(for: shader, pixelFormat: texels.format, device: device).completed()
        }
        let target = try device.output(texels, 64, 64, usage: .renderTarget)
        let submission = try await ring.submit { graph throws(RenderingError) in try graph.hudPass(passes, viewport: viewport, target: target) }
        let metrics = try await ring.awaitCompletion(submission)
        switch metrics.error {
        case let failure?: throw RenderingError.submissionFailed(submission.id, failure)
        case nil: return try target.raster(texels)
        }
    }

    private func proxy(_ mode: WindowProxyMode, at progress: Float) throws -> HUDPass {
        let texture = try device.texture(.rgba8, 16, 8) { x, y in (4..<12).contains(x) ? SIMD4<UInt8>(255, UInt8(32 * y), 64, 255) : SIMD4<UInt8>(0, 0, 255, 255) }
        let instance = WindowProxyInstanceInput(
            bounds: CGRect(x: 8, y: 8, width: 48, height: 48), targetBounds: CGRect(x: 24, y: 56, width: 16, height: 8), progress: progress, uvBounds: CGRect(x: 0.25, y: 0, width: 0.5, height: 1),
            cornerRadii: .uniform(16), flags: [.selected])
        return .windowProxies(WindowProxyPassInput(mode: mode, instances: [instance]), texture: texture)
    }

    @Test(arguments: WindowProxyMode.allCases) func aMovingWindowStartsAsItsPartOfThePicture(mode: WindowProxyMode) async throws {
        let start = try await render(proxy(mode, at: 0))
        let (center, edge) = (start[32, 32], start[9, 32])
        #expect(center.x >= 245 && center.w >= 250)
        #expect(abs(Int(center.y) - 115) <= 3)
        #expect(edge.x >= 245 && edge.z < 180)
    }

    @Test(arguments: WindowProxyMode.allCases) func aWindowThatHasLeftLeavesNothingBehind(mode: WindowProxyMode) async throws {
        let end = try await render(proxy(mode, at: 1))
        expectNoDifference(end.values.count { pixel in pixel != .zero }, 0)
    }

    @Test func burnUsesTheSuppliedEmberColor() async throws {
        let texture = try device.texture(.rgba8, 8, 8) { _, _ in SIMD4<UInt8>(0, 0, 0, 255) }
        var style = WindowProxyStyle.standard
        style.burnColor = PerceptualColor(gamut: .displayP3, linear: SIMD3(0, 1, 0))
        style.hdrBoost = 0
        let instance = WindowProxyInstanceInput(bounds: CGRect(x: 8, y: 8, width: 48, height: 48), targetBounds: .zero, progress: 0.5, cornerRadii: .uniform(16))
        let image = try await render(.windowProxies(WindowProxyPassInput(style: style, mode: .burn, instances: [instance]), texture: texture))
        #expect(image.values.contains { $0.y > 20 && $0.w > 20 })
    }

    @Test(arguments: [
        (EdgeDirection.bottom, SIMD2(30, 58), SIMD3<UInt8>(0, 0, 255)), (.top, SIMD2(30, 6), SIMD3(255, 0, 0)), (.left, SIMD2(6, 30), SIMD3(255, 0, 0)), (.right, SIMD2(58, 30), SIMD3(0, 255, 0))
    ]) func geniePreservesQuadrantsOutsideTheOriginalFrame(edge: EdgeDirection, sample: SIMD2<Int>, expected: SIMD3<UInt8>) async throws {
        let texture = try device.texture(.rgba8, 64, 64) { x, y -> SIMD4<UInt8> in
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
        let actual = try await render(.windowProxies(WindowProxyPassInput(mode: .genie, instances: [instance], flags: []), texture: texture))[sample.x, sample.y]
        #expect(actual.w >= 240)
        expected.indices.forEach { channel in #expect(abs(Int(actual[channel]) - Int(expected[channel])) <= 75) }
    }

    @Test(arguments: [(Float(0.7), false), (0, true)]) func aGenieReachesItsTargetOnceItsTimeHasCome(start: Float, isReached: Bool) async throws {
        let texture = try device.texture(.rgba8, 8, 8) { _, _ in SIMD4<UInt8>(255, 0, 0, 255) }
        var style = WindowProxyStyle.standard
        style.genieTiming = .init(near: start...(start + 0.2), far: 0.9...1)
        style.shadowColor = PerceptualColor(gamut: .displayP3, linear: .zero, alpha: 0)
        let instance = WindowProxyInstanceInput(
            bounds: CGRect(x: 16, y: 16, width: 32, height: 32), targetBounds: CGRect(x: 28, y: 54, width: 8, height: 8), progress: 0.45, cornerRadii: .uniform(2), edge: .bottom, flags: [])
        let target = try await render(.windowProxies(WindowProxyPassInput(style: style, mode: .genie, instances: [instance], flags: []), texture: texture))[30, 58]
        expectNoDifference(target.w > 0, isReached)
    }

    private func menu(selecting axis: SIMD2<Float>, lighting: OverlayLighting = OverlayLighting()) -> RadialMenuUniforms {
        let center = SIMD2<Float>(32, 32)
        return RadialMenuUniforms(
            frame: Self.viewport.frame(flags: .hasSelection, lighting: lighting, ambient: 0.5, reflectance: 0), primaryColor: SIMD4(0, 1, 0, 1), secondaryColor: SIMD4(0, 0, 1, 1),
            borderColor: .zero, glowColor: .zero, center: center, pointer: center + axis * 18, sectorAxis: axis, sectorCosine: cos(Float.pi / 8), commitRadius: 6, time: 0, progress: 1,
            innerRadius: 10, outerRadius: 26, cornerRadius: 26, borderWidth: 0, deadzoneRadius: 6, ringOrigin: 10, ringStepWidth: 0, rimIntensity: 0, entryScale: 1, ringIndex: 0,
            maxVisitedRing: 0, segmentCount: 32, rippleAmplitude: 0, rippleWidth: 0.35, tickStrength: 0.35, stepStrength: 0.25, pointerStrength: 0.5, pointerRadius: 0)
    }

    @Test(arguments: [SIMD2<Float>(0, -1), SIMD2(1, 0), SIMD2(0, 1), SIMD2(-1, 0)]) func radialSelectionOnlyHighlightsTheChosenSector(axis: SIMD2<Float>) async throws {
        let uniforms = menu(selecting: axis)
        let center = uniforms.center
        let image = try await render(.radialMenu(uniforms))
        let perpendicular = SIMD2(-axis.y, axis.x)
        [axis, perpendicular, -axis, -perpendicular].forEach { direction in
            let point = center + direction * 18
            let pixel = image[Int(point.x), Int(point.y)]
            let offset = point + 0.5 - center
            let phase = direction == axis ? 1 : 0.5 + 0.5 * Float(0.5).squareRoot() * ((offset.x + offset.y) / uniforms.outerRadius)
            #expect(pixel.w >= 245)
            #expect(abs(Int(pixel.y) - Int((phase * 255).rounded())) <= 3)
            #expect(abs(Int(pixel.z) - Int(((1 - phase) * 255).rounded())) <= 3)
        }
        expectNoDifference(image[32, 32].w, 0)
    }

    @Test(arguments: [(Float(0), SIMD2<Float>(1, 0)), (90, SIMD2(0, 1)), (180, SIMD2(-1, 0))]) func theMenuBrightensTowardItsLight(angle: Float, toward: SIMD2<Float>) async throws {
        let uniforms = menu(selecting: SIMD2(-toward.y, toward.x), lighting: OverlayLighting(angleDegrees: angle))
        let image = try await render(.radialMenu(uniforms))
        [toward, -toward].forEach { side in
            let point = uniforms.center + side * 18
            let share = 0.5 + 0.5 * ((point + 0.5 - uniforms.center) * toward).sum() / uniforms.outerRadius
            #expect(abs(Int(image[Int(point.x), Int(point.y)].y) - Int((share * 255).rounded())) <= 3)
        }
    }

    @Test func radialStepHighlightsOnlyTheActiveRing() async throws {
        let uniforms = RadialMenuUniforms(
            frame: Self.viewport.frame(flags: .hasSelection, ambient: 0.5, reflectance: 0), primaryColor: SIMD4(0, 0, 1, 1), secondaryColor: SIMD4(0, 0, 1, 1), borderColor: .zero,
            glowColor: SIMD4(0, 1, 0, 1), center: SIMD2(32, 32), pointer: SIMD2(32, 12), sectorAxis: SIMD2(0, -1), sectorCosine: 0.96, commitRadius: 5, time: 0, progress: 1, innerRadius: 10,
            outerRadius: 28, cornerRadius: 28, borderWidth: 0, deadzoneRadius: 5, ringOrigin: 6, ringStepWidth: 8, rimIntensity: 0, entryScale: 1, ringIndex: 1, maxVisitedRing: 2, segmentCount: 32,
            rippleAmplitude: 0, rippleWidth: 0.35, tickStrength: 0.35, stepStrength: 0.25, pointerStrength: 0.5, pointerRadius: 0)
        let image = try await render(.radialMenu(uniforms))
        #expect(image[32, 16].y > image[32, 19].y)
    }

    private func border(_ configuration: FocusBorderConfiguration, at time: Float = 0, flags: OverlayFlags = []) -> HUDPass {
        let instance = FocusBorderInstance(
            bounds: SIMD4(12, 20, 40, 24), cornerRadii: SIMD4(repeating: 4), primaryColor: SIMD4(1, 0, 0, 1), secondaryColor: SIMD4(0, 0, 1, 1), glowColor: SIMD4(0, 1, 0, 1),
            thickness: Float(configuration.thickness), glowRadius: Float(configuration.halo), progress: 1, animationSpeed: 1, railOffset: 0, railSpan: 0,
            alignment: configuration.alignment.shaderValue, flags: [])
        return .focusBorders(FocusBorderPassInput(instances: [instance], time: time, configuration: configuration, flags: flags, ramp: configuration.rampSamples))
    }

    @Test(arguments: [(.inside, -4...0), (.center, -2...2), (.outside, 0...4)] as [(FocusBorderAlignment, ClosedRange<Float>)]) func aBorderCoversItsSideOfTheEdgeAndNothingElse(
        alignment: FocusBorderAlignment, stroke: ClosedRange<Float>
    ) async throws {
        let image = try await render(border(FocusBorderConfiguration(alignment: alignment, thickness: 4, hdrBoost: 0)))
        let wrong = (0..<64).filter { x in
            let outward = abs(Float(x) + 0.5 - 32) - 20
            let (depth, alpha) = (min(outward - stroke.lowerBound, stroke.upperBound - outward), image[x, 32].w)
            return depth > 1 && alpha < 245 || depth < -1 && alpha > 0
        }
        expectNoDifference(wrong, [])
    }

    @Test func aGlowFadesOutwardAndEndsWithinTheRoomABorderKeeps() async throws {
        let configuration = FocusBorderConfiguration(style: .glow, thickness: 2, glowRadius: 2, hdrBoost: 0)
        let image = try await render(border(configuration))
        let alphas = (0..<10).map { x in image[x, 32].w }
        let end = 12 - Int(configuration.margin)
        expectNoDifference(alphas, alphas.sorted())
        expectNoDifference(alphas.prefix(end).max(), 0)
        #expect(alphas[end + 1] > 0)
    }

    @Test(
        arguments: [(0, false, SIMD4(0, 255, 0, 255)), (0.25, false, SIMD4(255, 0, 0, 255)), (0.5, false, SIMD4(0, 255, 0, 255)), (0.25, true, SIMD4(0, 255, 0, 255))] as [(Float, Bool, SIMD4<UInt8>)])
    func aGradientTurnsWithTimeUnlessMotionIsReduced(time: Float, isReduced: Bool, color: SIMD4<UInt8>) async throws {
        let ramp = ColorGradient(
            stops: [.init(color: .init(gamut: .displayP3, linear: SIMD3(1, 0, 0)), location: 0), .init(color: .init(gamut: .displayP3, linear: SIMD3(0, 1, 0)), location: 1)], interpolation: .linear)
        let configuration = FocusBorderConfiguration(style: .rotatingGradient, thickness: 4, hdrBoost: 0, cyclesPerSecond: 2, phaseInTurns: 0.25, colorRamp: ramp)
        let top = try await render(border(configuration, at: time, flags: isReduced ? .reduceMotion : []))[32, 17]
        expectNoDifference(top.snapped(to: color, within: 10), color)
    }

    @Test(arguments: [Float(0), 0.5, 1]) func dashesCoverTheirShareOfABorder(duty: Float) async throws {
        let configuration = FocusBorderConfiguration(style: .dashed, alignment: .center, thickness: 4, hdrBoost: 0, dashPattern: .init(periodInStrokeWidths: 2, duty: duty))
        let image = try await render(border(configuration))
        let share = (16..<48).map { x in Float(image[x, 19].w) / 255 }.reduce(0, +) / 32
        #expect(abs(share - duty) < 0.1)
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
        expectNoDifference(image[2, 61].w, 0)
        #expect(image[61, 61].w > 0)
        #expect(image[2, 2].w > 0)
        #expect(image[61, 2].w > 0)
    }

    private static let zones = [
        CGRect(x: 2, y: 2, width: 12, height: 12), CGRect(x: 16, y: 24, width: 14, height: 16), CGRect(x: 34, y: 24, width: 14, height: 16), CGRect(x: 50, y: 50, width: 12, height: 12)
    ]

    private func slice(from offset: UInt32, count: UInt32 = .max, merging: Bool) -> HUDPass {
        var configuration = ZonePreviewConfiguration()
        (configuration.mergeDistance, configuration.shadowFeather, configuration.hdrBoost, configuration.appearance) = (12, 0, 0, .system)
        let instances = Self.zones.map { bounds in
            ZoneInstance(
                bounds: bounds, fillColor: SIMD4(0, 0.5, 1, 1), accentColor: SIMD4(0, 0.5, 1, 1), borderColor: .zero, cornerRadii: .uniform(2), borderWidth: 0, glowRadius: 0,
                flags: [.active, .spanned])
        }
        let input = ZonePassInput(glowColor: .zero, shadowColor: .zero, instances: instances, configuration: configuration, zoneOffset: offset, zoneCount: count)
        return merging ? .zoneField(input) : .zoneQuads(input)
    }

    @Test(arguments: [(0, .max, [0, 1, 2, 3]), (1, 2, [1, 2]), (3, .max, [3]), (5, .max, [])] as [(offset: UInt32, count: UInt32, drawn: [Int])], [false, true]) func onlyTheZonesOfItsSliceAreDrawn(
        slice: (offset: UInt32, count: UInt32, drawn: [Int]), merging: Bool
    ) async throws {
        let image = try await render(self.slice(from: slice.offset, count: slice.count, merging: merging))
        expectNoDifference(Self.zones.indices.filter { index in image[Int(Self.zones[index].midX), Int(Self.zones[index].midY)].w > 0 }, slice.drawn)
    }

    @Test(arguments: [false, true]) func onlyMergingZonesFlowTogetherAcrossTheirGap(merging: Bool) async throws {
        let gap = try await render(slice(from: 1, count: 2, merging: merging))[32, 32]
        expectNoDifference(gap.w > 0, merging)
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
        #expect(image[32, 14].x >= 245)
        expectNoDifference(image[16, 50].w, 0)
        let highlight = image[48, 50]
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
            .focusBorders(FocusBorderPassInput(instances: [border], configuration: configuration)), viewport: viewport, as: .rgba16)
        #expect(image.values.allSatisfy { pixel in pixel.indices.allSatisfy { pixel[$0].isFinite } })
        #expect(image[41, 50].w > 0.5)
        #expect(image[52, 50].w > 0.5)
        expectNoDifference(image[4, 4].w, 0)
    }
}
