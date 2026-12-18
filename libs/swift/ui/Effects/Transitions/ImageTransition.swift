public import CoreGraphics
internal import EffectsLayout
public import Foundation
public import Interface
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency internal import QuartzCore
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private protocol TransitionRecord: Sendable { static var name: String { get } }

extension LiquidWipe: TransitionRecord { fileprivate static var name: String { "liquid_wipe" } }
extension GenieWarp: TransitionRecord { fileprivate static var name: String { "genie_warp" } }
extension Crosswarp: TransitionRecord { fileprivate static var name: String { "crosswarp" } }
extension Swirl: TransitionRecord { fileprivate static var name: String { "swirl" } }
extension Pixelate: TransitionRecord { fileprivate static var name: String { "pixelate" } }
extension RadialSweep: TransitionRecord { fileprivate static var name: String { "radial_sweep" } }
extension WindDissolve: TransitionRecord { fileprivate static var name: String { "wind_dissolve" } }
extension GeometricGrid: TransitionRecord { fileprivate static var name: String { "geometric_grid" } }
extension FluidDust: TransitionRecord { fileprivate static var name: String { "fluid_dust" } }
extension LinearCrossfade: TransitionRecord { fileprivate static var name: String { "linear_crossfade" } }
extension MapWipe: TransitionRecord { fileprivate static var name: String { "map_wipe" } }
extension ContainerMorph: TransitionRecord { fileprivate static var name: String { "container_morph" } }
extension DisplaceCrossfade: TransitionRecord { fileprivate static var name: String { "displace_crossfade" } }
extension CrossZoom: TransitionRecord { fileprivate static var name: String { "cross_zoom" } }
extension WhipPan: TransitionRecord { fileprivate static var name: String { "whip_pan" } }
extension PageCurl: TransitionRecord { fileprivate static var name: String { "page_curl" } }
extension TileFlip: TransitionRecord { fileprivate static var name: String { "tile_flip" } }
extension PanelFold: TransitionRecord { fileprivate static var name: String { "panel_fold" } }
extension BokehDissolve: TransitionRecord { fileprivate static var name: String { "bokeh_dissolve" } }
extension FlowMorph: TransitionRecord { fileprivate static var name: String { "flow_morph" } }
extension DepthPush: TransitionRecord { fileprivate static var name: String { "depth_push" } }

// --- [MODELS] --------------------------------------------------------------------------

public struct TransitionFieldGrid: Equatable, Sendable {
    public let columns: Int
    public let rows: Int
    fileprivate let values: [Float]

    public init?(columns: Int, rows: Int, vectors: [SIMD2<Float>]) {
        switch (columns, rows) {
        case (1..., 1...) where rows == vectors.count / columns && vectors.count.isMultiple(of: columns) && vectors.count <= Int(Int32.max / 2):
            self.columns = columns
            self.rows = rows
            self.values = vectors.flatMap { vector in [vector.x.isFinite ? vector.x : 0, vector.y.isFinite ? vector.y : 0] }
        default: return nil
        }
    }

    public init?(columns: Int, rows: Int, values: [Float]) { self.init(columns: columns, rows: rows, vectors: values.map { SIMD2($0, 0) }) }

    fileprivate func texture(on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: columns, height: rows, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let texture = try device.texture(descriptor)
        values.withUnsafeBytes { bytes in
            switch bytes.baseAddress {
            case let address?: unsafe texture.replace(region: MTLRegionMake2D(0, 0, columns, rows), mipmapLevel: 0, withBytes: address, bytesPerRow: columns * MemoryLayout<SIMD2<Float>>.stride)
            case nil: ()
            }
        }
        return texture
    }
}

public enum ImageTransition: Equatable, Sendable {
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

    case liquidWipe(
        edge: SwiftUI.Edge = .leading, amplitude: CGFloat = 0.06, refraction: CGFloat = 8, feather: WipeWidth = .fraction(0.04), meniscus: WipeWidth = .fraction(1.0 / 24.0), frequency: CGFloat = 6,
        seed: UInt32 = 71)
    case genie(targetX: CGFloat = 0.5, pinch: CGFloat = 0.92, lift: CGFloat = 0.85)
    case crosswarp(compression: CGFloat = 0.35, curvature: CGFloat = 0.15)
    case swirl(radius: CGFloat = 0.75, angle: Angle = .radians(8))
    case pixelate(maxBlockSize: CGFloat = 42)
    case radialSweep(feather: CGFloat = 0.06)
    case windDissolve(distance: CGFloat = 18, grain: CGFloat = 2, feather: CGFloat = 0.08, seed: UInt32 = 37, edgeNoise: CGFloat = 0.3)
    case geometricGrid(cellSize: CGFloat = 24, stagger: CGFloat = 0.4, feather: CGFloat = 0.04, order: Map = .direction(.degrees(45)))
    case fluidDust(drift: CGFloat = 32, frequency: CGFloat = 5, seed: UInt32 = 91, edgeNoise: CGFloat = 0.85, feather: CGFloat = 0.1)

    public enum Map: Equatable, Sendable {
        case coverage(Coverage, along: Angle = .zero, influence: CGFloat = 0.35)
        case direction(Angle)
        case radial(UnitPoint = .center)
        case clock(center: UnitPoint = .center, start: Angle = .degrees(-90))
        case blinds(count: Int, angle: Angle = .zero)
        case grid(count: Int)
        case noise(frequency: CGFloat = 8, seed: UInt32 = 1)
        case sampled(TransitionFieldGrid)
    }

    public enum Displacement: Equatable, Sendable {
        case noise(frequency: CGFloat = 8, seed: UInt32 = 1)
        case luminance(blurRadius: CGFloat = 4)
        case sampled(TransitionFieldGrid)
    }

    public struct Edge: Equatable, Sendable {
        public let width: CGFloat
        public let leading: Color
        public let trailing: Color
        public let refraction: CGFloat

        public init(width: CGFloat, leading: Color, trailing: Color, refraction: CGFloat = 0) {
            self.width = width
            self.leading = leading
            self.trailing = trailing
            self.refraction = refraction
        }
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

        fileprivate func along(_ travel: Double, taps: UInt32, seed: UInt32) -> TransitionShutter {
            let start = Float(Double(interval.lowerBound) * travel)
            let end = Float(Double(interval.upperBound) * travel)
            let phase = (end - start).isFinite ? SIMD2(start, end) : .zero
            return TransitionShutter(interval: phase, taper: taper, taps: taps, seed: seed)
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

    case linearCrossfade(highlightWeight: CGFloat = 0)
    case mapWipe(Map, softness: CGFloat = 0.04, edge: Edge? = nil, inverted: Bool = false)
    case containerMorph(from: CGRect, to: CGRect, fromRadius: CGFloat = 12, toRadius: CGFloat = 20, overlap: CGFloat = 0.65, shadow: Color = .clear, shadowFeather: CGFloat = 8)
    case displaceCrossfade(Displacement = .noise(), strength: CGFloat = 24, angle: Angle = .zero)
    case crossZoom(center: UnitPoint = .center, strength: CGFloat = 0.65, blur: CGFloat = 1, taps: Int = 14, seed: UInt32 = 1, shutter: Shutter = .init())
    case whipPan(angle: Angle = .zero, distance: CGFloat = 100, blur: CGFloat = 0.28, taps: Int = 16, seed: UInt32 = 1, shutter: Shutter = .init())
    case pageCurl(corner: Corner = .bottomTrailing, radius: CGFloat = 28, back: Color = .white.opacity(0.7), shadow: CGFloat = 0.35, shade: CGFloat = 0.56, material: Material = .init())
    case tileFlip(
        columns: Int = 8, rows: Int? = nil, axis: Angle = .zero, delay: Map = .direction(.degrees(35)), delayAmount: CGFloat = 0.35, perspective: CGFloat = 0.35, ground: Color = .clear,
        shade: CGFloat = 0.65, material: Material = .init())
    case panelFold(folds: Int = 6, axis: Angle = .zero, depth: CGFloat = 0.35, shade: CGFloat = 0.45, material: Material = .init())

    public static let burnThrough = Self.mapWipe(
        .coverage(.clouds(scale: 0.16, octaves: 4, seed: 19), along: .degrees(28), influence: 0.55), softness: 0.015,
        edge: Edge(width: 0.042, leading: Color(red: 1, green: 0.46, blue: 0.06), trailing: Color(red: 0.14, green: 0.04, blue: 0.01)))
    public static let glassWipe = Self.mapWipe(
        .coverage(.clusters(spacing: 0.18, size: 0.09, share: 0.75), influence: 0.18), softness: 0.045, edge: Edge(width: 0.055, leading: .white.opacity(0.25), trailing: .clear, refraction: 9))

    public struct Frame: InlineSurfaceEffect {
        public let transition: ImageTransition
        public let progress: CGFloat
        public let destination: Image?

        public var authoredColors: Set<Color> { transition.authoredColors }
        public var drivers: EffectDriver { transition.order?.drivers ?? [] }

        public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
            transition.pass(in: size, progress: progress, destination: destination, context: context, budget: budget)
        }
    }

    public func frame(at progress: CGFloat, to destination: Image? = nil) -> Frame { Frame(transition: self, progress: progress, destination: destination) }

    var authoredColors: Set<Color> {
        switch self {
        case .mapWipe(_, _, let edge?, _): [edge.leading, edge.trailing]
        case .containerMorph(_, _, _, _, _, let shadow, _): [shadow]
        case .pageCurl(_, _, let back, _, _, let material): [back, material.light.color]
        case .tileFlip(_, _, _, _, _, _, let ground, _, let material): [ground, material.light.color]
        case .panelFold(_, _, _, _, let material): [material.light.color]
        case .linearCrossfade, .mapWipe, .displaceCrossfade, .crossZoom, .whipPan, .liquidWipe, .genie, .crosswarp, .swirl, .pixelate, .radialSweep, .windDissolve, .geometricGrid, .fluidDust: []
        }
    }

    internal func pass(in size: CGSize, progress: CGFloat, destination: Image?, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let transition = budget.prefersTransitionCrossfade ? Self.linearCrossfade() : self
        let resolved = transition.resolve(at: progress, size: size, context: context, budget: budget)
        let grid = resolved.grid.map { grid in Shader.Argument.float2(Float(grid.columns), Float(grid.rows)) } ?? .float2(0, 0)
        let mask = transition.order?.picture?.image
        let image = (destination ?? mask).map { image in [Shader.Argument.image(image)] } ?? []
        let variant = destination != nil ? "image" : mask != nil ? "mask" : "clear"
        func shader(_ record: some TransitionRecord & BitwiseCopyable) -> Shader {
            Shader(
                function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "transition_\(type(of: record).name)_\(variant)"),
                arguments: [.boundingRect, .data(withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) }), .float(transitionProgress(progress)), .floatArray(resolved.grid?.values ?? []), grid]
                    + EffectDraw.destinationColorProbes.map(Shader.Argument.color) + image)
        }
        return destination == nil || mask == nil ? .layer(shader(resolved.record), maxSampleOffset: CGSize(width: resolved.reach.x, height: resolved.reach.y)) : .disabled
    }

    public func encode(
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil, field: (any MTLTexture)? = nil,
        pixels: (source: PixelEncoding?, destination: PixelEncoding?, output: PixelEncoding?) = (nil, nil, nil), context: EffectContext = .idle, budget: EffectBudget = .full
    ) throws(RenderingError) {
        let (transition, field) = budget.prefersTransitionCrossfade ? (Self.linearCrossfade(), nil) : (self, field)
        let frame = TransitionFrame(pixels, progress: transitionProgress(progress), from: source, to: destination, into: output)
        let masked = transition.order?.picture != nil
        try RenderingError.require(!masked || field != nil, .requiredInput)
        let resolved = transition.resolve(at: progress, size: CGSize(width: output.width, height: output.height), context: context, budget: budget, sampled: field != nil && !masked)
        try RenderingError.require(field == nil || transition.readsField, .effectCase)
        let map: (any MTLTexture)? =
            switch (field, resolved.grid) {
            case (let field?, _): field
            case (nil, let grid?): try grid.texture(on: output.device)
            case (nil, nil): nil
            }
        try encodePaired(resolved.record, frame: frame, from: source, to: destination, into: output, graph: &graph, maps: (map, nil, nil), filtering: transition.minifies ? 0 : nil)
    }

    private var order: Coverage? {
        switch self {
        case .mapWipe(.coverage(let coverage, _, _), _, _, _), .geometricGrid(_, _, _, .coverage(let coverage, _, _)), .tileFlip(_, _, _, .coverage(let coverage, _, _), _, _, _, _, _): coverage
        default: nil
        }
    }

    private var readsField: Bool {
        switch self {
        case .mapWipe, .displaceCrossfade, .tileFlip, .geometricGrid: true
        case .linearCrossfade, .containerMorph, .crossZoom, .whipPan, .pageCurl, .panelFold, .liquidWipe, .genie, .crosswarp, .swirl, .pixelate, .radialSweep, .windDissolve, .fluidDust: false
        }
    }

    private var minifies: Bool {
        switch self {
        case .crossZoom, .whipPan: true
        case .linearCrossfade, .mapWipe, .containerMorph, .displaceCrossfade, .pageCurl, .tileFlip, .panelFold, .liquidWipe, .genie, .crosswarp, .swirl, .pixelate, .radialSweep, .windDissolve,
            .geometricGrid, .fluidDust:
            false
        }
    }

    private struct Resolved {
        let record: any TransitionRecord & BitwiseCopyable
        let reach: SIMD2<Double>
        let grid: TransitionFieldGrid?

        init(_ record: some TransitionRecord & BitwiseCopyable, reach: SIMD2<Double> = .zero, grid: TransitionFieldGrid? = nil) {
            self.record = record
            self.reach = reach
            self.grid = grid
        }
    }

    private func resolve(at progress: CGFloat, size: CGSize, context: EffectContext, budget: EffectBudget, sampled: Bool = false) -> Resolved {
        let direction: Float = context.isRTL ? -1 : 1
        func positive(_ value: CGFloat) -> Float { Float(value).isFinite ? max(0, Float(value)) : 0 }
        let p = Double(transitionProgress(progress))
        let extent = SIMD2(Double(max(1, size.width)), Double(max(1, size.height)))
        let taps = { (count: Int) in UInt32(max(1, min(48, Int(Double(min(max(1, count), 48)) * budget.sampleScale)))) }
        let rect = { (value: CGRect) in SIMD4(Float(value.minX / extent.x), Float(value.minY / extent.y), Float(value.width / extent.x), Float(value.height / extent.y)) }

        return switch self {
        case .liquidWipe(let edge, let amplitude, let refraction, let feather, let meniscus, let frequency, let seed):
            {
                let flow: SIMD2<Float> =
                    switch edge {
                    case .bottom: SIMD2(0, -1)
                    case .top: SIMD2(0, 1)
                    case .leading: SIMD2(direction, 0)
                    case .trailing: SIMD2(-direction, 0)
                    }
                let length = flow.y == 0 ? size.width : size.height
                let band = meniscus.fraction(of: length)
                let reach = band > 0 ? positive(refraction) : 0
                let record = LiquidWipe(flow: flow, amplitude: positive(amplitude), reach: reach, feather: feather.fraction(of: length), band: band, frequency: positive(frequency), seed: seed)
                return Resolved(record, reach: SIMD2(Double(abs(flow.x) * reach), Double(abs(flow.y) * reach)))
            }()
        case .genie(let target, let pinch, let lift):
            Resolved(GenieWarp(target: transitionProgress(target), pinch: min(transitionProgress(pinch), Float(1).nextDown), lift: min(transitionProgress(lift), Float(1).nextDown)), reach: extent)
        case .crosswarp(let compression, let curvature):
            Resolved(Crosswarp(direction: direction, compression: min(transitionProgress(compression), Float(1).nextDown), curvature: positive(curvature)), reach: SIMD2(extent.x, 0))
        case .swirl(let radius, let angle): Resolved(Swirl(radius: max(Float.ulpOfOne, positive(radius)), angle: Float(angle.radians).isFinite ? Float(angle.radians) : 0), reach: extent)
        case .pixelate(let block):
            {
                let width = 1 + (max(1, positive(block)) - 1) * Float(sin(.pi * p))
                return Resolved(Pixelate(block: width), reach: SIMD2(repeating: Double(width) / 2))
            }()
        case .radialSweep(let feather): Resolved(RadialSweep(feather: positive(feather)))
        case .windDissolve(let distance, let grain, let feather, let seed, let noise):
            Resolved(
                WindDissolve(
                    direction: direction, reach: positive(distance), grain: max(Float(context.pixelLength), positive(grain)), noise: transitionProgress(noise), feather: positive(feather), seed: seed),
                reach: SIMD2(Double(positive(distance)) * p, 0))
        case .geometricGrid(let cell, let stagger, let feather, let order):
            Resolved(
                GeometricGrid(
                    order: sampled ? .sampled : order.record(at: context.time), cell: max(Float(context.pixelLength), positive(cell)), stagger: positive(stagger), feather: positive(feather)),
                reach: SIMD2(repeating: Double(positive(cell))), grid: order.grid)
        case .fluidDust(let drift, let frequency, let seed, let noise, let feather):
            Resolved(
                FluidDust(drift: positive(drift), noise: transitionProgress(noise), feather: positive(feather), frequency: positive(frequency), seed: seed),
                reach: SIMD2(repeating: Double(positive(drift)) * p))
        case .linearCrossfade(let weight): Resolved(LinearCrossfade(highlightWeight: positive(weight)))
        case .mapWipe(let map, let softness, let edge, let inverted):
            Resolved(
                MapWipe(
                    leading: edge.map { edge in context.resolveLinearSRGB(edge.leading) } ?? .zero, trailing: edge.map { edge in context.resolveLinearSRGB(edge.trailing) } ?? .zero,
                    map: sampled ? .sampled : map.record(at: context.time), softness: Float(max(0, softness)), edge: edge.map { edge in Float(max(0, edge.width)) } ?? 0, inverted: inverted ? 1 : 0,
                    refraction: positive(edge?.refraction ?? 0)), reach: SIMD2(repeating: Double(positive(edge?.refraction ?? 0))), grid: map.grid)
        case .containerMorph(let from, let to, let fromRadius, let toRadius, let overlap, let shadow, let feather):
            Resolved(
                ContainerMorph(
                    fromRect: rect(from), toRect: rect(to), shadow: context.resolveLinearSRGB(shadow), fromRadius: Float(max(0, fromRadius)), toRadius: Float(max(0, toRadius)),
                    overlap: transitionProgress(overlap), pixelLength: Float(context.pixelLength), shadowFeather: Float(max(0, feather))), reach: extent)
        case .displaceCrossfade(let displacement, let strength, let angle):
            {
                let shift = max(0, strength) * budget.sampleScale
                let (kind, grid, frequency, seed, blur): (TransitionDisplacement, TransitionFieldGrid?, CGFloat, UInt32, CGFloat) =
                    switch displacement {
                    case .noise(let frequency, let seed): (.noise, nil, max(0.01, frequency), seed, 0)
                    case .luminance(let radius): (.luminance, nil, 0, 0, max(1, radius))
                    case .sampled(let grid): (.sampled, grid, 0, 0, 0)
                    }
                let record = DisplaceCrossfade(
                    displacement: sampled ? .sampled : kind, reach: Float(shift), angle: Float(angle.radians), frequency: Float(frequency), blurRadius: Float(blur), seed: seed)
                return Resolved(record, reach: SIMD2(repeating: Double(shift) * sqrt(2) * p) + SIMD2(repeating: Double(blur)) * (extent / min(extent.x, extent.y)), grid: grid)
            }()
        case .crossZoom(let center, let strength, let blur, let count, let seed, let shutter):
            {
                let center = center.normalized
                let envelope = sin(.pi * p)
                let zoom = 1 / (1 + Double(positive(strength)) * envelope)
                let exposure = shutter.along((1 - zoom) * Double(positive(blur)) * envelope, taps: taps(count), seed: seed)
                let start = Float(zoom) - 1 + exposure.interval.x
                let end = Float(zoom) - 1 + exposure.interval.y
                let reach = Double(max(abs(start), abs(end))) * extent * SIMD2(Double(max(center.x, 1 - center.x)), Double(max(center.y, 1 - center.y)))
                return Resolved(CrossZoom(center: center, scale: Float(zoom), shutter: exposure), reach: SIMD2(min(extent.x, reach.x), min(extent.y, reach.y)))
            }()
        case .whipPan(let angle, let distance, let blur, let count, let seed, let shutter):
            {
                let velocity = 6 * p * (1 - p)
                let distance = positive(abs(distance))
                let radians = Float(angle.radians)
                let rotation = radians.isFinite ? radians : 0
                let exposure = shutter.along(Double(positive(blur)) * velocity, taps: taps(count), seed: seed)
                let start = p + Double(exposure.interval.x)
                let end = p + Double(exposure.interval.y)
                let span = Double(distance) * max(abs(start), abs(end))
                let reach = SIMD2(min(extent.x, span * abs(cos(Double(rotation)))), min(extent.y, span * abs(sin(Double(rotation)))))
                return Resolved(WhipPan(distance: distance, angle: rotation, shutter: exposure), reach: reach)
            }()
        case .pageCurl(let corner, let radius, let back, let shadow, let shade, let material):
            {
                let radius = max(0.5, Double(radius))
                let record = PageCurl(
                    back: context.resolveLinearSRGB(back), corner: corner.position(isRTL: context.isRTL).normalized, radius: Float(radius), shadow: transitionProgress(shadow),
                    material: material.record(ambient: transitionProgress(shade), context: context))
                return Resolved(record, reach: SIMD2(repeating: radius * .pi) * extent / hypot(extent.x, extent.y))
            }()
        case .tileFlip(let columns, let rows, let axis, let delay, let amount, let perspective, let color, let shade, let material):
            {
                let columns = min(max(columns, 1), 512)
                let rows = min(max(rows ?? Int((CGFloat(columns) * CGFloat(extent.y / extent.x)).rounded()), 1), 512)
                let count = SIMD2(Double(columns), Double(rows))
                let record = TileFlip(
                    ground: context.resolveLinearSRGB(color), map: sampled ? .sampled : delay.record(at: context.time), count: SIMD2<Float>(count), angle: Float(axis.radians),
                    perspective: Float(max(0, perspective)), delay: min(0.95, transitionProgress(amount)), material: material.record(ambient: transitionProgress(shade), context: context))
                return Resolved(record, reach: extent / count, grid: delay.grid)
            }()
        case .panelFold(let folds, let axis, let depth, let shade, let material):
            {
                let folds = min(max(folds, 1), 128)
                let direction = SIMD2(abs(cos(axis.radians)), abs(sin(axis.radians)))
                let surface = material.record(ambient: 1 - transitionProgress(shade), context: context)
                let record = PanelFold(folds: Float(folds), angle: Float(axis.radians), depth: Float(max(0, depth)), material: surface)
                return Resolved(record, reach: direction * (direction.x + direction.y) * extent / Double(folds))
            }()
        }
    }
}

extension ImageTransition.Map {
    fileprivate func record(at time: Double) -> TransitionMap {
        switch self {
        case .coverage(let coverage, let angle, let influence):
            TransitionMap(coverage: coverage.record(at: time), origin: .zero, angle: Float(angle.radians), frequency: 0, kind: .coverage, seed: 0, influence: transitionProgress(influence))
        case .direction(let angle): TransitionMap(coverage: CoverageRecord(), origin: .zero, angle: Float(angle.radians), frequency: 0, kind: .direction, seed: 0, influence: 0)
        case .radial(let center): TransitionMap(coverage: CoverageRecord(), origin: center.normalized, angle: 0, frequency: 0, kind: .radial, seed: 0, influence: 0)
        case .clock(let center, let start): TransitionMap(coverage: CoverageRecord(), origin: center.normalized, angle: Float(start.radians), frequency: 0, kind: .clock, seed: 0, influence: 0)
        case .blinds(let count, let angle): TransitionMap(coverage: CoverageRecord(), origin: .zero, angle: Float(angle.radians), frequency: Float(max(1, count)), kind: .blinds, seed: 0, influence: 0)
        case .grid(let count): TransitionMap(coverage: CoverageRecord(), origin: .zero, angle: 0, frequency: Float(max(1, count)), kind: .grid, seed: 0, influence: 0)
        case .noise(let frequency, let seed): TransitionMap(coverage: CoverageRecord(), origin: .zero, angle: 0, frequency: Float(max(0.01, frequency)), kind: .noise, seed: seed, influence: 0)
        case .sampled: .sampled
        }
    }

    fileprivate var grid: TransitionFieldGrid? {
        switch self {
        case .sampled(let grid): grid
        case .coverage, .direction, .radial, .clock, .blinds, .grid, .noise: nil
        }
    }
}

extension TransitionMap { fileprivate static let sampled = Self(coverage: CoverageRecord(), origin: .zero, angle: 0, frequency: 0, kind: .sampled, seed: 0, influence: 0) }

extension TransitionFrame {
    fileprivate init(
        _ pixels: (source: PixelEncoding?, destination: PixelEncoding?, output: PixelEncoding?), progress: Float, from source: any MTLTexture, to destination: (any MTLTexture)?,
        into output: any MTLTexture
    ) {
        func resolve(_ encoding: PixelEncoding?, _ format: MTLPixelFormat) -> PixelEncoding {
            switch (encoding, format) {
            case (let value?, _): value.stored(in: format)
            case (nil, _) where format.appliesSRGBTransfer: .init(encoding: .linearSRGB, alpha: .premultiplied)
            case (nil, .r8Unorm), (nil, .rg8Unorm), (nil, .rgba8Unorm), (nil, .bgra8Unorm): .init(space: .sRGB)
            case (nil, PixelContract.sdr.drawablePixelFormat): .init(space: PixelContract.sdr.drawableColorSpace)
            default: .init(space: .extendedLinearDisplayP3)
            }
        }
        self.init(
            progress: progress, source: resolve(pixels.source, source.pixelFormat), destination: destination.map { resolve(pixels.destination, $0.pixelFormat) } ?? PixelEncoding(),
            output: resolve(pixels.output, output.pixelFormat))
    }
}

extension PixelEncoding {
    fileprivate var filtersLinearly: Bool {
        switch (encoding, alpha) {
        case (.displayP3, _), (.srgb, _), (_, .straight): false
        case (.linearSRGB, _), (.linearDisplayP3, _): true
        }
    }
}

extension UnitPoint { fileprivate var normalized: SIMD2<Float> { SIMD2(transitionProgress(x), transitionProgress(y)) } }

public enum RenderedImageTransition: Sendable {
    case bokehDissolve(aperture: Aperture = Aperture(), radius: CGFloat = 33, highlightGain: CGFloat = 0.45, taps: Int = 24, seed: UInt32 = 1)
    case flowMorph(forward: any MTLTexture, backward: any MTLTexture, confidence: (any MTLTexture)? = nil, strength: CGFloat = 1, consistency: CGFloat = 0.015, maximumTravel: CGFloat = 0.4)
    case depthPush(from: any MTLTexture, to: any MTLTexture, direction: Angle = .zero, strength: CGFloat = 80, steps: Int = 24)
    case shardBreak(ShardTransition.Prepared)

    public func encode(
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil,
        pixels: (source: PixelEncoding?, destination: PixelEncoding?, output: PixelEncoding?) = (nil, nil, nil), context: EffectContext = .idle, budget: EffectBudget = .full
    ) throws(RenderingError) {
        let p = transitionProgress(progress)
        let frame = TransitionFrame(pixels, progress: p, from: source, to: destination, into: output)
        switch self {
        case _ where budget.prefersTransitionCrossfade:
            try ImageTransition.linearCrossfade().encode(from: source, progress: progress, into: output, graph: &graph, to: destination, pixels: pixels, context: context, budget: budget)
        case .bokehDissolve(let aperture, let radius, let highlightGain, let taps, let seed):
            let samples = UInt32(min(128, max(1, taps)))
            let reach = max(0, radius) * budget.sampleScale * max(0, sin(CGFloat(p) * .pi))
            let footprint = reach / (sqrt(CGFloat(samples)) * min(1, aperture.squeeze))
            let record = BokehDissolve(
                iris: aperture.record, radius: Float(reach), level: Float(log2(max(1, footprint))), highlightGain: Float(max(0, highlightGain)),
                phase: Float((Double(seed) * (3 - sqrt(5.0))).truncatingRemainder(dividingBy: 2) * .pi), taps: samples)
            try encodePaired(record, frame: frame, from: source, to: destination, into: output, graph: &graph, filtering: footprint)
        case .flowMorph(let forward, let backward, let confidence, let strength, let consistency, let maximumTravel):
            let record = FlowMorph(consistency: Float(max(0.0001, consistency)), strength: transitionProgress(strength), maximumTravel: Float(max(0.0002, maximumTravel)))
            try encodePaired(record, frame: frame, from: source, to: destination, into: output, graph: &graph, maps: (forward, backward, confidence))
        case .depthPush(let fromDepth, let toDepth, let direction, let strength, let steps):
            let samples = min(64, max(4, Int(Double(min(64, max(4, steps))) * budget.sampleScale)))
            let record = DepthPush(distance: Float(max(0, strength) * budget.sampleScale), angle: Float(direction.radians), steps: UInt32(samples))
            try encodePaired(record, frame: frame, from: source, to: destination, into: output, graph: &graph, maps: (fromDepth, toDepth, nil))
        case .shardBreak(let prepared): try prepared.encode(from: source, to: destination, into: output, frame: frame, context: context, graph: &graph)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func transitionProgress(_ value: CGFloat) -> Float { value.isFinite ? Float(min(max(value, 0), 1)) : 0 }

private func encodePaired(
    _ record: some TransitionRecord & BitwiseCopyable, frame: TransitionFrame, from source: any MTLTexture, to destination: (any MTLTexture)?, into output: any MTLTexture, graph: inout PassGraph,
    maps: ((any MTLTexture)?, (any MTLTexture)?, (any MTLTexture)?) = (nil, nil, nil), filtering radius: CGFloat? = nil
) throws(RenderingError) {
    let filterable = { (image: any MTLTexture, pixels: PixelEncoding, graph: inout PassGraph) throws(RenderingError) in
        switch radius {
        case let radius? where frame.progress > 0 && frame.progress < 1: try filterablePyramid(image, pixels: pixels, radius: radius, graph: &graph)
        default: (texture: image, pixels: pixels)
        }
    }
    let from = try filterable(source, frame.source, &graph)
    let to = try destination.map { image throws(RenderingError) in try filterable(image, frame.destination, &graph) }
    let filtered = TransitionFrame(progress: frame.progress, source: from.pixels, destination: to?.pixels ?? frame.destination, output: frame.output)
    let pass = EffectLibrary.pass("pair_\(type(of: record).name)_kernel", textures: [output, from.texture, to?.texture, maps.0, maps.1, maps.2], buffers: [.value(filtered), .value(record)])
    try EffectLibrary.encode([pass], into: &graph)
}

private func filterablePyramid(_ source: any MTLTexture, pixels: PixelEncoding, radius: CGFloat, graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pixels: PixelEncoding) {
    let footprint = min(max(1, radius), CGFloat(max(source.width, source.height)))
    let levels = Int(ceil(log2(footprint))) + 1
    switch source.textureType {
    case .type2D where source.device === graph.commandQueue.device && !source.isFramebufferOnly: ()
    default: throw .init(.unmet(.textureType(source.textureType)))
    }
    let linearize = !pixels.filtersLinearly
    switch (levels, linearize) {
    case (...source.mipmapLevelCount, false): return (source, pixels)
    default:
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: linearize ? PixelContract.sdr.pixelFormat(for: .working) : source.pixelFormat, width: source.width, height: source.height, mipmapped: true)
        descriptor.mipmapLevelCount = min(descriptor.mipmapLevelCount, levels)
        descriptor.storageMode = .private
        descriptor.usage = linearize ? [.shaderRead, .shaderWrite] : .shaderRead
        let pyramid = try source.device.texture(descriptor)
        graph.residency.retain(pyramid)
        let base = { (image: any MTLTexture) throws(RenderingError) -> any MTLTexture in
            switch image.makeTextureView(pixelFormat: image.pixelFormat, textureType: .type2D, levels: 0..<1, slices: 0..<1) {
            case let level?: level
            case nil: throw .init(.unavailable(.texture(width: image.width, height: image.height)))
            }
        }
        let origin = TransitionFrame(progress: 0, source: pixels, destination: PixelEncoding(), output: PixelEncoding())
        let filled =
            try linearize
            ? EffectLibrary.pass("pair_\(LinearCrossfade.name)_kernel", textures: [base(pyramid), source, nil, nil, nil, nil], buffers: [.value(origin), .value(LinearCrossfade())])
            : Pass.copy(from: base(source), to: base(pyramid))
        try EffectLibrary.encode([filled], into: &graph)
        switch pyramid.mipmapLevelCount {
        case 1: ()
        default:
            try graph.computePass(label: "Transition mip pyramid", usages: [PassResourceUsage(resource: pyramid, access: .readWrite(stages: .blit))]) { scope in
                scope.encoder.generateMipmaps(texture: pyramid)
            }
        }
        return (pyramid, linearize ? PixelEncoding() : pixels)
    }
}

// --- [STATE] ---------------------------------------------------------------------------

public struct ImageTransitionState<Key: Hashable & Sendable, Source: Sendable>: Sendable {
    public struct Active: Sendable {
        public let fromKey: Key
        public let fromSource: Source
        public let toKey: Key
        public let toSource: Source
        public let transition: ImageTransition
        public let startedAt: TimeInterval
        public let duration: TimeInterval
        public let startProgress: Double

        public func progress(at timestamp: TimeInterval) -> Double {
            let validStart = startProgress.isFinite ? min(max(startProgress, 0), 1) : 0
            switch duration.isFinite && duration > 0 {
            case false: return 1
            case true:
                let elapsed = max(0, timestamp - startedAt)
                return min(max(validStart + (1 - validStart) * (elapsed / duration), 0), 1)
            }
        }
    }

    public private(set) var presentedKey: Key
    public private(set) var presentedSource: Source
    public private(set) var active: Active?
    public private(set) var viewportSize: CGSize

    public init(key: Key, source: Source, viewportSize: CGSize = .zero) {
        presentedKey = key
        presentedSource = source
        active = nil
        self.viewportSize = viewportSize
    }

    public var isTransitioning: Bool { active != nil }

    public var latestKey: Key { active?.toKey ?? presentedKey }

    public var latestSource: Source { active?.toSource ?? presentedSource }

    public mutating func resize(to size: CGSize) {
        switch size.width.isFinite && size.height.isFinite && size.width >= 0 && size.height >= 0 {
        case true: viewportSize = size
        case false: ()
        }
    }

    public mutating func update(key: Key, source: Source, transition: ImageTransition, at timestamp: TimeInterval, duration: TimeInterval, motionPolicy: MotionPolicy) {
        let effectiveDuration = duration.isFinite ? max(0, duration) : 0
        switch active {
        case nil where key == presentedKey:
            presentedSource = source
        case nil where motionPolicy == .disabled || effectiveDuration <= 0:
            presentedKey = key
            presentedSource = source
        case nil:
            active = Active(
                fromKey: presentedKey, fromSource: presentedSource, toKey: key, toSource: source, transition: transition, startedAt: timestamp, duration: effectiveDuration, startProgress: 0)
        case let flight? where key == flight.toKey:
            active = Active(
                fromKey: flight.fromKey, fromSource: flight.fromSource, toKey: key, toSource: source, transition: flight.transition, startedAt: flight.startedAt, duration: flight.duration,
                startProgress: flight.startProgress)
        case let flight? where motionPolicy == .disabled || effectiveDuration <= 0:
            presentedKey = key
            presentedSource = source
            active = nil
        case let flight? where key == flight.fromKey:
            let current = flight.progress(at: timestamp)
            let reversedStart = 1 - current
            let remainingDuration = max(effectiveDuration * current, 1.0 / 120.0)
            presentedKey = flight.toKey
            presentedSource = flight.toSource
            active = Active(
                fromKey: flight.toKey, fromSource: flight.toSource, toKey: key, toSource: source, transition: transition, startedAt: timestamp, duration: remainingDuration,
                startProgress: reversedStart)
        case let flight?:
            let current = flight.progress(at: timestamp)
            let anchor = current >= 0.5 ? (key: flight.toKey, source: flight.toSource) : (key: flight.fromKey, source: flight.fromSource)
            presentedKey = anchor.key
            presentedSource = anchor.source
            active = Active(
                fromKey: anchor.key, fromSource: anchor.source, toKey: key, toSource: source, transition: transition, startedAt: timestamp, duration: effectiveDuration, startProgress: 0)
        }
    }

    @discardableResult public mutating func settle(at timestamp: TimeInterval) -> Bool {
        switch active {
        case let flight? where flight.progress(at: timestamp) >= 1:
            presentedKey = flight.toKey
            presentedSource = flight.toSource
            active = nil
            return true
        default: return false
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ImageTransitionView<Key: Hashable & Sendable, Source: Sendable, Content: View>: View {
    private var policy = EffectPolicy()
    @Environment(\.surfaceEffectContext) private var context
    @State private var state: ImageTransitionState<Key, Source>?
    @State private var appeared = false

    private let key: Key
    private let source: Source
    private let transition: ImageTransition
    private let duration: TimeInterval?
    private let destinationImage: (@Sendable (Source) -> Image?)?
    private let content: (Source) -> Content

    public init(
        key: Key, source: Source, transition: ImageTransition = .linearCrossfade(), duration: TimeInterval? = nil, destinationImage: (@Sendable (Source) -> Image?)? = nil,
        @ViewBuilder content: @escaping (Source) -> Content
    ) {
        self.key = key
        self.source = source
        self.transition = transition
        self.duration = duration
        self.destinationImage = destinationImage
        self.content = content
    }

    public var body: some View {
        let visible = appeared && policy.scenePhase != .background && policy.isWindowVisible
        let budget = policy.budget(isVisible: visible)
        let currentState = state ?? ImageTransitionState(key: key, source: source)
        let activeTransition = currentState.active
        let usesShader = policy.motion.permitsSpatialMotion && budget.permitsShaders && !budget.prefersTransitionCrossfade
        let resolvedDuration = duration.flatMap { value in value.isFinite ? max(0, value) : nil } ?? budget.transitionDuration
        let animates = activeTransition != nil && visible && policy.motion != .disabled && resolvedDuration > 0
        TimelineView(.animation(minimumInterval: budget.activity.frameInterval, paused: !animates)) { _ in
            let now = CACurrentMediaTime()
            let progress = activeTransition.map { $0.progress(at: now) } ?? 1
            GeometryReader { proxy in
                let size = proxy.size
                ZStack {
                    switch activeTransition {
                    case nil:
                        content(key == currentState.presentedKey ? source : currentState.presentedSource).frame(width: size.width, height: size.height)
                    case let flight? where policy.motion == .disabled || resolvedDuration <= 0:
                        content(key == flight.toKey ? source : flight.toSource).frame(width: size.width, height: size.height)
                    case let flight? where usesShader:
                        let incoming = key == flight.toKey ? source : flight.toSource
                        let targetImage = destinationImage?(incoming)
                        switch targetImage {
                        case let destination?:
                            content(flight.fromSource).frame(width: size.width, height: size.height).compositingGroup().visualEffect { [context] view, layerProxy in
                                let pass = flight.transition.pass(in: layerProxy.size, progress: CGFloat(progress), destination: destination, context: context, budget: budget)
                                return view.applying(pass, isEnabled: progress > 0)
                            }
                        case nil:
                            content(incoming).frame(width: size.width, height: size.height)
                            content(flight.fromSource).frame(width: size.width, height: size.height).compositingGroup().visualEffect { [context] view, layerProxy in
                                let pass = flight.transition.pass(in: layerProxy.size, progress: CGFloat(progress), destination: nil, context: context, budget: budget)
                                return view.applying(pass, isEnabled: progress > 0)
                            }
                        }
                    case let flight?:
                        let incoming = key == flight.toKey ? source : flight.toSource
                        content(flight.fromSource).frame(width: size.width, height: size.height).compositingGroup().opacity(1 - progress)
                        content(incoming).frame(width: size.width, height: size.height).compositingGroup().opacity(progress)
                    }
                }.frame(width: size.width, height: size.height).clipped()
            }.onChange(of: progress >= 1) { _, finished in
                switch finished {
                case true: _ = state?.settle(at: CACurrentMediaTime())
                case false: ()
                }
            }
        }.environment(\.surfaceEffectColors, transition.authoredColors).onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            var next = state ?? ImageTransitionState(key: key, source: source)
            next.resize(to: size)
            state = next
        }.onChange(of: key) { _, nextKey in
            let now = CACurrentMediaTime()
            let activeDuration = policy.motion == .disabled ? 0 : resolvedDuration
            var next = state ?? ImageTransitionState(key: nextKey, source: source)
            next.update(key: nextKey, source: source, transition: transition, at: now, duration: activeDuration, motionPolicy: policy.motion)
            state = next
        }.onChange(of: policy.motion == .disabled) { _, disabled in
            switch disabled {
            case true:
                var next = state ?? ImageTransitionState(key: key, source: source)
                next.update(key: key, source: source, transition: transition, at: CACurrentMediaTime(), duration: 0, motionPolicy: .disabled)
                state = next
            case false: ()
            }
        }.onAppear {
            appeared = true
            let now = CACurrentMediaTime()
            var next = state ?? ImageTransitionState(key: key, source: source)
            let activeDuration = key == next.latestKey ? 0 : resolvedDuration
            next.update(key: key, source: source, transition: transition, at: now, duration: activeDuration, motionPolicy: policy.motion)
            state = next
        }.onDisappear { appeared = false }
    }
}

extension ImageTransitionView where Source == Image, Content == Image {
    public init(key: Key, image: Image, transition: ImageTransition = .linearCrossfade(), duration: TimeInterval? = nil) {
        self.init(key: key, source: image, transition: transition, duration: duration, destinationImage: { $0 }) { rendered in rendered.resizable() }
    }
}

extension ImageTransition: Transition {
    @MainActor public func body(content: Content, phase: TransitionPhase) -> some View {
        content.modifier(AnimatedTransition(transition: self, animatableData: phase.isIdentity ? 0 : 1)).environment(\.surfaceEffectColors, authoredColors)
    }
}

private nonisolated struct AnimatedTransition: ViewModifier, Animatable {
    @Environment(\.surfaceEffectContext) private var context
    var policy = EffectPolicy()
    let transition: ImageTransition
    var animatableData: Double

    @MainActor func body(content: Content) -> some View {
        let progress = transitionProgress(animatableData)
        let budget = policy.budget
        let spatial = policy.motion.permitsSpatialMotion && budget.permitsShaders && !budget.prefersTransitionCrossfade
        let enabled = spatial && progress > 0
        let crossfadeOpacity: Double =
            switch (spatial, policy.motion == .disabled) {
            case (true, _): 1
            case (false, true): progress < 0.5 ? 1 : 0
            case (false, false): 1 - Double(progress)
            }
        return content.compositingGroup().opacity(crossfadeOpacity).visualEffect { [transition, context] view, proxy in
            let pass = enabled ? transition.pass(in: proxy.size, progress: CGFloat(progress), destination: nil, context: context, budget: budget) : .disabled
            return view.applying(pass, isEnabled: enabled)
        }
    }
}
