public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private protocol TransitionRecord: Sendable { static var name: String { get } }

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

    internal enum Share: Sendable {
        case whole
        case leaving
        case arriving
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

    case liquidWipe(
        edge: SwiftUI.Edge = .leading, amplitude: CGFloat = 0.06, refraction: CGFloat = 8, feather: WipeWidth = .fraction(0.04), meniscus: WipeWidth = .fraction(1.0 / 24.0), frequency: CGFloat = 6,
        seed: UInt32 = 71, highlight: Color = .white.opacity(0.3), highlightWidth: WipeWidth = .points(2))
    case genie(toward: SwiftUI.Edge = .bottom, at: CGFloat = 0.5, pinch: CGFloat = 0.92, lift: CGFloat = 0.85)
    case crosswarp(edge: SwiftUI.Edge = .leading, compression: CGFloat = 0.35, curvature: CGFloat = 0.15, feather: WipeWidth = .fraction(0.09))
    case swirl(radius: CGFloat = 0.75, angle: Angle = .radians(8), center: UnitPoint = .center, falloff: Float = 2)
    case pixelate(maxBlockSize: CGFloat = 42, steps: Int? = nil)
    case radialSweep(feather: CGFloat = 0.06, center: UnitPoint = .center, start: Angle = .degrees(-180), clockwise: Bool = true)
    case windDissolve(
        edge: SwiftUI.Edge = .leading, distance: CGFloat = 18, grain: CGSize = CGSize(width: 2, height: 2), feather: CGFloat = 0.08, seed: UInt32 = 37, edgeNoise: CGFloat = 0.3)
    case geometricGrid(
        cellSize: CGFloat = 24, stagger: CGFloat = 0.4, feather: CGFloat = 0.04, order: Map = .direction(.degrees(45)), power: Float = 1, inverted: Bool = false)
    case fluidDust(edge: SwiftUI.Edge = .bottom, drift: CGFloat = 32, frequency: CGFloat = 5, seed: UInt32 = 91, edgeNoise: CGFloat = 0.85, feather: CGFloat = 0.1)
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
        case .liquidWipe(_, _, _, _, _, _, _, let highlight, _): [highlight]
        case .mapWipe(_, _, let edge?, _): [edge.leading, edge.trailing]
        case .containerMorph(_, _, _, _, _, let shadow, _): [shadow]
        case .pageCurl(_, _, let back, _, _, let material): [back, material.light.color]
        case .tileFlip(_, _, _, _, _, _, let ground, _, let material): [ground, material.light.color]
        case .panelFold(_, _, _, _, let material): [material.light.color]
        case .linearCrossfade, .mapWipe, .displaceCrossfade, .crossZoom, .whipPan, .genie, .crosswarp, .swirl, .pixelate, .radialSweep, .windDissolve, .geometricGrid, .fluidDust: []
        }
    }

    private var order: Coverage? {
        switch self {
        case .mapWipe(.coverage(let coverage, _, _), _, _, _), .geometricGrid(_, _, _, .coverage(let coverage, _, _), _, _), .tileFlip(_, _, _, .coverage(let coverage, _, _), _, _, _, _, _): coverage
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

    private var minifies: Bool {
        switch self {
        case .crossZoom, .whipPan: true
        case .linearCrossfade, .mapWipe, .containerMorph, .displaceCrossfade, .pageCurl, .tileFlip, .panelFold, .liquidWipe, .genie, .crosswarp, .swirl, .pixelate, .radialSweep, .windDissolve,
            .geometricGrid, .fluidDust:
            false
        }
    }

    public func frame(at progress: CGFloat, to destination: Image? = nil) -> Frame { Frame(transition: self, progress: progress, destination: destination) }

    internal func pass(in size: CGSize, progress: CGFloat, destination: Image?, share: Share = .whole, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let transition = budget.prefersTransitionCrossfade || (destination != nil && maskImage != nil) ? Self.linearCrossfade() : self
        let resolved = transition.resolve(at: progress, size: size, share: share, context: context, budget: budget)
        let grid = resolved.grid.map { grid in Shader.Argument.float2(Float(grid.columns), Float(grid.rows)) } ?? .float2(0, 0)
        let mask = transition.maskImage
        let image = (destination ?? mask).map { image in [Shader.Argument.image(image)] } ?? []
        let variant = destination != nil ? "image" : mask != nil ? "mask" : "clear"
        func shader(_ record: some TransitionRecord & BitwiseCopyable) -> Shader {
            Shader(
                function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "transition_\(type(of: record).name)_\(variant)"),
                arguments: [
                    .boundingRect, .data(withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) }), .float(transitionProgress(progress)), .float(share == .arriving ? 1 : 0),
                    .floatArray(resolved.grid?.values ?? []), grid
                ] + EffectDraw.destinationColorProbes.map(Shader.Argument.color) + image)
        }
        return .layer(shader(resolved.record), maxSampleOffset: CGSize(width: resolved.reach.x, height: resolved.reach.y))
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

    private func resolve(at progress: CGFloat, size: CGSize, share: Share = .whole, context: EffectContext, budget: EffectBudget, sampled: Bool = false) -> Resolved {
        func flow(toward edge: SwiftUI.Edge) -> SIMD2<Float> {
            let outward = edge.physical(in: context.isRTL ? .rightToLeft : .leftToRight).outwardNormal
            return SIMD2(Float(outward.dx), Float(outward.dy))
        }
        func length(along flow: SIMD2<Float>) -> CGFloat { flow.y == 0 ? size.width : size.height }
        let p = Double(transitionProgress(progress))
        let extent = SIMD2(Double(max(1, size.width)), Double(max(1, size.height)))
        let taps = { (count: Int) in UInt32(max(1, min(48, Int(Double(min(max(1, count), 48)) * budget.sampleScale)))) }
        func ink(_ color: Color?, _ side: Share) -> SIMD4<Float> { color.flatMap { color in share == .whole || share == side ? context.resolveLinearSRGB(color) : nil } ?? .zero }
        let rect = { (value: CGRect) in SIMD4(Float(value.minX / extent.x), Float(value.minY / extent.y), Float(value.width / extent.x), Float(value.height / extent.y)) }

        return switch self {
        case .liquidWipe(let edge, let amplitude, let refraction, let feather, let meniscus, let frequency, let seed, let highlight, let highlightWidth):
            {
                let flow = flow(toward: edge.opposite)
                let length = length(along: flow)
                let band = meniscus.fraction(of: length)
                let reach = band > 0 ? positive(refraction) : 0
                let feather = feather.fraction(of: length)
                let record = LiquidWipe(
                    highlight: context.resolveLinearSRGB(highlight), flow: flow, amplitude: min(positive(amplitude), (1 + 2 * feather) / .pi), reach: reach, feather: feather, band: band,
                    frequency: positive(frequency), seed: seed, highlightWidth: highlightWidth.fraction(of: length))
                return Resolved(record, reach: SIMD2(Double(abs(flow.x) * reach), Double(abs(flow.y) * reach)))
            }()
        case .genie(let edge, let place, let pinch, let lift):
            Resolved(
                GenieWarp(
                    flow: flow(toward: edge), target: transitionProgress(place), pinch: min(transitionProgress(pinch), Float(1).nextDown), lift: min(transitionProgress(lift), Float(1).nextDown)),
                reach: extent)
        case .crosswarp(let edge, let compression, let curvature, let feather):
            {
                let flow = flow(toward: edge.opposite)
                let length = length(along: flow)
                let record = Crosswarp(
                    flow: flow, compression: min(transitionProgress(compression), Float(1).nextDown), curvature: positive(curvature), feather: feather.fraction(of: length),
                    pixel: max(Float.ulpOfOne, Float(1.5 * context.pixelLength / max(1, length))))
                return Resolved(record, reach: SIMD2(Double(abs(flow.x)), Double(abs(flow.y))) * extent)
            }()
        case .swirl(let radius, let angle, let center, let falloff):
            {
                let radius = max(Float.ulpOfOne, positive(radius))
                let turn = Float(angle.radians)
                let record = Swirl(center: center.normalized, radius: radius, angle: turn.isFinite ? turn : 0, falloff: falloff.isFinite ? max(falloff, Float.ulpOfOne) : 2)
                let support = min(extent.x, extent.y) * Double(radius)
                return Resolved(record, reach: SIMD2(min(extent.x, 2 * support), min(extent.y, 2 * support)))
            }()
        case .pixelate(let block, let steps):
            {
                let envelope = sin(.pi * p)
                let share = steps.map { count in (envelope * Double(max(1, count))).rounded(.up) / Double(max(1, count)) } ?? envelope
                let width = 1 + (max(1, positive(block)) - 1) * Float(share)
                return Resolved(Pixelate(block: width), reach: SIMD2(repeating: Double(width) / 2))
            }()
        case .radialSweep(let feather, let center, let start, let clockwise):
            {
                let turn = Turn(about: center.normalized, over: extent, from: start, clockwise: clockwise)
                return Resolved(RadialSweep(center: center.normalized, start: turn.start, direction: clockwise ? 1 : -1, feather: positive(feather), span: turn.span))
            }()
        case .windDissolve(let edge, let distance, let grain, let feather, let seed, let noise):
            {
                let flow = flow(toward: edge.opposite)
                let turned = flow.y == 0 ? SIMD2(positive(grain.width), positive(grain.height)) : SIMD2(positive(grain.height), positive(grain.width))
                let record = WindDissolve(
                    flow: flow, grain: simd_clamp(turned, SIMD2(repeating: Float(context.pixelLength)), SIMD2<Float>(extent)), reach: positive(distance), noise: transitionProgress(noise),
                    feather: positive(feather), seed: seed)
                return Resolved(record, reach: SIMD2(Double(abs(flow.x)), Double(abs(flow.y))) * Double(positive(distance)) * p)
            }()
        case .geometricGrid(let cell, let stagger, let feather, let order, let power, let inverted):
            Resolved(
                GeometricGrid(
                    order: sampled ? .sampled : order.record(at: context.time, over: extent), cell: max(Float(context.pixelLength), positive(cell)), stagger: positive(stagger),
                    feather: positive(feather), power: min(max(1, power), 16), inverted: inverted ? 1 : 0), reach: SIMD2(repeating: Double(positive(cell))), grid: order.grid)
        case .fluidDust(let edge, let drift, let frequency, let seed, let noise, let feather):
            Resolved(
                FluidDust(flow: flow(toward: edge.opposite), drift: positive(drift), noise: transitionProgress(noise), feather: positive(feather), frequency: positive(frequency), seed: seed),
                reach: SIMD2(repeating: Double(positive(drift)) * p))
        case .linearCrossfade(let weight): Resolved(LinearCrossfade(highlightWeight: positive(weight)))
        case .mapWipe(let map, let softness, let edge, let inverted):
            Resolved(
                MapWipe(
                    leading: ink(edge?.leading, .arriving), trailing: ink(edge?.trailing, .arriving), map: sampled ? .sampled : map.record(at: context.time, over: extent),
                    softness: Float(max(0, softness)), edge: edge.map { edge in Float(max(0, edge.width)) } ?? 0, inverted: inverted ? 1 : 0, refraction: positive(edge?.refraction ?? 0)),
                reach: SIMD2(repeating: Double(positive(edge?.refraction ?? 0))), grid: map.grid)
        case .containerMorph(let from, let to, let fromRadius, let toRadius, let overlap, let shadow, let feather):
            Resolved(
                ContainerMorph(
                    fromRect: rect(from), toRect: rect(to), shadow: context.resolveLinearSRGB(shadow), fromRadius: Float(max(0, fromRadius)), toRadius: Float(max(0, toRadius)),
                    overlap: transitionProgress(overlap), pixelLength: Float(context.pixelLength), shadowFeather: Float(max(0, feather))), reach: extent)
        case .displaceCrossfade(let displacement, let strength, let angle):
            {
                let shift = max(0, strength)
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
                    ground: ink(color, .leaving), map: sampled ? .sampled : delay.record(at: context.time, over: extent), count: SIMD2<Float>(count), angle: Float(axis.radians),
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
    fileprivate func record(at time: Double, over extent: SIMD2<Double>) -> TransitionMap {
        switch self {
        case .coverage(let coverage, let angle, let influence):
            TransitionMap(coverage: coverage.record(at: time), origin: .zero, angle: Float(angle.radians), frequency: 0, kind: .coverage, seed: 0, influence: transitionProgress(influence))
        case .direction(let angle): TransitionMap(coverage: CoverageRecord(), origin: .zero, angle: Float(angle.radians), frequency: 0, kind: .direction, seed: 0, influence: 0)
        case .radial(let center): TransitionMap(coverage: CoverageRecord(), origin: center.normalized, angle: 0, frequency: 0, kind: .radial, seed: 0, influence: 0)
        case .clock(let center, let start):
            {
                let turn = Turn(about: center.normalized, over: extent, from: start)
                return TransitionMap(coverage: CoverageRecord(), origin: center.normalized, angle: turn.start, frequency: turn.span, kind: .clock, seed: 0, influence: 0)
            }()
        case .blinds(let count, let angle, let stagger):
            TransitionMap(coverage: CoverageRecord(), origin: .zero, angle: Float(angle.radians), frequency: Float(max(1, count)), kind: .blinds, seed: 0, influence: positive(stagger))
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
            let reach = max(0, radius) * max(0, sin(CGFloat(p) * .pi))
            let texels = (2 * ceil(reach / aperture.squeeze) + 1) * (2 * ceil(reach) + 1)
            let samples = UInt32(min(CGFloat(min(max(1, taps), 256)), texels))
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
            let record = DepthPush(distance: Float(max(0, strength)), angle: Float(direction.radians), steps: UInt32(samples))
            try encodePaired(record, frame: frame, from: source, to: destination, into: output, graph: &graph, maps: (fromDepth, toDepth, nil))
        case .shardBreak(let prepared): try prepared.encode(from: source, to: destination, into: output, frame: frame, context: context, graph: &graph)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func positive(_ value: CGFloat) -> Float { Float(value).isFinite ? max(0, Float(value)) : 0 }

internal func transitionProgress(_ value: CGFloat) -> Float { value.isFinite ? Float(min(max(value, 0), 1)) : 0 }

extension UnitPoint { fileprivate var normalized: SIMD2<Float> { SIMD2(transitionProgress(x), transitionProgress(y)) } }

// --- [RECORDS]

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
            case (nil, .bgr10a2Unorm): .init(space: .displayP3)
            default: .init(space: .extendedLinearDisplayP3)
            }
        }
        self.init(
            progress: progress, source: resolve(pixels.source, source.pixelFormat), destination: destination.map { resolve(pixels.destination, $0.pixelFormat) } ?? PixelEncoding(),
            output: resolve(pixels.output, output.pixelFormat))
    }
}

// --- [ENCODING]

extension PixelEncoding {
    fileprivate var filtersLinearly: Bool {
        switch (encoding, alpha) {
        case (.displayP3, _), (.srgb, _), (_, .straight): false
        case (.linearSRGB, _), (.linearDisplayP3, _), (.linearBT2020, _): true
        }
    }
}

private func encodePaired(
    _ record: some TransitionRecord & BitwiseCopyable, frame: TransitionFrame, from source: any MTLTexture, to destination: (any MTLTexture)?, into output: any MTLTexture, graph: inout PassGraph,
    maps: ((any MTLTexture)?, (any MTLTexture)?, (any MTLTexture)?) = (nil, nil, nil), filtering radius: CGFloat? = nil
) throws(RenderingError) {
    try output.validateWrite(inputs: [source, destination, maps.0, maps.1, maps.2].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
    let filterable = { (image: any MTLTexture, pixels: PixelEncoding, graph: inout PassGraph) throws(RenderingError) in
        switch radius {
        case let radius? where frame.progress > 0 && frame.progress < 1: try filterablePyramid(image, pixels: pixels, radius: radius, graph: &graph)
        default: (texture: image, pixels: pixels)
        }
    }
    let from = try filterable(source, frame.source, &graph)
    let to = try destination.map { image throws(RenderingError) in try filterable(image, frame.destination, &graph) }
    let filtered = TransitionFrame(progress: frame.progress, source: from.pixels, destination: to?.pixels ?? frame.destination, output: frame.output)
    let pass = EffectLibrary.pass(
        "pair_\(type(of: record).name)_kernel", textures: [output, from.texture, to?.texture, maps.0, maps.1, maps.2], buffers: [.value(filtered), .value(record)],
        constants: [0: .bool(!output.device.supports32BitFloatFiltering)])
    try EffectLibrary.encode([pass], into: &graph)
}

private func filterablePyramid(_ source: any MTLTexture, pixels: PixelEncoding, radius: CGFloat, graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pixels: PixelEncoding) {
    let footprint = min(max(1, radius), CGFloat(max(source.width, source.height)))
    let levels = Int(ceil(log2(footprint))) + 1
    switch source.textureType {
    case .type2D where source.device === graph.commandQueue.device && !source.isFramebufferOnly: ()
    default: throw .unmet(.textureType(source.textureType))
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
            case nil: throw .unavailable(.texture(width: image.width, height: image.height))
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
