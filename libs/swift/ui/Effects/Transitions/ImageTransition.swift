public import CasePaths
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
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

        fileprivate func parameters(exposing share: Double) -> ShutterParameters {
            let length = interval.upperBound - interval.lowerBound
            var shutter = ShutterParameters()
            (shutter.interval, shutter.exposure) = (1, Float(share) * length)
            (shutter.opening, shutter.closing) = (taper / 2, taper / 2)
            shutter.phase = length > 0 ? (interval.upperBound + interval.lowerBound) / (2 * length) : 0
            return shutter
        }
    }

    public struct Material: Equatable, Sendable {
        public let light: MaterialLighting.Light
        public let roughness: Float
        public let occlusion: Float
        public let refractiveIndex: Float

        public init(light: MaterialLighting.Light = .key, roughness: Float = 0.48, occlusion: Float = 0.24, refractiveIndex: Float = 1.5) {
            self.refractiveIndex = min(max(refractiveIndex, 1), 3)
            self.light = light
            self.roughness = min(max(roughness, 0.05), 1)
            self.occlusion = min(max(occlusion, 0), 1)
        }

        fileprivate func record(ambient: Float, context: EffectContext) -> TransitionLight {
            let lamp = light.record(in: context)
            return TransitionLight(direction: lamp.direction, color: lamp.color, ambient: ambient, roughness: roughness, ior: refractiveIndex, shadow: occlusion)
        }
    }

    // --- [MOTION]

    @MemberwiseInit(.public) public struct LinearCrossfade: PairedTransition {
        public var highlightWeight: CGFloat = 0

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let lag = positive(highlightWeight) / (1 + positive(highlightWeight))
            return TransitionDraw { (record: inout OrderTransition) in
                record.order.coverage = Coverage.light(1...1, softness: 1).record(at: stage.context.time)
                record.order.influence = lag > 0 ? 1 : 0
                record.trailing.duration = 1 - lag
            }
        }
    }

    @MemberwiseInit(.public) public struct DisplaceCrossfade: PairedTransition {
        public var displacement: Displacement = .noise()
        public var strength: CGFloat = 24
        public var angle: Angle = .zero

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let shift = positive(strength)
            let (grid, blur): (TransitionFieldGrid?, CGFloat) =
                switch displacement {
                case .noise: (nil, 0)
                case .luminance(let radius): (nil, max(1, radius))
                case .sampled(let grid): (grid, 0)
                }
            return TransitionDraw(reach: SIMD2(repeating: Double(shift) * 2.squareRoot() + Double(blur)), grid: grid, readsField: true) { (record: inout OrderTransition) in
                record.trailing.duration = 1
                record.flow.angle = Float(angle.radians)
                switch displacement {
                case _ where stage.readsField: record.flow.sampled = shift
                case .noise(let frequency, let seed):
                    record.frame.seed = seed
                    (record.flow.turbulence, record.flow.eddies) = (shift, positive(max(0.1, frequency)))
                case .luminance: (record.flow.gradient, record.flow.gradientWidth) = (shift, positive(blur))
                case .sampled: record.flow.sampled = shift
                }
            }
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
            let stops = 2 * log2(1 + Double(positive(strength)))
            let share = stops > 0 ? Double(positive(blur)) * (1 - exp2(-stops / 2)) / (stops * log(2)) : 0
            return TransitionDraw(reach: stage.extent, footprint: exp2(CGFloat(stops) / 2)) { (record: inout CameraTransition) in
                (record.frame.seed, record.frame.taps) = (seed, stage.taps(taps))
                record.frame.shutter = shutter.parameters(exposing: share)
                (record.center, record.zoom, record.dissolve) = (center.normalized, Float(stops), 1)
            }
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
            let radians = angle.radians.isFinite ? angle.radians : 0
            let travel = Double(positive(abs(distance)))
            return TransitionDraw(reach: simd_min(stage.extent, SIMD2(repeating: travel)), footprint: 1) { (record: inout CameraTransition) in
                (record.frame.seed, record.frame.taps) = (seed, stage.taps(taps))
                record.frame.shutter = shutter.parameters(exposing: 1.5 * Double(positive(blur)))
                record.travel = SIMD2<Float>(SIMD2(cos(radians), sin(radians)) * travel / stage.extent)
                record.dissolve = 1
            }
        }
    }

    @MemberwiseInit(.public) public struct Genie: PairedTransition {
        public var toward: SwiftUI.Edge = .bottom
        public var at: CGFloat = 0.5
        public var pinch: CGFloat = 0.92
        public var lift: CGFloat = 0.85

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let quarter: UInt32 =
                switch toward.physical(in: stage.context.isRTL ? .rightToLeft : .leftToRight) {
                case .bottom: 0
                case .leading: 1
                case .top: 2
                case .trailing: 3
                }
            return TransitionDraw(reach: stage.extent) { (record: inout GenieTransition) in
                record.target = transitionProgress(at)
                record.pinch = min(transitionProgress(pinch), Float(1).nextDown)
                record.lift = min(transitionProgress(lift), Float(1).nextDown)
                record.edge = quarter
            }
        }
    }

    @MemberwiseInit(.public) public struct Swirl: PairedTransition {
        public var radius: CGFloat = 0.75
        public var angle: Angle = .radians(8)
        public var center: UnitPoint = .center
        public var falloff: Float = 2

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let support = 2 * Double(stage.side * positive(radius))
            return TransitionDraw(reach: simd_min(stage.extent, SIMD2(repeating: support))) { (record: inout OrderTransition) in
                record.trailing.duration = 1
                (record.flow.center, record.flow.radius) = (center.normalized, positive(radius))
                record.flow.turn = Float(angle.radians).isFinite ? Float(angle.radians) : 0
                record.flow.falloff = falloff.isFinite ? max(falloff, 0.1) : 2
            }
        }
    }

    @MemberwiseInit(.public) public struct Pixelate: PairedTransition {
        public var maxBlockSize: CGFloat = 42
        public var steps: Int? = nil

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let envelope = 4 * stage.progress * (1 - stage.progress)
            let share = steps.map { count in (envelope * Double(max(1, count))).rounded(.up) / Double(max(1, count)) } ?? envelope
            let block = envelope > 0 ? positive(maxBlockSize) * Float(share / envelope) : positive(maxBlockSize)
            return TransitionDraw(reach: SIMD2(repeating: Double(block) / 2), footprint: CGFloat(Double(block) * envelope)) { (record: inout CameraTransition) in
                record.mosaic = block
                record.dissolve = 1
            }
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
            return TransitionDraw(reach: SIMD2(repeating: Double(refraction)), order: map) { (record: inout OrderTransition) in
                record.frame.seed = map.seed
                record.order = stage.record(of: map)
                record.order.inverted = inverted ? 1 : 0
                record.change(over: positive(softness), band: max(0, positive(edge?.width ?? 0) - positive(softness)), refraction: refraction)
                record.trailing.emission = stage.ink(edge?.leading, drawnBy: .arriving).weighted
                record.leading.emission = stage.ink(edge?.trailing, drawnBy: .arriving).weighted
            }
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
            let bend = band > 0 ? positive(refraction) : 0
            return TransitionDraw(reach: SIMD2(repeating: Double(bend))) { (record: inout OrderTransition) in
                record.frame.seed = seed
                record.order = .linear(atan2(flow.y, flow.x)) { order in
                    order.roughness = transitionProgress(amplitude)
                    order.grain = positive(frequency)
                    order.smoothness = 1
                }
                record.change(over: feather.fraction(of: length), band: max(band, highlightWidth.fraction(of: length)), refraction: bend)
                record.trailing.emission = stage.context.resolveLinearSRGB(highlight).weighted
            }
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
            let across = flow.y == 0 ? stage.extent.y : stage.extent.x
            let tilt = atan(positive(curvature) * Float(Double(length) / across))
            return TransitionDraw(reach: stage.reach(along: flow) * stage.extent) { (record: inout OrderTransition) in
                record.order = .linear(atan2(flow.y, flow.x) - tilt)
                record.change(over: feather.fraction(of: length))
                record.flow.drift = -flow * (transitionProgress(compression) * Float(length))
            }
        }
    }

    @MemberwiseInit(.public) public struct RadialSweep: PairedTransition {
        public var feather: CGFloat = 0.06
        public var center: UnitPoint = .center
        public var start: Angle = .degrees(-180)
        public var clockwise: Bool = true

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let turn = Turn(about: center.normalized, over: stage.extent, from: start, clockwise: clockwise)
            return TransitionDraw { (record: inout OrderTransition) in
                record.order.center = center.normalized
                record.order.angle = turn.start
                record.order.winding = clockwise ? 1 : -1
                record.change(over: positive(feather))
            }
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
            let cell = max(Float(stage.context.pixelLength), positive(min(grain.width, grain.height)))
            return TransitionDraw(reach: stage.reach(along: flow) * Double(positive(distance))) { (record: inout OrderTransition) in
                record.frame.seed = seed
                record.order = .linear(atan2(flow.y, flow.x))
                record.order.scatter = transitionProgress(edgeNoise)
                record.order.cell = cell / stage.side
                record.order.stretch = positive(max(grain.width, grain.height)) / cell
                record.change(over: positive(feather))
                record.flow.drift = flow * positive(distance)
            }
        }
    }

    @MemberwiseInit(.public) public struct GeometricGrid: PairedTransition {
        public var cellSize: CGFloat = 24
        public var stagger: CGFloat = 0.4
        public var feather: CGFloat = 0.04
        public var order: Map = .direction(.degrees(45))
        public var inverted: Bool = false

        public var drivers: EffectDriver { order.drivers }
        public var readsPicture: Bool { order.shape?.readsPicture == true }

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let spread = 1 + positive(stagger)
            return TransitionDraw(order: order) { (record: inout OrderTransition) in
                record.frame.seed = order.seed
                record.order = stage.record(of: order)
                record.order.cell = max(Float(stage.context.pixelLength), positive(cellSize)) / stage.side
                record.order.cellCorners = 4
                record.order.cellAngle = .pi / 4
                record.order.growth = -1 / spread
                record.order.inverted = inverted ? 1 : 0
                record.change(over: positive(feather) / spread)
            }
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
            let flow = stage.flow(toward: edge.opposite)
            return TransitionDraw(reach: SIMD2(repeating: Double(positive(drift)))) { (record: inout OrderTransition) in
                record.frame.seed = seed
                record.order = .linear(atan2(flow.y, flow.x))
                (record.order.roughness, record.order.grain) = (transitionProgress(edgeNoise), positive(frequency))
                record.change(over: positive(feather))
                (record.flow.turbulence, record.flow.eddies) = (positive(drift), positive(frequency))
            }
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
            return TransitionDraw(reach: extent) { (record: inout ContainerTransition) in
                record.frame.fit = .covering
                (record.fromRect, record.toRect) = (share(from), share(to))
                record.shadow = stage.context.resolveLinearSRGB(shadow)
                (record.fromRadius, record.toRadius) = (positive(fromRadius), positive(toRadius))
                (record.dissolve, record.shadowFeather) = (transitionProgress(overlap), positive(shadowFeather))
            }
        }
    }

    @MemberwiseInit(.public) public struct PageCurl: PairedTransition {
        public var corner: Corner = .bottomTrailing
        public var radius: CGFloat = 28
        public var back: Color = .white.opacity(0.7)
        public var shadow: CGFloat = 0.35
        public var shade: CGFloat = 0.56
        public var perspective: CGFloat = 0
        public var material: Material = Material()

        public var authoredColors: Set<Color> { [back, material.light.color] }

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            TransitionDraw(reach: stage.extent) { (record: inout PageTransition) in
                record.light = material.record(ambient: transitionProgress(shade), context: stage.context)
                record.light.shadow = transitionProgress(shadow)
                record.back = stage.context.resolveLinearSRGB(back)
                record.corner = corner.position(isRTL: stage.context.isRTL).normalized
                record.radius = max(0.5, positive(radius)) / stage.side
                record.perspective = transitionProgress(perspective)
            }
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
        public var thickness: CGFloat = 0
        public var lift: CGFloat = 0
        public var recede: CGFloat = 0
        public var material: Material = Material()

        public var drivers: EffectDriver { delay.drivers }
        public var readsPicture: Bool { delay.shape?.readsPicture == true }
        public var authoredColors: Set<Color> { [ground, material.light.color] }

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            let across = min(max(columns, 1), 512)
            let down = min(max(rows ?? Int((Double(across) * min(stage.extent.y / stage.extent.x, 512)).rounded()), 1), 512)
            return TransitionDraw(reach: stage.extent, order: delay) { (record: inout PrismTransition) in
                record.frame.seed = delay.seed
                record.order = stage.record(of: delay)
                record.light = material.record(ambient: transitionProgress(shade), context: stage.context)
                record.ground = stage.ink(ground, drawnBy: .leaving)
                record.count = SIMD2(Float(across), Float(down))
                (record.angle, record.turn) = (Float(axis.radians), .pi)
                (record.perspective, record.stagger) = (transitionProgress(perspective), min(0.95, transitionProgress(delayAmount)))
                (record.thickness, record.lift, record.recede) = (transitionProgress(thickness), transitionProgress(lift), transitionProgress(recede))
            }
        }
    }

    @MemberwiseInit(.public) public struct PanelFold: PairedTransition {
        public var folds: Int = 6
        public var axis: Angle = .zero
        public var depth: CGFloat = 0.35
        public var shade: CGFloat = 0.45
        public var swing: CGFloat = 0
        public var thickness: CGFloat = 0
        public var recede: CGFloat = 0
        public var material: Material = Material()

        public var authoredColors: Set<Color> { [material.light.color] }

        public func draw(in stage: TransitionStage) -> TransitionDraw {
            TransitionDraw(reach: stage.extent) { (record: inout PanelTransition) in
                record.light = material.record(ambient: 1 - transitionProgress(shade), context: stage.context)
                record.angle = Float(axis.radians)
                record.count = Float(min(max(folds, 1), 64))
                record.perspective = transitionProgress(depth)
                (record.swing, record.thickness, record.recede) = (transitionProgress(swing), transitionProgress(thickness), transitionProgress(recede))
            }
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

    init(about center: SIMD2<Float>, over extent: SIMD2<Double>, from stated: Angle, clockwise: Bool = true) {
        let center = SIMD2<Double>(center) * extent
        let corners: [Double] = [SIMD2(0, 0), SIMD2(extent.x, 0), extent, SIMD2(0, extent.y)].filter { corner in corner != center }.map { corner in atan2(corner.y - center.y, corner.x - center.x) }
            .sorted()
        let gaps = zip(corners, corners.dropFirst() + corners.prefix(1).map { first in first + 2 * .pi }).map { near, far in (near: near, far: far) }
        let isInside = center.x > 0 && center.x < extent.x && center.y > 0 && center.y < extent.y
        let margin = 1e-4
        switch gaps.max(by: { first, second in first.far - first.near < second.far - second.near }) {
        case let hidden? where !isInside: start = Float(clockwise ? hidden.far - margin : hidden.near + margin)
        case nil, .some: start = stated.radians.isFinite ? Float(stated.radians.truncatingRemainder(dividingBy: 2 * .pi)) : 0
        }
    }
}

extension ImageTransition.Map {
    internal func record(at time: Double, over extent: SIMD2<Double>) -> OrderUniforms {
        switch self {
        case .coverage(let coverage, let angle, let influence):
            .linear(Float(angle.radians)) { order in
                order.coverage = coverage.record(at: time)
                order.influence = transitionProgress(influence)
            }
        case .direction(let angle): .linear(Float(angle.radians))
        case .radial(let center): OrderUniforms { order in order.center = center.normalized }
        case .clock(let center, let start):
            OrderUniforms { order in
                order.center = center.normalized
                order.angle = Turn(about: center.normalized, over: extent, from: start).start
                order.winding = 1
            }
        case .blinds(let count, let angle, let stagger):
            .linear(Float(angle.radians)) { order in
                order.repeats = Float(min(max(1, count), 256))
                order.scatter = transitionProgress(stagger)
            }
        case .grid(let count):
            OrderUniforms { order in
                order.cell = 1 / Float(max(1, count))
                order.growth = 1
            }
        case .noise(let frequency, _):
            OrderUniforms { order in
                order.roughness = 1
                order.grain = Float(max(0.1, frequency))
            }
        case .sampled: .sampled
        }
    }

    internal var shape: Coverage? { self.coverage?.0 }

    fileprivate var seed: UInt32 { self.noise?.seed ?? 0 }

    fileprivate var drivers: EffectDriver { shape?.drivers ?? [] }
}

extension OrderUniforms {
    internal static let sampled = Self { order in order.influence = 1 }

    fileprivate init(_ fill: (inout Self) -> Void) {
        self.init()
        fill(&self)
    }

    fileprivate static func linear(_ angle: Float, _ fill: (inout Self) -> Void = { _ in }) -> Self {
        Self { order in
            order.center = SIMD2(repeating: 0.5)
            order.corners = 1
            order.angle = angle
            fill(&order)
        }
    }
}

extension OrderTransition {
    fileprivate mutating func change(over feather: Float, band: Float = 0, refraction: Float = 0) {
        let span = 1 + 2 * (feather + band)
        (leading.duration, leading.ahead, leading.refraction) = (2 * feather / span, band / span, refraction)
        (trailing.duration, trailing.behind, trailing.refraction) = (leading.duration, leading.ahead, -refraction)
    }
}

extension SIMD4<Float> { fileprivate var weighted: Self { Self(x * w, y * w, z * w, w) } }
