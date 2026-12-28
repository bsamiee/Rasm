internal import AsyncAlgorithms
internal import Color
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Effects
internal import Fixtures
internal import Foundation
internal import Interface
internal import Metal
internal import OverlayLayout
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

extension HUDPipelineRegistry.Entry {
    @MainActor fileprivate func completed() async throws(RenderingError) {
        switch self {
        case .compiling(let task): _ = try await task.value.get()
        case .ready: ()
        case .rejected(let error), .coolingDown(let error, _, _): throw error
        }
    }
}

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
            try await HUDPipelineRegistry.shared.entry(for: shader, pixelFormat: texels.format, device: device).completed()
        }
        let target = try device.output(texels, 64, 64, usage: .renderTarget)
        let submission = try await ring.submit { graph throws(RenderingError) in try graph.hudPass(passes, viewport: viewport, target: target) }
        _ = try await submission.completion()
        return try target.raster(texels)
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

    @Test func aBurningWindowGlowsInItsEmberColor() async throws {
        let texture = try device.texture(.rgba8, 8, 8) { _, _ in SIMD4<UInt8>(0, 0, 0, 255) }
        var style = WindowProxyStyle.standard
        style.burnColor = PerceptualColor(gamut: .displayP3, linear: SIMD3(0, 1, 0))
        style.hdrBoost = 0
        let instance = WindowProxyInstanceInput(bounds: CGRect(x: 8, y: 8, width: 48, height: 48), targetBounds: .zero, progress: 0.5, cornerRadii: .uniform(16))
        let image = try await render(.windowProxies(WindowProxyPassInput(style: style, mode: .burn, instances: [instance]), texture: texture))
        #expect(image.values.contains { $0.y > 20 && $0.w > 20 })
    }

    @Test(arguments: [
        (overlay_edge_direction.bottom, SIMD2(30, 58), SIMD3<UInt8>(0, 0, 255)), (.top, SIMD2(30, 6), SIMD3(255, 0, 0)), (.left, SIMD2(6, 30), SIMD3(255, 0, 0)),
        (.right, SIMD2(58, 30), SIMD3(0, 255, 0))
    ]) func aGenieCarriesEachQuarterOfItsWindowOutOfItsFrame(edge: overlay_edge_direction, sample: SIMD2<Int>, expected: SIMD3<UInt8>) async throws {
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

    private func drawn(_ groups: [RegionGroup]) async throws -> Raster<SIMD4<Float16>> {
        let target = try device.output(.rgba16, 64, 64)
        let submission = try await ring.submit { [device] graph throws(RenderingError) in
            let frame = EffectFrame(covering: target, context: EffectContext(destination: .extendedLinearSRGB))
            try RegionSheet(groups: groups).encode(EffectTextures(destination: target, session: ComputeEffectSession(device: device)), in: frame, into: &graph)
        }
        _ = try await submission.completion()
        return try target.raster(.rgba16)
    }

    @Test(arguments: [SIMD2(0, -1), SIMD2(1, 0), SIMD2(0, 1), SIMD2(-1, 0)].enumerated().map { slot, way in (slot, way) }) func theMenuColorsTheChosenSlotAlone(slot: Int, way: SIMD2<Int>) async throws {
        let looks = OverlayLooks(menu: { part, _ in
            switch part {
            case .ring: [RegionStyle(styles: [.fill(.blue)])]
            case .slot(_, isLit: true): [RegionStyle(styles: [.fill(.red)])]
            default: []
            }
        })
        let metrics = RadialMetrics(outerRadius: 26, innerRadius: 10, deadzoneRadius: 6, commitRadius: 10)
        let configuration = RadialMenuConfiguration(cornerRadius: 26, thickness: 16)
        let state = RadialState(origin: .zero, slotCount: 4, currentSlot: slot)
        let image = try await drawn(state.groups(in: CGSize(width: 64, height: 64), metrics: metrics, configuration, looks: looks))
        let ways = [way, SIMD2(-way.y, way.x), 0 &- way, SIMD2(way.y, -way.x)]
        let slots = ways.map { way in image[32 + 18 * way.x, 32 + 18 * way.y] }
        expectNoDifference(slots.map { pixel in pixel.x > 4 * pixel.z }, [true, false, false, false])
        #expect(slots.allSatisfy { pixel in pixel.w > 0.99 })
        expectNoDifference(image[32, 32].w, 0)
    }

    @Test func aDropTargetLightsItsSideOverThePreview() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        let target = DragDropTarget(WindowRecord(id: 1, ownerPID: 100, bounds: bounds), at: CGPoint(x: 60, y: 32), using: .default)
        let preview = ZonePreviewSnapshot(displayID: 1, canvasBounds: bounds, zoneRects: [bounds], activeIndices: [0], guide: target)
        let looks = OverlayLooks(zone: { part, _ in
            switch part {
            case .zone: [RegionStyle(styles: [.fill(.red)])]
            case .drop(_, isChosen: true): [RegionStyle(styles: [.fill(.green)])]
            case .drop(_, isChosen: false): []
            }
        })
        let image = try await drawn(preview.groups(placing: bounds, in: bounds, ZonePreviewConfiguration(), looks: looks))
        let (chosen, middle, above) = (image[58, 32], image[32, 32], image[32, 5])
        #expect(chosen.y > 2 * chosen.x)
        #expect(middle.x > 2 * middle.y && above.x > 2 * above.y)
    }

    private func border(_ configuration: FocusBorderConfiguration, at time: Float = 0, flags: overlay_flags = []) -> HUDPass {
        let instance = overlay_focus_border_instance(
            bounds: SIMD4(12, 20, 40, 24), corner_radii: SIMD4(repeating: 4), primary_color: SIMD4(1, 0, 0, 1), secondary_color: SIMD4(0, 0, 1, 1), glow_color: SIMD4(0, 1, 0, 1),
            thickness: Float(configuration.thickness), glow_radius: Float(configuration.halo), progress: 1, animation_speed: 1, rail_offset: 0, rail_span: 0,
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
        let top = try await render(border(configuration, at: time, flags: isReduced ? .reduce_motion : []))[32, 17]
        expectNoDifference(top.snapped(to: color, within: 10), color)
    }

    @Test(arguments: [Float(0), 0.5, 1]) func dashesCoverTheirShareOfABorder(duty: Float) async throws {
        let configuration = FocusBorderConfiguration(style: .dashed, alignment: .center, thickness: 4, hdrBoost: 0, dashPattern: .init(periodInStrokeWidths: 2, duty: duty))
        let image = try await render(border(configuration))
        let share = (16..<48).map { x in Float(image[x, 19].w) / 255 }.reduce(0, +) / 32
        #expect(abs(share - duty) < 0.1)
    }

    @Test func aNarrowGlowOnASixKDisplayStaysFiniteInHalfPrecision() async throws {
        let viewport = HUDOverlayViewport(size: CGSize(width: 6_016, height: 3_384), pixelScale: 2)
        let bounds = CGRect(x: 4_000, y: 2_000, width: 1_900, height: 1_300)
        let border = overlay_focus_border_instance(
            bounds: bounds.overlayBounds, corner_radii: SIMD4(repeating: 64), primary_color: SIMD4(0.2, 0.7, 1, 1), secondary_color: SIMD4(0.8, 0.3, 1, 1), glow_color: SIMD4(0.3, 0.9, 1, 0.8),
            thickness: 120, glow_radius: 0.02, progress: 1, animation_speed: 1, rail_offset: 0, rail_span: 0, alignment: .outside, flags: [])
        var configuration = FocusBorderConfiguration(style: .glow)
        configuration.hdrBoost = 0.5
        let image = try await render(
            .focusBorders(FocusBorderPassInput(instances: [border], configuration: configuration)), viewport: viewport, as: .rgba16)
        #expect(image.values.allSatisfy { pixel in pixel.indices.allSatisfy { pixel[$0].isFinite } })
        #expect(image[41, 50].w > 0.5)
        expectNoDifference(image[4, 4].w, 0)
    }
}
