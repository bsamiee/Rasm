internal import Color
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Effects
internal import Fixtures
internal import Foundation
internal import Interface
internal import Metal
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import WindowServer
internal import simd

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct HUDRenderingTests {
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

    @Test(arguments: [SIMD2(0, -1), SIMD2(1, 0), SIMD2(0, 1), SIMD2(-1, 0)].enumerated().map { slot, way in (slot, way) }) func theMenuColorsTheChosenSlotAlone(slot: Int, way: SIMD2<Int>) async throws {
        let looks = OverlayLooks(menu: { part, _ in
            switch part {
            case .ring: [RegionStyle(styles: [.fill(.stated(.blue))])]
            case .slot(_, isLit: true): [RegionStyle(styles: [.fill(.stated(.red))])]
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

    @Test func theChosenSlotRunsIntoTheNeckItSharesUnderGlass() async throws {
        let glass = LayerSurface(material: .glass(dispersion: 0), backing: LayerBacking(thickness: 0), lighting: LayerLighting(lamps: [], room: LayerRoom(intensity: 0)))
        let looks = OverlayLooks(menu: { part, _ in
            switch part {
            case .ring: [RegionStyle(styles: [.fill(.stated(.blue))])]
            case .slot(_, isLit: true): [RegionStyle(styles: [.fill(.stated(.red))])]
            case .cover: [RegionStyle(surface: glass)]
            default: []
            }
        })
        let metrics = RadialMetrics(outerRadius: 26, innerRadius: 10, deadzoneRadius: 6, commitRadius: 10)
        let configuration = RadialMenuConfiguration(cornerRadius: 26, thickness: 16, slotGap: 4, slotFlow: 16)
        let image = try await drawn(RadialState(origin: .zero, slotCount: 4, currentSlot: 0).groups(in: CGSize(width: 64, height: 64), metrics: metrics, configuration, looks: looks))
        let (lit, beside) = (image[43, 18], image[45, 20])
        #expect(lit.w > 0.5 && lit.x > 4 * lit.z)
        #expect(beside.w > 0.5 && beside.z > 4 * beside.x)
    }

    @Test func aDropTargetLightsItsSideOverThePreview() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        let target = DragDropTarget(WindowRecord(id: 1, ownerPID: 100, bounds: bounds), at: CGPoint(x: 60, y: 32), using: .default)
        let preview = ZonePreviewSnapshot(displayID: 1, canvasBounds: bounds, zoneRects: [bounds], activeIndices: [0], guide: target)
        let looks = OverlayLooks(zone: { part, _ in
            switch part {
            case .zone: [RegionStyle(styles: [.fill(.stated(.red))])]
            case .drop(_, isChosen: true): [RegionStyle(styles: [.fill(.stated(.green))])]
            case .drop(_, isChosen: false): []
            }
        })
        let image = try await drawn(preview.groups(placing: bounds, in: bounds, ZonePreviewConfiguration(), looks: looks))
        let (chosen, middle, above) = (image[58, 32], image[32, 32], image[32, 5])
        #expect(chosen.y > 2 * chosen.x)
        #expect(middle.x > 2 * middle.y && above.x > 2 * above.y)
    }

    // --- [PROXIES]

    private static let quarters: [SIMD4<Float16>] = [SIMD4(1, 0, 0, 1), SIMD4(0, 1, 0, 1), SIMD4(0, 0, 1, 1), SIMD4(1, 1, 1, 1)]

    private func proxy(_ mode: WindowProxyMode, from: CGRect, to: CGRect, at progress: Double, vanishes: Bool = false) async throws -> Raster<SIMD4<Float16>> {
        let picture = try device.texture(.rgba16, 64, 64) { x, y in Self.quarters[(x < 32 ? 0 : 1) + (y < 32 ? 0 : 2)] }
        var style = WindowProxyStyle.standard
        (style.shadowColor, style.rimWidth, style.shadowPad, style.edgePeekExtent) = (PerceptualColor(gamut: .displayP3, linear: .zero, alpha: 0), 0, 0, 2)
        return try await drawn(WindowTravel(from: from, to: to, vanishes: vanishes).groups(showing: picture, at: progress, as: mode, style))
    }

    @Test(arguments: WindowProxyMode.allCases, [0, 1.0]) func aWindowStartsAndEndsAsItself(mode: WindowProxyMode, progress: Double) async throws {
        let ends = [CGRect(x: 4, y: 4, width: 24, height: 24), CGRect(x: 36, y: 32, width: 24, height: 24)]
        let image = try await proxy(mode, from: ends[0], to: ends[1], at: progress)
        let shown = ends[Int(progress)]
        let samples = [SIMD2(6, 6), SIMD2(18, 6), SIMD2(6, 18), SIMD2(18, 18)].map { place in image[Int(shown.minX) + place.x, Int(shown.minY) + place.y] }
        zip(samples, Self.quarters).forEach { sample, color in #expect(simd_distance(SIMD4<Float>(sample), SIMD4<Float>(color)) < 0.05) }
        expectNoDifference(image[Int(ends[1 - Int(progress)].midX), Int(ends[1 - Int(progress)].midY)], .zero)
    }

    @Test(arguments: [WindowProxyMode.card, .dissolve, .wipe, .circle, .pixelate], [0.2, 0.5, 0.8]) func aWindowIsShownOnceAtEveryShareOfItsWay(mode: WindowProxyMode, progress: Double) async throws {
        let image = try await proxy(mode, from: CGRect(x: 2, y: 2, width: 28, height: 28), to: CGRect(x: 34, y: 34, width: 28, height: 28), at: progress)
        let shown = image.values.reduce(0) { total, pixel in total + Float(pixel.w) }
        #expect(abs(shown / (28 * 28) - 1) < 0.08)
    }

    @Test(arguments: WindowProxyMode.allCases) func aWindowThatVanishesLeavesNothingBehind(mode: WindowProxyMode) async throws {
        let image = try await proxy(mode, from: CGRect(x: 8, y: 4, width: 40, height: 32), to: CGRect(x: 24, y: 54, width: 12, height: 8), at: 1, vanishes: true)
        #expect(image.values.allSatisfy { pixel in pixel.w < 0.01 })
    }

    @Test(arguments: [(CGRect(x: 26, y: 50, width: 12, height: 12), SIMD2(32, 44)), (CGRect(x: 26, y: 2, width: 12, height: 12), SIMD2(32, 20)), (CGRect(x: 2, y: 26, width: 12, height: 12), SIMD2(20, 32))])
    func aGenieHalfwayReachesTowardItsTarget(target: CGRect, neck: SIMD2<Int>) async throws {
        let image = try await proxy(.genie, from: CGRect(x: 20, y: 20, width: 24, height: 24), to: target, at: 0.5)
        #expect(image[neck.x, neck.y].w > 0.5)
    }

    // --- [BORDERS]

    private func border(_ configuration: FocusBorderConfiguration, at time: Double = 0, isStill: Bool = false) async throws -> Raster<SIMD4<Float16>> {
        let window = WindowSnapshot(
            id: 1, pid: 100, bundleID: "com.example.Editor", appName: "Editor", title: "Document", frame: CGRect(x: 12, y: 20, width: 40, height: 24), displayID: 1, spaceID: 1, cornerRadii: .uniform(4))
        let styles = configuration.standardLook(of: window).map { style in isStill ? style.still : style }
        return try await drawn(styles.map { style in RegionGroup(SurfaceRegion(window.frame, radius: 4), style: style) }, at: time)
    }

    @Test(arguments: [(0, false, true), (0.25, false, false), (0.5, false, true), (0.25, true, true)] as [(Double, Bool, Bool)]) func aGradientTurnsWithTimeUnlessItHoldsStill(
        time: Double, isStill: Bool, isGreen: Bool
    ) async throws {
        let ramp = ColorGradient(colors: [SIMD3(1, 0, 0), SIMD3(0, 1, 0)].map { color in PerceptualColor(gamut: .sRGB, linear: color) }, interpolation: .linear)
        let configuration = FocusBorderConfiguration(style: .rotatingGradient, thickness: 4, hdrBoost: 0, cyclesPerSecond: 2, phaseInTurns: 0.25, colorRamp: ramp)
        let top = try await border(configuration, at: time, isStill: isStill)[32, 17]
        #expect(isGreen ? top.y > 0.9 && top.x < 0.1 : top.x > 0.9 && top.y < 0.1)
    }

    @Test(arguments: [Float(0), 0.5, 1]) func dashesCoverTheirShareOfABorder(duty: Float) async throws {
        let configuration = FocusBorderConfiguration(style: .dashed, alignment: .center, thickness: 4, hdrBoost: 0, dashPattern: .init(periodInStrokeWidths: 2, duty: duty))
        let image = try await border(configuration)
        let share = (16..<48).map { x in Float(image[x, 19].w) }.reduce(0, +) / 32
        #expect(abs(share - duty) < 0.1)
    }
}
