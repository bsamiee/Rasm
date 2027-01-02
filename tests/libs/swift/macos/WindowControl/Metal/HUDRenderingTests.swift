internal import Color
internal import Containers
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Effects
internal import Fixtures
internal import Foundation
internal import Imaging
internal import Interface
internal import Metal
internal import Rendering
internal import SwiftUI
internal import Tagged
internal import TestSupport
internal import Testing
internal import WindowServer
internal import simd

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct HUDRenderingTests {
    private static let quarters: [SIMD4<Float16>] = [SIMD4(1, 0, 0, 1), SIMD4(0, 1, 0, 1), SIMD4(0, 0, 1, 1), SIMD4(1, 1, 1, 1)]

    private let device: any MTLDevice
    private let ring: FrameRing

    init() throws {
        device = try GPU.current.device
        ring = try FrameRing(device: device, depth: .double)
    }

    private func drawn(_ groups: [RegionGroup], at time: Double = 0) async throws -> Raster<SIMD4<Float16>> {
        let target = try device.output(.rgba16, 64, 64)
        let submission = try await ring.submit { [device] graph throws(RenderingError) in
            let frame = EffectFrame(covering: target, context: EffectContext(time: time, destination: .extendedLinearSRGB))
            try RegionSheet(groups: groups).encode(EffectTextures(destination: target, session: ComputeEffectSession(device: device)), in: frame, into: &graph)
        }
        _ = try await submission.completion()
        return try target.raster(.rgba16)
    }

    // --- [MENUS]

    @Test(arguments: [SIMD2(0, -1), SIMD2(1, 0), SIMD2(0, 1), SIMD2(-1, 0)].enumerated().map { slot, way in (slot, way) }) func theMenuColorsTheChosenSlotAlone(slot: Int, way: SIMD2<Int>) async throws
    {
        let appearance = OverlayAppearance(menu: { part, _, _ in
            switch part {
            case .ring: [LayerBody(surface: nil, styles: [.fill(.stated(.blue))])]
            case .slot(_, isLit: true): [LayerBody(surface: nil, styles: [.fill(.stated(.red))])]
            default: []
            }
        })
        let style = RadialMenuStyle.Sectors(cornerRadius: 26, thickness: 16)
        let metrics = RadialMenuStyle.Metrics(outerRadius: 26, innerRadius: 10, deadzoneRadius: 6, commitRadius: 10)
        var state = RadialMenuSession<Int>.Tracking((0..<4).map { slot in RadialItem(slot) }, style: .init(metrics: metrics, targeting: .sector))
        _ = state.receive(.activate(slot))
        let image = try await drawn(state.groups(in: CGSize(width: 64, height: 64), style: style, layers: { part in appearance.menu(part, style, nil) }))
        let ways = [way, SIMD2(-way.y, way.x), 0 &- way, SIMD2(way.y, -way.x)]
        let slots = ways.map { way in image[32 + 18 * way.x, 32 + 18 * way.y] }
        expectNoDifference(slots.map { pixel in pixel.x > 4 * pixel.z }, [true, false, false, false])
        #expect(slots.allSatisfy { pixel in pixel.w > 0.99 })
        expectNoDifference(image[32, 32].w, 0)
    }

    @Test func radialStepHighlightsOnlyTheActiveRing() async throws {
        let appearance = OverlayAppearance(menu: { part, _, _ in part == .step(1) ? [LayerBody(surface: nil, styles: [.fill(.stated(.green))])] : [] })
        let style = RadialMenuStyle.Sectors(cornerRadius: 28, thickness: 22)
        let metrics = RadialMenuStyle.Metrics(outerRadius: 28, innerRadius: 6, deadzoneRadius: 5, commitRadius: 5, ringStepWidth: 8)
        var menu = RadialMenuSession<Int>.Tracking((0..<4).map { slot in RadialItem(slot) }, style: .init(metrics: metrics, targeting: .sector))
        _ = menu.receive(.activate(0))
        let state = menu.steering(rings: 2).steering(rings: -1)
        let image = try await drawn(state.groups(in: CGSize(width: 64, height: 64), style: style, layers: { part in appearance.menu(part, style, nil) }))
        #expect(image[32, 16].y > image[32, 19].y)
    }

    // --- [PREVIEWS]

    @Test func aDropTargetLightsItsSideOverThePreview() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        let target = DragDropTarget(WindowRecord(id: 1, ownerPID: 100, bounds: bounds), at: CGPoint(x: 60, y: 32), using: .default)
        let preview = ZonePreviewSnapshot(displayID: 1, canvasBounds: bounds, zoneRects: [bounds], activeIndices: [0], guide: target)
        let appearance = OverlayAppearance(zone: { part, _ in
            switch part {
            case .zone: [LayerBody(surface: nil, styles: [.fill(.stated(.red))])]
            case .drop(_, isChosen: true): [LayerBody(surface: nil, styles: [.fill(.stated(.green))])]
            case .drop(_, isChosen: false): []
            }
        })
        let image = try await drawn(preview.groups(placing: bounds, in: bounds, ZonePreviewConfiguration(), appearance: appearance))
        let (chosen, middle, above) = (image[58, 32], image[32, 32], image[32, 5])
        #expect(chosen.y > 2 * chosen.x)
        #expect(middle.x > 2 * middle.y)
        #expect(above.x > 2 * above.y)
    }

    // --- [PROXIES]

    @Test(arguments: WindowProxyMode.allCases, [0, 1.0]) func aWindowStartsAndEndsAsItself(mode: WindowProxyMode, progress: Double) async throws {
        let ends = [CGRect(x: 4, y: 4, width: 24, height: 24), CGRect(x: 36, y: 32, width: 24, height: 24)]
        let image = try await proxy(mode, from: ends[0], to: ends[1], at: progress)
        let shown = ends[Int(progress)]
        let samples = [SIMD2(6, 6), SIMD2(18, 6), SIMD2(6, 18), SIMD2(18, 18)].map { place in image[Int(shown.minX) + place.x, Int(shown.minY) + place.y] }
        zip(samples, Self.quarters).forEach { sample, color in #expect(simd_distance(SIMD4<Float>(sample), SIMD4<Float>(color)) < 0.05) }
        expectNoDifference(image[Int(ends[1 - Int(progress)].midX), Int(ends[1 - Int(progress)].midY)], .zero)
    }

    @Test(arguments: WindowProxyMode.allCases) func aWindowThatVanishesLeavesNothingBehind(mode: WindowProxyMode) async throws {
        let image = try await proxy(mode, from: CGRect(x: 8, y: 4, width: 40, height: 32), to: CGRect(x: 24, y: 54, width: 12, height: 8), at: 1, vanishes: true)
        #expect(image.values.allSatisfy { pixel in pixel.w < 0.01 })
    }

    @Test(arguments: [
        (CGRect(x: 28, y: 54, width: 8, height: 8), SIMD2(30, 58), 2), (CGRect(x: 28, y: 2, width: 8, height: 8), SIMD2(30, 6), 0), (CGRect(x: 2, y: 28, width: 8, height: 8), SIMD2(6, 30), 0),
        (CGRect(x: 54, y: 28, width: 8, height: 8), SIMD2(58, 30), 1)
    ]) func geniePreservesQuadrantsOutsideTheOriginalFrame(target: CGRect, sample: SIMD2<Int>, expectedQuadrant: Int) async throws {
        let image = try await proxy(.genie, from: CGRect(x: 16, y: 16, width: 32, height: 32), to: target, at: 0.45, vanishes: true)
        let actual = image[sample.x, sample.y]
        #expect(actual.w > 0.94)
        #expect(simd_reduce_max(abs(SIMD4<Float>(actual) - SIMD4<Float>(Self.quarters[expectedQuadrant]))) < 0.3)
    }

    @Test(arguments: [(Float(0.7), false), (0, true)]) func aGenieReachesItsTargetOnceItsTimeHasCome(start: Float, isReached: Bool) async throws {
        let (window, target) = (CGRect(x: 16, y: 16, width: 32, height: 32), CGRect(x: 28, y: 54, width: 8, height: 8))
        let image = try await proxy(.genie, from: window, to: target, at: 0.45, vanishes: true, timing: .init(near: start...(start + 0.2), far: 0.9...1))
        expectNoDifference(image[30, 58].w > 0, isReached)
    }

    @Test func burnUsesTheSuppliedEmberColor() async throws {
        let picture = try device.texture(.rgba16, 8, 8) { _, _ in SIMD4<Float16>(0, 0, 0, 1) }
        var style = WindowProxyStyle.standard
        (style.burnColor, style.hdrBoost) = (PerceptualColor(gamut: .displayP3, linear: SIMD3(0, 1, 0)), 0)
        let travel = WindowFrameTransition(from: CGRect(x: 8, y: 8, width: 48, height: 48), to: .zero, vanishes: true)
        let image = try await drawn(travel.groups(showing: picture, at: 0.5, as: .burn, style))
        #expect(image.values.contains { pixel in pixel.y > 0.08 && pixel.w > 0.08 })
    }

    private func proxy(
        _ mode: WindowProxyMode, from: CGRect, to: CGRect, at progress: Double, vanishes: Bool = false, timing: WindowProxyStyle.GenieTiming? = nil
    ) async throws -> Raster<SIMD4<Float16>> {
        let picture = try device.texture(.rgba16, 64, 64) { x, y in Self.quarters[(x < 32 ? 0 : 1) + (y < 32 ? 0 : 2)] }
        var style = WindowProxyStyle.standard
        (style.shadowColor, style.rimWidth, style.shadowPadding, style.edgeMarginExtent) = (PerceptualColor(gamut: .displayP3, linear: .zero, alpha: 0), 0, 0, 2)
        style.genieTiming = timing ?? style.genieTiming
        return try await drawn(WindowFrameTransition(from: from, to: to, vanishes: vanishes).groups(showing: picture, at: progress, as: mode, style))
    }

    // --- [BORDERS]

    @Test(arguments: [(0, false, true), (0.25, false, false), (0.5, false, true), (0.25, true, true)] as [(Double, Bool, Bool)]) func aGradientTurnsWithTimeUnlessItHoldsStill(
        time: Double, isStill: Bool, isGreen: Bool
    ) async throws {
        let ramp = ColorGradient(colors: [SIMD3(1, 0, 0), SIMD3(0, 1, 0)].map { color in PerceptualColor(gamut: .sRGB, linear: color) }, interpolation: .linear)
        let configuration = FocusBorderConfiguration(style: .rotatingGradient, thickness: 4, hdrBoost: 0, cyclesPerSecond: 2, phaseInTurns: 0.25, colorRamp: ramp)
        let top = try await border(configuration, at: time, isStill: isStill)[32, 17]
        #expect((isGreen ? top.y : top.x) > 0.9)
        #expect((isGreen ? top.x : top.y) < 0.1)
    }

    @Test func aGlowFadesOutwardAndEndsWithinTheRoomABorderKeeps() async throws {
        let configuration = FocusBorderConfiguration(style: .glow, alignment: .outside, thickness: 2, glowRadius: 2, hdrBoost: 0)
        let image = try await border(configuration)
        let (alphas, end) = ((0..<10).map { x in image[x, 32].w }, 12 - (2 + 3 * 2))
        expectNoDifference(alphas, alphas.sorted())
        expectNoDifference(alphas.prefix(end).max(), 0)
        #expect(alphas[end + 1] > 0)
    }

    @Test(arguments: [Float(0), 0.5, 1]) func dashesCoverTheirShareOfABorder(duty: Float) async throws {
        let configuration = FocusBorderConfiguration(style: .dashed, alignment: .center, thickness: 4, hdrBoost: 0, dashPattern: .init(periodInStrokeWidths: 2, duty: duty))
        let image = try await border(configuration)
        let share = (16..<48).map { x in Float(image[x, 19].w) }.reduce(0, +) / 32
        #expect(abs(share - duty) < 0.1)
    }

    private func border(_ configuration: FocusBorderConfiguration, at time: Double = 0, isStill: Bool = false) async throws -> Raster<SIMD4<Float16>> {
        let window = WindowSnapshot(
            id: 1, pid: 100, bundleID: "com.example.Editor", appName: "Editor", title: "Document", frame: CGRect(x: 12, y: 20, width: 40, height: 24), displayID: 1, spaceID: 1,
            cornerRadii: .uniform(4))
        let styles = configuration.defaultLayers(of: window).map { style in isStill ? style.still : style }
        return try await drawn(styles.map { layer in RegionGroup(frame: window.frame, layer: layer.with { layer in layer.outline = .rounded(.even(4)) }) }, at: time)
    }
}
