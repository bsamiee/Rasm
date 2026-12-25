public import CasePaths
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Rendering
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct TransitionFieldGrid: Equatable, Sendable {
    public let columns: Int
    public let rows: Int
    internal let vectors: [SIMD2<Float>]

    public init?(columns: Int, rows: Int, vectors: [SIMD2<Float>]) {
        switch (columns, rows) {
        case (1..., 1...) where rows == vectors.count / columns && vectors.count.isMultiple(of: columns) && vectors.count <= Int(Int32.max / 2):
            self.columns = columns
            self.rows = rows
            self.vectors = vectors.map { vector in SIMD2(vector.x.isFinite ? vector.x : 0, vector.y.isFinite ? vector.y : 0) }
        default: return nil
        }
    }

    public init?(columns: Int, rows: Int, values: [Float]) { self.init(columns: columns, rows: rows, vectors: values.map { SIMD2($0, 0) }) }

    internal func texture(on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: columns, height: rows, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let texture = try device.texture(descriptor)
        vectors.withUnsafeBytes { bytes in
            switch bytes.baseAddress {
            case let address?: unsafe texture.replace(region: MTLRegionMake2D(0, 0, columns, rows), mipmapLevel: 0, withBytes: address, bytesPerRow: columns * MemoryLayout<SIMD2<Float>>.stride)
            case nil: ()
            }
        }
        return texture
    }
}

public enum ImageTransition: Sendable {
    public enum WipeWidth: Equatable, Sendable {
        case fraction(CGFloat)
        case points(CGFloat)

        fileprivate func fraction(of extent: CGFloat) -> Float {
            let value =
                switch self {
                case .fraction(let fraction): Float(fraction)
                case .points(let points): extent > 0 ? Float(points / extent) : 0
                }
            return value.isFinite ? max(0, value) : 0
        }
    }

    @CasePathable @dynamicMemberLookup public enum Map: Equatable, Sendable {
        case coverage(Coverage, along: Angle = .zero, influence: CGFloat = 0.35)
        case direction(Angle)
        case radial(UnitPoint = .center)
        case clock(center: UnitPoint = .center, start: Angle = .degrees(-90))
        case blinds(count: Int, angle: Angle = .zero, stagger: CGFloat = 0)
        case grid(count: Int)
        case noise(frequency: CGFloat = 8, seed: UInt32 = 1)
        case sampled(TransitionFieldGrid)
    }

    public enum Displacement: Equatable, Sendable {
        case noise(frequency: CGFloat = 8, seed: UInt32 = 1)
        case luminance(blurRadius: CGFloat = 4)
        case sampled(TransitionFieldGrid)
    }

    @MemberwiseInit(.public) public struct Edge: Equatable, Sendable {
        public let width: CGFloat
        public let leading: Color
        public let trailing: Color
        public var refraction: CGFloat = 0
    }

    public enum Corner: Equatable, Sendable {
        case topLeading
        case topTrailing
        case bottomLeading
        case bottomTrailing

        fileprivate func position(isRTL: Bool) -> UnitPoint {
            switch self {
            case .topLeading: isRTL ? .topTrailing : .topLeading
            case .topTrailing: isRTL ? .topLeading : .topTrailing
            case .bottomLeading: isRTL ? .bottomTrailing : .bottomLeading
            case .bottomTrailing: isRTL ? .bottomLeading : .bottomTrailing
            }
        }
    }

    public struct Shutter: Equatable, Sendable {
        public let interval: ClosedRange<Float>
        public let taper: Float

        public init(interval: ClosedRange<Float> = -0.5...0.5, taper: Float = 0) {
            self.interval = (interval.upperBound - interval.lowerBound).isFinite ? interval : 0...0
            self.taper = taper.isFinite ? min(max(0, taper), 1) : 0
        }

        fileprivate func along(_ travel: Double, taps: Int, seed: UInt32, budget: EffectBudget) -> TransitionShutter {
            let start = Float(Double(interval.lowerBound) * travel)
            let end = Float(Double(interval.upperBound) * travel)
            let phase = (end - start).isFinite ? SIMD2(start, end) : .zero
            let count = Int(Double(min(max(1, taps), 48)) * budget.sampleScale)
            return TransitionShutter(interval: phase, taper: taper, taps: UInt32(min(max(1, count), 48)), seed: seed)
        }
    }

    public struct Material: Equatable, Sendable {
        public let light: MaterialLighting.Light
        public let roughness: Float
        public let occlusion: Float

        public init(light: MaterialLighting.Light = .key, roughness: Float = 0.48, occlusion: Float = 0.24) {
            self.light = light
            self.roughness = min(max(roughness, 0.05), 1)
            self.occlusion = min(max(occlusion, 0), 1)
        }

        fileprivate func record(ambient: Float, context: EffectContext) -> TransitionMaterial {
            TransitionMaterial(light: light.record(in: context), ambient: ambient, roughness: roughness, occlusion: occlusion)
        }
    }

    // --- [MOTION]

    @MemberwiseInit(.public) public struct LinearCrossfade: PairedTransition {
        public var highlightWeight: CGFloat = 0

        public func draw(in _: TransitionStage) -> TransitionDraw { TransitionDraw(.linearCrossfade, LinearCrossfadeRecord(highlightWeight: positive(highlightWeight))) }
    }

    @MemberwiseInit(.public) public struct DisplaceCrossfade: PairedTransition {
        public var displacement: Displacement = .noise()
        public var strength: CGFloat = 24
        public var angle: Angle = .zero

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let shift = max(0, strength)
            let (kind, grid, frequency, seed, blur): (TransitionDisplacement, TransitionFieldGrid?, CGFloat, UInt32, CGFloat) =
                switch displacement {
                case .noise(let frequency, let seed): (.noise, nil, max(0.01, frequency), seed, 0)
                case .luminance(let radius): (.luminance, nil, 0, 0, max(1, radius))
                case .sampled(let grid): (.sampled, grid, 0, 0, 0)
                }
            let record = DisplaceCrossfadeRecord(
                displacement: stage.readsField ? .sampled : kind, reach: Float(shift), angle: Float(angle.radians), frequency: Float(frequency), blurRadius: Float(blur), seed: seed)
            let travel = SIMD2(repeating: Double(shift) * sqrt(2) * stage.progress)
            let halo = SIMD2(repeating: Double(blur)) * (stage.extent / min(stage.extent.x, stage.extent.y))
            return TransitionDraw(.displaceCrossfade, record, reach: travel + halo, grid: grid, readsField: true)
        }
    }

    @MemberwiseInit(.public) public struct CrossZoom: PairedTransition {
        public var center: UnitPoint = .center
        public var strength: CGFloat = 0.65
        public var blur: CGFloat = 1
        public var taps: Int = 14
        public var seed: UInt32 = 1
        public var shutter: Shutter = Shutter()

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let extent = stage.extent
            let middle = center.normalized
            let envelope = sin(.pi * stage.progress)
            let zoom = 1 / (1 + Double(positive(strength)) * envelope)
            let exposure = shutter.along((1 - zoom) * Double(positive(blur)) * envelope, taps: taps, seed: seed, budget: stage.budget)
            let start = Float(zoom) - 1 + exposure.interval.x
            let end = Float(zoom) - 1 + exposure.interval.y
            let farthest = SIMD2(Double(max(middle.x, 1 - middle.x)), Double(max(middle.y, 1 - middle.y)))
            let reach: SIMD2<Double> = Double(max(abs(start), abs(end))) * extent * farthest
            return TransitionDraw(.crossZoom, CrossZoomRecord(center: middle, scale: Float(zoom), shutter: exposure), reach: simd_min(extent, reach), minifies: true)
        }
    }

    @MemberwiseInit(.public) public struct WhipPan: PairedTransition {
        public var angle: Angle = .zero
        public var distance: CGFloat = 100
        public var blur: CGFloat = 0.28
        public var taps: Int = 16
        public var seed: UInt32 = 1
        public var shutter: Shutter = Shutter()

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let p = stage.progress
            let travel = positive(abs(distance))
            let radians = Float(angle.radians)
            let rotation = radians.isFinite ? radians : 0
            let exposure = shutter.along(Double(positive(blur)) * 6 * p * (1 - p), taps: taps, seed: seed, budget: stage.budget)
            let span = Double(travel) * max(abs(p + Double(exposure.interval.x)), abs(p + Double(exposure.interval.y)))
            let reach = SIMD2(span * abs(cos(Double(rotation))), span * abs(sin(Double(rotation))))
            return TransitionDraw(.whipPan, WhipPanRecord(distance: travel, angle: rotation, shutter: exposure), reach: simd_min(stage.extent, reach), minifies: true)
        }
    }

    @MemberwiseInit(.public) public struct Genie: PairedTransition {
        public var toward: SwiftUI.Edge = .bottom
        public var at: CGFloat = 0.5
        public var pinch: CGFloat = 0.92
        public var lift: CGFloat = 0.85

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let record = GenieWarpRecord(
                flow: stage.flow(toward: toward), target: transitionProgress(at), pinch: min(transitionProgress(pinch), Float(1).nextDown), lift: min(transitionProgress(lift), Float(1).nextDown))
            return TransitionDraw(.genie, record, reach: stage.extent)
        }
    }

    @MemberwiseInit(.public) public struct Swirl: PairedTransition {
        public var radius: CGFloat = 0.75
        public var angle: Angle = .radians(8)
        public var center: UnitPoint = .center
        public var falloff: Float = 2

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let radius = max(Float.ulpOfOne, positive(radius))
            let turn = Float(angle.radians)
            let record = SwirlRecord(center: center.normalized, radius: radius, angle: turn.isFinite ? turn : 0, falloff: falloff.isFinite ? max(falloff, Float.ulpOfOne) : 2)
            let support = 2 * min(stage.extent.x, stage.extent.y) * Double(radius)
            return TransitionDraw(.swirl, record, reach: simd_min(stage.extent, SIMD2(repeating: support)))
        }
    }

    @MemberwiseInit(.public) public struct Pixelate: PairedTransition {
        public var maxBlockSize: CGFloat = 42
        public var steps: Int? = nil

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let envelope = sin(.pi * stage.progress)
            let share = steps.map { count in (envelope * Double(max(1, count))).rounded(.up) / Double(max(1, count)) } ?? envelope
            let width = 1 + (max(1, positive(maxBlockSize)) - 1) * Float(share)
            return TransitionDraw(.pixelate, PixelateRecord(block: width), reach: SIMD2(repeating: Double(width) / 2))
        }
    }

    // --- [WIPES]

    @MemberwiseInit(.public) public struct MapWipe: PairedTransition {
        public var map: Map
        public var softness: CGFloat = 0.04
        public var edge: Edge? = nil
        public var inverted: Bool = false

        public var drivers: EffectDriver { map.drivers }
        public var readsPicture: Bool { map.shape?.readsPicture == true }
        public var authoredColors: Set<Color> { .stated(edge?.leading, edge?.trailing) }

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let refraction = positive(edge?.refraction ?? 0)
            let record = MapWipeRecord(
                leading: stage.ink(edge?.leading, drawnBy: .arriving), trailing: stage.ink(edge?.trailing, drawnBy: .arriving), map: stage.record(of: map), softness: positive(softness),
                edge: positive(edge?.width ?? 0), inverted: inverted ? 1 : 0, refraction: refraction)
            return TransitionDraw(.mapWipe, record, reach: SIMD2(repeating: Double(refraction)), order: map)
        }
    }

    @MemberwiseInit(.public) public struct LiquidWipe: PairedTransition {
        public var edge: SwiftUI.Edge = .leading
        public var amplitude: CGFloat = 0.06
        public var refraction: CGFloat = 8
        public var feather: WipeWidth = .fraction(0.04)
        public var meniscus: WipeWidth = .fraction(1.0 / 24.0)
        public var frequency: CGFloat = 6
        public var seed: UInt32 = 71
        public var highlight: Color = .white.opacity(0.3)
        public var highlightWidth: WipeWidth = .points(2)

        public var authoredColors: Set<Color> { [highlight] }

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let flow = stage.flow(toward: edge.opposite)
            let length = stage.length(along: flow)
            let band = meniscus.fraction(of: length)
            let reach = band > 0 ? positive(refraction) : 0
            let softness = feather.fraction(of: length)
            let record = LiquidWipeRecord(
                highlight: stage.context.resolveLinearSRGB(highlight), flow: flow, amplitude: min(positive(amplitude), (1 + 2 * softness) / .pi), reach: reach, feather: softness, band: band,
                frequency: positive(frequency), seed: seed, highlightWidth: highlightWidth.fraction(of: length))
            return TransitionDraw(.liquidWipe, record, reach: stage.reach(along: flow) * Double(reach))
        }
    }

    @MemberwiseInit(.public) public struct Crosswarp: PairedTransition {
        public var edge: SwiftUI.Edge = .leading
        public var compression: CGFloat = 0.35
        public var curvature: CGFloat = 0.15
        public var feather: WipeWidth = .fraction(0.09)

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let flow = stage.flow(toward: edge.opposite)
            let length = stage.length(along: flow)
            let record = CrosswarpRecord(
                flow: flow, compression: min(transitionProgress(compression), Float(1).nextDown), curvature: positive(curvature), feather: feather.fraction(of: length),
                pixel: max(Float.ulpOfOne, Float(1.5 * stage.context.pixelLength / max(1, length))))
            return TransitionDraw(.crosswarp, record, reach: stage.reach(along: flow) * stage.extent)
        }
    }

    @MemberwiseInit(.public) public struct RadialSweep: PairedTransition {
        public var feather: CGFloat = 0.06
        public var center: UnitPoint = .center
        public var start: Angle = .degrees(-180)
        public var clockwise: Bool = true

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let turn = Turn(about: center.normalized, over: stage.extent, from: start, clockwise: clockwise)
            return TransitionDraw(.radialSweep, RadialSweepRecord(center: center.normalized, start: turn.start, direction: clockwise ? 1 : -1, feather: positive(feather), span: turn.span))
        }
    }

    @MemberwiseInit(.public) public struct WindDissolve: PairedTransition {
        public var edge: SwiftUI.Edge = .leading
        public var distance: CGFloat = 18
        public var grain: CGSize = CGSize(width: 2, height: 2)
        public var feather: CGFloat = 0.08
        public var seed: UInt32 = 37
        public var edgeNoise: CGFloat = 0.3

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let flow = stage.flow(toward: edge.opposite)
            let size = SIMD2(positive(grain.width), positive(grain.height))
            let turned = flow.y == 0 ? size : SIMD2(size.y, size.x)
            let record = WindDissolveRecord(
                flow: flow, grain: simd_clamp(turned, SIMD2(repeating: Float(stage.context.pixelLength)), SIMD2<Float>(stage.extent)), reach: positive(distance), noise: transitionProgress(edgeNoise),
                feather: positive(feather), seed: seed)
            return TransitionDraw(.windDissolve, record, reach: stage.reach(along: flow) * (Double(record.reach) * stage.progress))
        }
    }

    @MemberwiseInit(.public) public struct GeometricGrid: PairedTransition {
        public var cellSize: CGFloat = 24
        public var stagger: CGFloat = 0.4
        public var feather: CGFloat = 0.04
        public var order: Map = .direction(.degrees(45))
        public var power: Float = 1
        public var inverted: Bool = false

        public var drivers: EffectDriver { order.drivers }
        public var readsPicture: Bool { order.shape?.readsPicture == true }

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let record = GeometricGridRecord(
                order: stage.record(of: order), cell: max(Float(stage.context.pixelLength), positive(cellSize)), stagger: positive(stagger), feather: positive(feather), power: min(max(1, power), 16),
                inverted: inverted ? 1 : 0)
            return TransitionDraw(.geometricGrid, record, order: order)
        }
    }

    @MemberwiseInit(.public) public struct FluidDust: PairedTransition {
        public var edge: SwiftUI.Edge = .bottom
        public var drift: CGFloat = 32
        public var frequency: CGFloat = 5
        public var seed: UInt32 = 91
        public var edgeNoise: CGFloat = 0.85
        public var feather: CGFloat = 0.1

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let record = FluidDustRecord(
                flow: stage.flow(toward: edge.opposite), drift: positive(drift), noise: transitionProgress(edgeNoise), feather: positive(feather), frequency: positive(frequency), seed: seed)
            return TransitionDraw(.fluidDust, record, reach: SIMD2(repeating: Double(record.drift) * stage.progress))
        }
    }

    // --- [FOLDS]

    @MemberwiseInit(.public) public struct ContainerMorph: PairedTransition {
        public var from: CGRect
        public var to: CGRect
        public var fromRadius: CGFloat = 12
        public var toRadius: CGFloat = 20
        public var overlap: CGFloat = 0.65
        public var shadow: Color = .clear
        public var shadowFeather: CGFloat = 8

        public var authoredColors: Set<Color> { [shadow] }

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let extent = stage.extent
            let share = { (rect: CGRect) in SIMD4(Float(rect.minX / extent.x), Float(rect.minY / extent.y), Float(rect.width / extent.x), Float(rect.height / extent.y)) }
            let record = ContainerMorphRecord(
                fromRect: share(from), toRect: share(to), shadow: stage.context.resolveLinearSRGB(shadow), fromRadius: positive(fromRadius), toRadius: positive(toRadius),
                overlap: transitionProgress(overlap), pixelLength: Float(stage.context.pixelLength), shadowFeather: positive(shadowFeather))
            return TransitionDraw(.containerMorph, record, reach: extent)
        }
    }

    @MemberwiseInit(.public) public struct PageCurl: PairedTransition {
        public var corner: Corner = .bottomTrailing
        public var radius: CGFloat = 28
        public var back: Color = .white.opacity(0.7)
        public var shadow: CGFloat = 0.35
        public var shade: CGFloat = 0.56
        public var material: Material = Material()

        public var authoredColors: Set<Color> { [back, material.light.color] }

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let bend = max(0.5, positive(radius))
            let record = PageCurlRecord(
                back: stage.context.resolveLinearSRGB(back), corner: corner.position(isRTL: stage.context.isRTL).normalized, radius: bend, shadow: transitionProgress(shadow),
                material: material.record(ambient: transitionProgress(shade), context: stage.context))
            let reach: SIMD2<Double> = stage.extent * (Double(bend) * .pi / simd_length(stage.extent))
            return TransitionDraw(.pageCurl, record, reach: reach)
        }
    }

    @MemberwiseInit(.public) public struct TileFlip: PairedTransition {
        public var columns: Int = 8
        public var rows: Int? = nil
        public var axis: Angle = .zero
        public var delay: Map = .direction(.degrees(35))
        public var delayAmount: CGFloat = 0.35
        public var perspective: CGFloat = 0.35
        public var ground: Color = .clear
        public var shade: CGFloat = 0.65
        public var material: Material = Material()

        public var drivers: EffectDriver { delay.drivers }
        public var readsPicture: Bool { delay.shape?.readsPicture == true }
        public var authoredColors: Set<Color> { [ground, material.light.color] }

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let across = min(max(columns, 1), 512)
            let down = min(max(rows ?? Int((Double(across) * min(stage.extent.y / stage.extent.x, 512)).rounded()), 1), 512)
            let count = SIMD2(Double(across), Double(down))
            let record = TileFlipRecord(
                ground: stage.ink(ground, drawnBy: .leaving), map: stage.record(of: delay), count: SIMD2<Float>(count), angle: Float(axis.radians), perspective: positive(perspective),
                delay: min(0.95, transitionProgress(delayAmount)), material: material.record(ambient: transitionProgress(shade), context: stage.context))
            return TransitionDraw(.tileFlip, record, reach: stage.extent / count, order: delay)
        }
    }

    @MemberwiseInit(.public) public struct PanelFold: PairedTransition {
        public var folds: Int = 6
        public var axis: Angle = .zero
        public var depth: CGFloat = 0.35
        public var shade: CGFloat = 0.45
        public var material: Material = Material()

        public var authoredColors: Set<Color> { [material.light.color] }

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let count = min(max(folds, 1), 128)
            let direction = SIMD2(abs(cos(axis.radians)), abs(sin(axis.radians)))
            let surface = material.record(ambient: 1 - transitionProgress(shade), context: stage.context)
            let record = PanelFoldRecord(folds: Float(count), angle: Float(axis.radians), depth: positive(depth), material: surface)
            let reach: SIMD2<Double> = direction * stage.extent * (direction.sum() / Double(count))
            return TransitionDraw(.panelFold, record, reach: reach)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension Transition where Self == ImageTransition.LinearCrossfade { public static var linearCrossfade: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.DisplaceCrossfade { public static var displaceCrossfade: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.CrossZoom { public static var crossZoom: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.WhipPan { public static var whipPan: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.Genie { public static var genie: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.Swirl { public static var swirl: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.Pixelate { public static var pixelate: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.LiquidWipe { public static var liquidWipe: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.Crosswarp { public static var crosswarp: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.RadialSweep { public static var radialSweep: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.WindDissolve { public static var windDissolve: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.GeometricGrid { public static var geometricGrid: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.FluidDust { public static var fluidDust: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.PageCurl { public static var pageCurl: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.TileFlip { public static var tileFlip: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.PanelFold { public static var panelFold: Self { Self() } }
nonisolated extension Transition where Self == ImageTransition.MapWipe {
    public static var burnThrough: Self {
        Self(
            map: .coverage(.clouds(scale: 0.16, octaves: 4, seed: 19), along: .degrees(28), influence: 0.55), softness: 0.015,
            edge: ImageTransition.Edge(width: 0.042, leading: Color(red: 1, green: 0.46, blue: 0.06), trailing: Color(red: 0.14, green: 0.04, blue: 0.01)))
    }
    public static var glassWipe: Self {
        Self(
            map: .coverage(.clusters(spacing: 0.18, size: 0.09, share: 0.75), influence: 0.18), softness: 0.045,
            edge: ImageTransition.Edge(width: 0.055, leading: .white.opacity(0.25), trailing: .clear, refraction: 9))
    }
}

private func positive(_ value: CGFloat) -> Float { Float(value).isFinite ? max(0, Float(value)) : 0 }

extension UnitPoint { fileprivate var normalized: SIMD2<Float> { SIMD2(transitionProgress(x), transitionProgress(y)) } }

// --- [MAPS]

private struct Turn {
    let start: Float
    let span: Float

    init(about center: SIMD2<Float>, over extent: SIMD2<Double>, from stated: Angle, clockwise: Bool = true) {
        let center = SIMD2<Double>(center) * extent
        let corners: [Double] = [SIMD2(0, 0), SIMD2(extent.x, 0), extent, SIMD2(0, extent.y)].filter { corner in corner != center }.map { corner in atan2(corner.y - center.y, corner.x - center.x) }
            .sorted()
        let gaps = zip(corners, corners.dropFirst() + corners.prefix(1).map { first in first + 2 * .pi }).map { near, far in (near: near, far: far) }
        let isInside = center.x > 0 && center.x < extent.x && center.y > 0 && center.y < extent.y
        let margin = 1e-4
        switch gaps.max(by: { first, second in first.far - first.near < second.far - second.near }) {
        case let hidden? where !isInside:
            start = Float(clockwise ? hidden.far - margin : hidden.near + margin)
            span = Float(2 * .pi - (hidden.far - hidden.near) + 2 * margin)
        case nil, .some:
            start = stated.radians.isFinite ? Float(stated.radians.truncatingRemainder(dividingBy: 2 * .pi)) : 0
            span = 2 * .pi
        }
    }
}

extension ImageTransition.Map {
    internal func record(at time: Double, over extent: SIMD2<Double>) -> TransitionMap {
        switch self {
        case .coverage(let coverage, let angle, let influence):
            TransitionMap(coverage: coverage.record(at: time), origin: .zero, angle: Float(angle.radians), frequency: 0, kind: .coverage, seed: 0, influence: transitionProgress(influence))
        case .direction(let angle): TransitionMap(coverage: CoverageUniforms(), origin: .zero, angle: Float(angle.radians), frequency: 0, kind: .direction, seed: 0, influence: 0)
        case .radial(let center): TransitionMap(coverage: CoverageUniforms(), origin: center.normalized, angle: 0, frequency: 0, kind: .radial, seed: 0, influence: 0)
        case .clock(let center, let start):
            {
                let turn = Turn(about: center.normalized, over: extent, from: start)
                return TransitionMap(coverage: CoverageUniforms(), origin: center.normalized, angle: turn.start, frequency: turn.span, kind: .clock, seed: 0, influence: 0)
            }()
        case .blinds(let count, let angle, let stagger):
            TransitionMap(coverage: CoverageUniforms(), origin: .zero, angle: Float(angle.radians), frequency: Float(max(1, count)), kind: .blinds, seed: 0, influence: positive(stagger))
        case .grid(let count): TransitionMap(coverage: CoverageUniforms(), origin: .zero, angle: 0, frequency: Float(max(1, count)), kind: .grid, seed: 0, influence: 0)
        case .noise(let frequency, let seed): TransitionMap(coverage: CoverageUniforms(), origin: .zero, angle: 0, frequency: Float(max(0.01, frequency)), kind: .noise, seed: seed, influence: 0)
        case .sampled: .sampled
        }
    }

    internal var shape: Coverage? { self.coverage?.0 }

    fileprivate var drivers: EffectDriver { shape?.drivers ?? [] }
}

extension TransitionMap { internal static let sampled = Self(coverage: CoverageUniforms(), origin: .zero, angle: 0, frequency: 0, kind: .sampled, seed: 0, influence: 0) }
