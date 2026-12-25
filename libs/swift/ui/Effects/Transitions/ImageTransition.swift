public import CoreGraphics
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private protocol TransitionRecord: BitwiseCopyable, Sendable {
    static var name: String { get }
    var frame: TransitionFrame { get set }

    init()
}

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

        fileprivate func parameters(exposing share: Double) -> ShutterParameters {
            var shutter = ShutterParameters()
            let length = interval.upperBound - interval.lowerBound
            shutter.interval = 1
            shutter.exposure = Float(share) * length
            shutter.opening = taper / 2
            shutter.closing = taper / 2
            shutter.phase = length > 0 ? (interval.upperBound + interval.lowerBound) / (2 * length) : 0
            return shutter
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

        fileprivate func record(ambient: Float, context: EffectContext) -> TransitionLight {
            let lamp = light.record(in: context)
            return TransitionLight(direction: lamp.direction, color: lamp.color, ambient: ambient, roughness: roughness, ior: 1.5, shadow: occlusion)
        }
    }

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

    private struct Resolved {
        let record: any TransitionRecord
        let reach: SIMD2<Double>
        let footprint: CGFloat?
        let grid: TransitionFieldGrid?

        init<Record: TransitionRecord>(reach: SIMD2<Double> = .zero, footprint: CGFloat? = nil, grid: TransitionFieldGrid? = nil, _ fill: (inout Record) -> Void) {
            var record = Record()
            record.frame.shutter.interval = 1
            fill(&record)
            self.record = record
            self.reach = reach
            self.footprint = footprint
            self.grid = grid
        }
    }

    case liquidWipe(
        edge: SwiftUI.Edge = .leading, amplitude: CGFloat = 0.06, refraction: CGFloat = 8, feather: WipeWidth = .fraction(0.04), meniscus: WipeWidth = .fraction(1.0 / 24.0), frequency: CGFloat = 6,
        seed: UInt32 = 71)
    case genie(targetX: CGFloat = 0.5, pinch: CGFloat = 0.92, lift: CGFloat = 0.85)
    case crosswarp(compression: CGFloat = 0.35, curvature: CGFloat = 0.15, feather: WipeWidth = .fraction(0.09))
    case swirl(radius: CGFloat = 0.75, angle: Angle = .radians(8), center: UnitPoint = .center, falloff: Float = 2)
    case pixelate(maxBlockSize: CGFloat = 42)
    case radialSweep(feather: CGFloat = 0.06, center: UnitPoint = .center, start: Angle = .degrees(-180), clockwise: Bool = true)
    case windDissolve(distance: CGFloat = 18, grain: CGFloat = 2, feather: CGFloat = 0.08, seed: UInt32 = 37, edgeNoise: CGFloat = 0.3)
    case geometricGrid(cellSize: CGFloat = 24, stagger: CGFloat = 0.4, feather: CGFloat = 0.04, order: Map = .direction(.degrees(45)))
    case fluidDust(drift: CGFloat = 32, frequency: CGFloat = 5, seed: UInt32 = 91, edgeNoise: CGFloat = 0.85, feather: CGFloat = 0.1)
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

    private var order: Coverage? {
        switch self {
        case .mapWipe(.coverage(let coverage, _, _), _, _, _), .geometricGrid(_, _, _, .coverage(let coverage, _, _)), .tileFlip(_, _, _, .coverage(let coverage, _, _), _, _, _, _, _): coverage
        default: nil
        }
    }

    internal var maskImage: Image? { order?.picture?.image }

    private var readsField: Bool {
        switch self {
        case .mapWipe, .displaceCrossfade, .tileFlip, .geometricGrid: true
        case .linearCrossfade, .containerMorph, .crossZoom, .whipPan, .pageCurl, .panelFold, .liquidWipe, .genie, .crosswarp, .swirl, .pixelate, .radialSweep, .windDissolve, .fluidDust: false
        }
    }

    public func frame(at progress: CGFloat, to destination: Image? = nil) -> Frame { Frame(transition: self, progress: progress, destination: destination) }

    internal func pass(in size: CGSize, progress: CGFloat, destination: Image?, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let transition = budget.prefersTransitionCrossfade || (destination != nil && maskImage != nil) ? Self.linearCrossfade() : self
        let resolved = transition.resolve(at: progress, size: size, context: context, budget: budget)
        let grid = resolved.grid.map { grid in Shader.Argument.float2(Float(grid.columns), Float(grid.rows)) } ?? .float2(0, 0)
        let mask = transition.maskImage
        let image = (destination ?? mask).map { image in [Shader.Argument.image(image)] } ?? []
        let variant = destination != nil ? "image" : mask != nil ? "mask" : "clear"
        func shader(_ prepared: some TransitionRecord) -> Shader {
            var record = prepared
            record.frame.progress = transitionProgress(progress)
            return Shader(
                function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "transition_\(type(of: record).name)_\(variant)"),
                arguments: [.boundingRect, .data(withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) }), .floatArray(resolved.grid?.values ?? []), grid]
                    + EffectDraw.destinationColorProbes.map(Shader.Argument.color) + image)
        }
        return .layer(shader(resolved.record), maxSampleOffset: CGSize(width: resolved.reach.x, height: resolved.reach.y))
    }

    public func encode(
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil, field: (any MTLTexture)? = nil,
        pixels: (source: PixelEncoding?, destination: PixelEncoding?, output: PixelEncoding?) = (nil, nil, nil), context: EffectContext = .idle, budget: EffectBudget = .full
    ) throws(RenderingError) {
        let (transition, field) = budget.prefersTransitionCrossfade ? (Self.linearCrossfade(), nil) : (self, field)
        let masked = transition.order?.picture != nil
        try RenderingError.require(!masked || field != nil, .requiredInput)
        let resolved = transition.resolve(at: progress, size: CGSize(width: output.width, height: output.height), context: context, budget: budget, sampled: field != nil && !masked)
        try RenderingError.require(field == nil || transition.readsField, .effectCase)
        let map: (any MTLTexture)? =
            switch (field, resolved.grid) {
            case (_?, _) where masked: nil
            case (let field?, _): field
            case (nil, let grid?): try grid.texture(on: output.device)
            case (nil, nil): nil
            }
        try encodePaired(
            resolved.record, pixels: pixels, progress: progress, from: source, to: destination, into: output, graph: &graph, maps: (map, nil, nil), mask: masked ? field : nil,
            covered: transition.order != nil, filtering: resolved.footprint)
    }

    private func resolve(at progress: CGFloat, size: CGSize, context: EffectContext, budget: EffectBudget, sampled: Bool = false) -> Resolved {
        let direction: Float = context.isRTL ? -1 : 1
        let positive = { (value: CGFloat) in Float(value).isFinite ? max(0, Float(value)) : 0 }
        let p = Double(transitionProgress(progress))
        let middle = 4 * p * (1 - p)
        let extent = SIMD2(Double(max(1, size.width)), Double(max(1, size.height)))
        let side = Float(min(extent.x, extent.y))
        let taps = { (count: Int) in UInt32(max(1, min(48, Int(Double(min(max(1, count), 48)) * budget.sampleScale)))) }
        let rect = { (value: CGRect) in SIMD4(Float(value.minX / extent.x), Float(value.minY / extent.y), Float(value.width / extent.x), Float(value.height / extent.y)) }
        let ordered = { (map: Map) in sampled ? OrderRecord.sampled : map.record(at: context.time) }

        return switch self {
        case .liquidWipe(let edge, let amplitude, let refraction, let feather, let meniscus, let frequency, let seed):
            {
                let (angle, length): (Float, CGFloat) =
                    switch edge {
                    case .bottom: (-.pi / 2, size.height)
                    case .top: (.pi / 2, size.height)
                    case .leading: (direction > 0 ? 0 : .pi, size.width)
                    case .trailing: (direction > 0 ? .pi : 0, size.width)
                    }
                let band = meniscus.fraction(of: length)
                let bend = band > 0 ? positive(refraction) : 0
                return Resolved(reach: SIMD2(repeating: Double(bend))) { (record: inout OrderTransition) in
                    record.frame.seed = seed
                    record.order = .linear(angle) { order in
                        order.roughness = transitionProgress(amplitude)
                        order.grain = positive(frequency)
                        order.smoothness = 1
                    }
                    record.change(over: feather.fraction(of: length), band: band, refraction: bend)
                }
            }()
        case .genie(let target, let pinch, let lift):
            Resolved(reach: extent) { (record: inout GenieTransition) in
                record.target = transitionProgress(target)
                record.pinch = min(transitionProgress(pinch), Float(1).nextDown)
                record.lift = min(transitionProgress(lift), Float(1).nextDown)
            }
        case .crosswarp(let compression, let curvature, let feather):
            Resolved(reach: SIMD2(extent.x, 0)) { (record: inout OrderTransition) in
                let tilt = atan(positive(curvature) * Float(extent.x / extent.y))
                record.order = .linear(direction > 0 ? -tilt : .pi + tilt)
                record.change(over: feather.fraction(of: size.width))
                record.flow.drift = SIMD2(-direction * transitionProgress(compression) * Float(extent.x), 0)
            }
        case .swirl(let radius, let angle, let center, let falloff):
            Resolved(reach: min(extent, SIMD2(repeating: 2 * Double(side * positive(radius))))) { (record: inout OrderTransition) in
                record.trailing.duration = 1
                record.flow.center = center.normalized
                record.flow.turn = Float(angle.radians).isFinite ? Float(angle.radians) : 0
                record.flow.radius = positive(radius)
                record.flow.falloff = falloff.isFinite ? max(falloff, 0.1) : 2
            }
        case .pixelate(let block):
            Resolved(reach: SIMD2(repeating: Double(positive(block)) / 2), footprint: CGFloat(Double(positive(block)) * middle)) { (record: inout CameraTransition) in
                record.mosaic = positive(block)
                record.dissolve = 1
            }
        case .radialSweep(let feather, let center, let start, let clockwise):
            Resolved { (record: inout OrderTransition) in
                record.order.center = center.normalized
                record.order.angle = start.radians.isFinite ? Float(start.radians.truncatingRemainder(dividingBy: 2 * .pi)) : -.pi
                record.order.winding = clockwise ? 1 : -1
                record.change(over: positive(feather))
            }
        case .windDissolve(let distance, let grain, let feather, let seed, let noise):
            Resolved(reach: SIMD2(Double(positive(distance)), 0)) { (record: inout OrderTransition) in
                record.frame.seed = seed
                record.order = .linear(direction > 0 ? 0 : .pi)
                record.order.scatter = transitionProgress(noise)
                record.order.cell = max(Float(context.pixelLength), positive(grain)) / side
                record.change(over: positive(feather))
                record.flow.drift = SIMD2(direction * positive(distance), 0)
            }
        case .geometricGrid(let cell, let stagger, let feather, let order):
            Resolved(grid: order.grid) { (record: inout OrderTransition) in
                record.frame.seed = order.seed
                record.order = ordered(order)
                record.order.cell = max(Float(context.pixelLength), positive(cell)) / side
                record.order.cellCorners = 4
                record.order.cellAngle = .pi / 4
                record.order.growth = -1 / (1 + positive(stagger))
                record.change(over: positive(feather) / (1 + positive(stagger)))
            }
        case .fluidDust(let drift, let frequency, let seed, let noise, let feather):
            Resolved(reach: SIMD2(repeating: Double(positive(drift)))) { (record: inout OrderTransition) in
                record.frame.seed = seed
                record.order = .linear(-.pi / 2)
                record.order.roughness = transitionProgress(noise)
                record.order.grain = positive(frequency)
                record.change(over: positive(feather))
                record.flow.turbulence = positive(drift)
                record.flow.eddies = positive(frequency)
            }
        case .linearCrossfade(let weight):
            Resolved { (record: inout OrderTransition) in
                let lag = positive(weight) / (1 + positive(weight))
                record.order.coverage = Coverage.light(1...1, softness: 1).record(at: context.time)
                record.order.influence = lag > 0 ? 1 : 0
                record.trailing.duration = 1 - lag
            }
        case .mapWipe(let map, let softness, let edge, let inverted):
            {
                let edge = edge.flatMap { edge in edge.width > 0 ? edge : nil }
                let bend = positive(edge?.refraction ?? 0)
                return Resolved(reach: SIMD2(repeating: Double(bend)), grid: map.grid) { (record: inout OrderTransition) in
                    record.frame.seed = map.seed
                    record.order = ordered(map)
                    record.order.inverted = inverted ? 1 : 0
                    record.change(over: positive(softness), band: max(0, positive(edge?.width ?? 0) - positive(softness)), refraction: bend)
                    record.trailing.emission = edge.map { edge in context.resolveLinearSRGB(edge.leading).weighted } ?? .zero
                    record.leading.emission = edge.map { edge in context.resolveLinearSRGB(edge.trailing).weighted } ?? .zero
                }
            }()
        case .containerMorph(let from, let to, let fromRadius, let toRadius, let overlap, let shadow, let feather):
            Resolved(reach: extent) { (record: inout ContainerTransition) in
                record.frame.fit = .covering
                record.fromRect = rect(from)
                record.toRect = rect(to)
                record.shadow = context.resolveLinearSRGB(shadow)
                record.fromRadius = positive(fromRadius)
                record.toRadius = positive(toRadius)
                record.dissolve = transitionProgress(overlap)
                record.shadowFeather = positive(feather)
            }
        case .displaceCrossfade(let displacement, let strength, let angle):
            {
                let shift = positive(strength * budget.sampleScale)
                let (grid, taps): (TransitionFieldGrid?, CGFloat) =
                    switch displacement {
                    case .noise: (nil, 0)
                    case .luminance(let radius): (nil, max(1, radius))
                    case .sampled(let grid): (grid, 0)
                    }
                return Resolved(reach: SIMD2(repeating: Double(shift) * 2.squareRoot() + taps), grid: grid) { (record: inout OrderTransition) in
                    record.trailing.duration = 1
                    record.flow.angle = Float(angle.radians)
                    switch displacement {
                    case _ where sampled: record.flow.sampled = shift
                    case .noise(let frequency, let seed):
                        record.frame.seed = seed
                        record.flow.turbulence = shift
                        record.flow.eddies = positive(max(0.1, frequency))
                    case .luminance(let radius):
                        record.flow.gradient = shift
                        record.flow.gradientWidth = positive(max(1, radius))
                    case .sampled: record.flow.sampled = shift
                    }
                }
            }()
        case .crossZoom(let center, let strength, let blur, let count, let seed, let shutter):
            {
                let stops = 2 * log2(1 + Double(positive(strength)))
                let share = stops > 0 ? Double(positive(blur)) * (1 - exp2(-stops / 2)) / (stops * log(2)) : 0
                return Resolved(reach: extent, footprint: exp2(CGFloat(stops) / 2)) { (record: inout CameraTransition) in
                    record.frame.seed = seed
                    record.frame.taps = taps(count)
                    record.frame.shutter = shutter.parameters(exposing: share)
                    record.center = center.normalized
                    record.zoom = Float(stops)
                    record.dissolve = 1
                }
            }()
        case .whipPan(let angle, let distance, let blur, let count, let seed, let shutter):
            Resolved(reach: min(extent, SIMD2(repeating: Double(positive(abs(distance))))), footprint: 1) { (record: inout CameraTransition) in
                let radians = angle.radians.isFinite ? angle.radians : 0
                record.frame.seed = seed
                record.frame.taps = taps(count)
                record.frame.shutter = shutter.parameters(exposing: 1.5 * Double(positive(blur)))
                record.travel = SIMD2<Float>(SIMD2(cos(radians), sin(radians)) * Double(positive(abs(distance))) / extent)
                record.dissolve = 1
            }
        case .pageCurl(let corner, let radius, let back, let shadow, let shade, let material):
            Resolved(reach: extent) { (record: inout PageTransition) in
                record.light = material.record(ambient: transitionProgress(shade), context: context)
                record.light.shadow = transitionProgress(shadow)
                record.back = context.resolveLinearSRGB(back)
                record.corner = corner.position(isRTL: context.isRTL).normalized
                record.radius = max(0.5, positive(radius)) / side
            }
        case .tileFlip(let columns, let rows, let axis, let delay, let amount, let perspective, let color, let shade, let material):
            Resolved(reach: extent, grid: delay.grid) { (record: inout PrismTransition) in
                let columns = min(max(columns, 1), 512)
                record.frame.seed = delay.seed
                record.order = ordered(delay)
                record.light = material.record(ambient: transitionProgress(shade), context: context)
                record.ground = context.resolveLinearSRGB(color)
                record.count = SIMD2(Float(columns), Float(min(max(rows ?? Int((CGFloat(columns) * CGFloat(extent.y / extent.x)).rounded()), 1), 512)))
                record.angle = Float(axis.radians)
                record.turn = .pi
                record.perspective = transitionProgress(perspective)
                record.stagger = min(0.95, transitionProgress(amount))
            }
        case .panelFold(let folds, let axis, let depth, let shade, let material):
            Resolved(reach: extent) { (record: inout PanelTransition) in
                record.light = material.record(ambient: 1 - transitionProgress(shade), context: context)
                record.angle = Float(axis.radians)
                record.count = Float(min(max(folds, 1), 64))
                record.perspective = transitionProgress(depth)
            }
        }
    }
}

extension OrderRecord {
    fileprivate static let sampled = Self { order in order.influence = 1 }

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

extension ImageTransition.Map {
    fileprivate func record(at time: Double) -> OrderRecord {
        switch self {
        case .coverage(let coverage, let angle, let influence):
            .linear(Float(angle.radians)) { order in
                order.coverage = coverage.record(at: time)
                order.influence = transitionProgress(influence)
            }
        case .direction(let angle): .linear(Float(angle.radians))
        case .radial(let center): OrderRecord { order in order.center = center.normalized }
        case .clock(let center, let start):
            OrderRecord { order in
                order.center = center.normalized
                order.angle = Float(start.radians)
                order.winding = 1
            }
        case .blinds(let count, let angle): .linear(Float(angle.radians)) { order in order.repeats = Float(max(1, count)) }
        case .grid(let count):
            OrderRecord { order in
                order.cell = 1 / Float(max(1, count))
                order.growth = 1
            }
        case .noise(let frequency, _):
            OrderRecord { order in
                order.roughness = 1
                order.grain = Float(max(0.1, frequency))
            }
        case .sampled: .sampled
        }
    }

    fileprivate var seed: UInt32 { if case .noise(_, let seed) = self { seed } else { 0 } }

    fileprivate var grid: TransitionFieldGrid? {
        switch self {
        case .sampled(let grid): grid
        case .coverage, .direction, .radial, .clock, .blinds, .grid, .noise: nil
        }
    }
}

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
        switch self {
        case _ where budget.prefersTransitionCrossfade:
            try ImageTransition.linearCrossfade().encode(from: source, progress: progress, into: output, graph: &graph, to: destination, pixels: pixels, context: context, budget: budget)
        case .bokehDissolve(let aperture, let radius, let highlightGain, let taps, let seed):
            let side = CGFloat(min(output.width, output.height))
            let samples = UInt32(min(max(1, taps), TransitionLimit.taps.count))
            var record = CameraTransition()
            record.frame.taps = samples
            record.frame.seed = seed
            record.frame.highlights = Float(max(0, highlightGain))
            record.iris = aperture.record
            record.defocus = Float(max(0, radius) * budget.sampleScale / side)
            record.dissolve = 1
            try encodePaired(
                record, pixels: pixels, progress: progress, from: source, to: destination, into: output, graph: &graph,
                filtering: CGFloat(4 * p * (1 - p)) * max(0, radius) * budget.sampleScale * sqrt(.pi / CGFloat(samples)))
        case .flowMorph(let forward, let backward, let confidence, let strength, let consistency, let maximumTravel):
            var record = MorphTransition()
            record.consistency = Float(max(0.0001, consistency))
            record.strength = transitionProgress(strength)
            record.longest = Float(max(0.0002, maximumTravel))
            try encodePaired(record, pixels: pixels, progress: progress, from: source, to: destination, into: output, graph: &graph, maps: (forward, backward, confidence))
        case .depthPush(let fromDepth, let toDepth, let direction, let strength, let steps):
            var record = ParallaxTransition()
            record.distance = Float(max(0, strength) * budget.sampleScale)
            record.angle = Float(direction.radians)
            record.steps = UInt32(min(64, max(4, Int(Double(min(64, max(4, steps))) * budget.sampleScale))))
            try encodePaired(record, pixels: pixels, progress: progress, from: source, to: destination, into: output, graph: &graph, maps: (fromDepth, toDepth, nil))
        case .shardBreak(let prepared):
            try prepared.encode(from: source, to: destination, into: output, frame: TransitionFrame(pixels, progress: p, from: source, to: destination, into: output), context: context, graph: &graph)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func transitionProgress(_ value: CGFloat) -> Float { value.isFinite ? Float(min(max(value, 0), 1)) : 0 }

extension UnitPoint { fileprivate var normalized: SIMD2<Float> { SIMD2(transitionProgress(x), transitionProgress(y)) } }

// --- [RECORDS]

extension OrderTransition: TransitionRecord {
    fileprivate static var name: String { "order" }

    fileprivate mutating func change(over feather: Float, band: Float = 0, refraction: Float = 0) {
        let span = 1 + 2 * (feather + band)
        leading.duration = 2 * feather / span
        leading.ahead = band / span
        leading.refraction = refraction
        trailing.duration = leading.duration
        trailing.behind = leading.ahead
        trailing.refraction = -refraction
    }
}

extension CameraTransition: TransitionRecord { fileprivate static var name: String { "camera" } }
extension ContainerTransition: TransitionRecord { fileprivate static var name: String { "container" } }
extension GenieTransition: TransitionRecord { fileprivate static var name: String { "genie" } }
extension MorphTransition: TransitionRecord { fileprivate static var name: String { "morph" } }
extension ParallaxTransition: TransitionRecord { fileprivate static var name: String { "parallax" } }
extension PrismTransition: TransitionRecord { fileprivate static var name: String { "prism" } }
extension PanelTransition: TransitionRecord { fileprivate static var name: String { "panel" } }
extension PageTransition: TransitionRecord { fileprivate static var name: String { "page" } }

extension SIMD4 where Scalar == Float { fileprivate var weighted: Self { Self(x * w, y * w, z * w, w) } }

extension TransitionLimit { internal var count: Int { Int(rawValue) } }

extension TransitionFrame {
    internal init(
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
        self.init()
        self.progress = progress
        self.source = resolve(pixels.source, source.pixelFormat)
        self.destination = destination.map { resolve(pixels.destination, $0.pixelFormat) } ?? PixelEncoding()
        self.output = resolve(pixels.output, output.pixelFormat)
        shutter.interval = 1
    }
}

// --- [ENCODING]

extension PixelEncoding {
    fileprivate var filtersLinearly: Bool {
        switch (encoding, alpha) {
        case (.displayP3, _), (.srgb, _), (_, .straight): false
        case (.linearSRGB, _), (.linearDisplayP3, _): true
        }
    }
}

private func encodePaired(
    _ resolved: some TransitionRecord, pixels: (source: PixelEncoding?, destination: PixelEncoding?, output: PixelEncoding?), progress: CGFloat, from source: any MTLTexture,
    to destination: (any MTLTexture)?, into output: any MTLTexture, graph: inout PassGraph, maps: ((any MTLTexture)?, (any MTLTexture)?, (any MTLTexture)?) = (nil, nil, nil),
    mask: (any MTLTexture)? = nil, covered: Bool = false, filtering radius: CGFloat? = nil
) throws(RenderingError) {
    try output.validateWrite(inputs: [source, destination, maps.0, maps.1, maps.2, mask].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
    let frame = TransitionFrame(pixels, progress: transitionProgress(progress), from: source, to: destination, into: output)
    let filterable = { (image: any MTLTexture, pixels: PixelEncoding, graph: inout PassGraph) throws(RenderingError) in
        switch radius {
        case let radius? where frame.progress > 0 && frame.progress < 1: try filterablePyramid(image, pixels: pixels, radius: radius, graph: &graph)
        default: (texture: image, pixels: pixels)
        }
    }
    let from = try filterable(source, frame.source, &graph)
    let to = try destination.map { image throws(RenderingError) in try filterable(image, frame.destination, &graph) }
    var record = resolved
    record.frame.progress = frame.progress
    record.frame.source = from.pixels
    record.frame.destination = to?.pixels ?? frame.destination
    record.frame.output = frame.output
    let name = "\(type(of: record).name)\(covered ? "_covered" : "")"
    try EffectLibrary.encode([transitionPass(name, from: [from.texture, to?.texture, maps.0, maps.1, maps.2] + (covered ? [mask] : []), into: output, buffers: [.value(record)])], into: &graph)
}

internal func transitionPass(_ name: String, from inputs: [(any MTLTexture)?], into output: any MTLTexture, buffers: [Pass.Argument]) -> Pass {
    Pass(
        "transition_\(name)", bindings: Pass.bindings([output] + inputs, buffers: buffers), library: .bundle(EffectLibrary.bundle),
        constants: [0: .bool(!output.device.supports32BitFloatFiltering)])
}

private func filterablePyramid(_ source: any MTLTexture, pixels: PixelEncoding, radius: CGFloat, graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pixels: PixelEncoding) {
    let footprint = min(max(1, radius), CGFloat(max(source.width, source.height)))
    let levels = Int(ceil(log2(footprint))) + 1
    switch source.textureType {
    case .type2D where source.device === graph.commandQueue.device && !source.isFramebufferOnly: ()
    default: throw .init(.unmet(.textureType(source.textureType)))
    }
    let needsFilterableFormat = !source.device.supports32BitFloatFiltering && [.r32Float, .rg32Float, .rgba32Float].contains(source.pixelFormat)
    let linearize = !pixels.filtersLinearly || needsFilterableFormat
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
        var origin = OrderTransition()
        origin.frame.source = pixels
        let filled =
            try linearize
            ? transitionPass(OrderTransition.name, from: [source, nil, nil, nil, nil], into: base(pyramid), buffers: [.value(origin)])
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
