internal import CoreFoundation
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private protocol TransitionRecord: Sendable { static var name: String { get } }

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
        let texture: any MTLTexture =
            switch device.makeTexture(descriptor: descriptor) {
            case let texture?: texture
            case nil: throw .init(.unavailable(.texture(width: columns, height: rows)))
            }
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
    public struct Pixels: Sendable {
        public let space: PixelColorSpace
        public let alpha: ImageTexture.Alpha

        public init(space: PixelColorSpace, alpha: ImageTexture.Alpha = .premultiplied) {
            self.space = space
            self.alpha = alpha
        }

        public init?(contract: PixelContract, role: ColorRole) {
            let space = contract.colorSpaceName(for: role).flatMap { name in PixelColorSpace.allCases.first { CFEqual($0.name, name) } }
            switch (space, contract.alphaMode(for: role)) {
            case (let space?, .premultiplied): self.init(space: space, alpha: .premultiplied)
            case (let space?, .unpremultiplied): self.init(space: space, alpha: .straight)
            case (let space?, .none): self.init(space: space, alpha: .opaque)
            default: return nil
            }
        }

        private static func storage(_ format: MTLPixelFormat) -> Self {
            let space: PixelColorSpace =
                switch format {
                case _ where format.appliesSRGBTransfer: .sRGB
                case .r8Unorm, .rg8Unorm, .rgba8Unorm, .bgra8Unorm: .sRGB
                case PixelContract.sdr.drawablePixelFormat: PixelContract.sdr.drawableColorSpace
                default: .extendedLinearDisplayP3
                }
            return Self(space: space)
        }

        internal func stored(in format: MTLPixelFormat) -> TransitionPixels {
            let association: TransitionAlpha =
                switch alpha {
                case .premultiplied: .premultiplied
                case .straight: .straight
                case .opaque: .opaque
                }
            return TransitionPixels(encoding: space.stored(in: format).displayEncoding, alpha: association)
        }

        fileprivate static func frame(
            _ pixels: (source: Self?, destination: Self?, output: Self?), progress: Float, from source: any MTLTexture, to destination: (any MTLTexture)?, into output: any MTLTexture
        ) -> TransitionFrame {
            TransitionFrame(
                progress: progress, source: (pixels.source ?? .storage(source.pixelFormat)).stored(in: source.pixelFormat),
                destination: destination.map { image in (pixels.destination ?? .storage(image.pixelFormat)).stored(in: image.pixelFormat) } ?? TransitionPixels(),
                output: (pixels.output ?? .storage(output.pixelFormat)).stored(in: output.pixelFormat))
        }
    }

    public enum Map: Equatable, Sendable {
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

        public init(width: CGFloat, leading: Color, trailing: Color) {
            self.width = width
            self.leading = leading
            self.trailing = trailing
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

    case linearCrossfade(highlightWeight: CGFloat = 0)
    case mapWipe(Map, softness: CGFloat = 0.04, edge: Edge? = nil, inverted: Bool = false)
    case containerMorph(from: CGRect, to: CGRect, fromRadius: CGFloat = 12, toRadius: CGFloat = 20, overlap: CGFloat = 0.65, shadow: Color = .clear, shadowFeather: CGFloat = 8)
    case displaceCrossfade(Displacement = .noise(), strength: CGFloat = 24, angle: Angle = .zero)
    case crossZoom(center: UnitPoint = .center, strength: CGFloat = 0.65, taps: Int = 14, seed: UInt32 = 1)
    case whipPan(angle: Angle = .zero, distance: CGFloat = 100, blur: CGFloat = 0.28, taps: Int = 16, seed: UInt32 = 1)
    case pageCurl(corner: Corner = .bottomTrailing, radius: CGFloat = 28, back: Color = .white.opacity(0.7), shadow: CGFloat = 0.35)
    case tileFlip(columns: Int = 8, rows: Int? = nil, axis: Angle = .zero, delay: Map = .direction(.degrees(35)), delayAmount: CGFloat = 0.35, perspective: CGFloat = 0.35, ground: Color = .clear)
    case panelFold(folds: Int = 6, axis: Angle = .zero, depth: CGFloat = 0.35, shade: CGFloat = 0.45)

    public struct Frame: InlineSurfaceEffect {
        public let transition: ImageTransition
        public let progress: CGFloat
        public let destination: Image?

        public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
            transition.pass(in: size, progress: progress, destination: destination, context: context, budget: budget)
        }
    }

    public func frame(at progress: CGFloat, to destination: Image? = nil) -> Frame { Frame(transition: self, progress: progress, destination: destination) }

    internal func pass(in size: CGSize, progress: CGFloat, destination: Image?, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let transition = budget.prefersTransitionCrossfade ? Self.linearCrossfade() : self
        let resolved = transition.resolve(at: progress, size: size, context: context, budget: budget)
        let grid = resolved.grid.map { grid in Shader.Argument.float2(Float(grid.columns), Float(grid.rows)) } ?? .float2(0, 0)
        let image = destination.map { image in [Shader.Argument.image(image)] } ?? []
        func shader(_ record: some TransitionRecord & BitwiseCopyable) -> Shader {
            Shader(
                function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "transition_\(type(of: record).name)_\(destination == nil ? "clear" : "image")"),
                arguments: [.boundingRect, .data(withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) }), .float(transitionProgress(progress)), .floatArray(resolved.grid?.values ?? []), grid]
                    + EffectDraw.destinationColorProbes.map(Shader.Argument.color) + image)
        }
        return .layer(shader(resolved.record), maxSampleOffset: CGSize(width: resolved.reach.x, height: resolved.reach.y))
    }

    public func encode(
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil, field: (any MTLTexture)? = nil,
        pixels: (source: Pixels?, destination: Pixels?, output: Pixels?) = (nil, nil, nil), context: EffectContext = .idle, budget: EffectBudget = .full
    ) throws(RenderingError) {
        let (transition, field) = budget.prefersTransitionCrossfade ? (Self.linearCrossfade(), nil) : (self, field)
        let frame = Pixels.frame(pixels, progress: transitionProgress(progress), from: source, to: destination, into: output)
        let resolved = transition.resolve(at: progress, size: CGSize(width: output.width, height: output.height), context: context, budget: budget, sampled: field != nil)
        try RenderingError.require(field == nil || transition.readsField, .effectCase)
        let map: (any MTLTexture)? =
            switch (field, resolved.grid) {
            case (let field?, _): field
            case (nil, let grid?): try grid.texture(on: output.device)
            case (nil, nil): nil
            }
        try encodePaired(resolved.record, frame: frame, from: source, to: destination, into: output, graph: &graph, maps: (map, nil, nil), filtering: transition.minifies ? 0 : nil)
    }

    private var readsField: Bool {
        switch self {
        case .mapWipe, .displaceCrossfade, .tileFlip: true
        case .linearCrossfade, .containerMorph, .crossZoom, .whipPan, .pageCurl, .panelFold: false
        }
    }

    private var minifies: Bool {
        switch self {
        case .crossZoom, .whipPan: true
        case .linearCrossfade, .mapWipe, .containerMorph, .displaceCrossfade, .pageCurl, .tileFlip, .panelFold: false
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
        let p = Double(transitionProgress(progress))
        let extent = SIMD2(Double(max(1, size.width)), Double(max(1, size.height)))
        let taps = { (count: Int) in UInt32(max(1, min(48, Int(Double(min(max(1, count), 48)) * budget.sampleScale)))) }
        let rect = { (value: CGRect) in SIMD4(Float(value.minX / extent.x), Float(value.minY / extent.y), Float(value.width / extent.x), Float(value.height / extent.y)) }

        return switch self {
        case .linearCrossfade(let weight): Resolved(LinearCrossfade(highlightWeight: transitionProgress(weight)))
        case .mapWipe(let map, let softness, let edge, let inverted):
            Resolved(
                MapWipe(
                    leading: edge.map { edge in context.resolveLinearSRGB(edge.leading) } ?? .zero, trailing: edge.map { edge in context.resolveLinearSRGB(edge.trailing) } ?? .zero,
                    map: sampled ? .sampled : map.record, softness: Float(max(0, softness)), edge: edge.map { edge in Float(max(0, edge.width)) } ?? 0, inverted: inverted ? 1 : 0), grid: map.grid)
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
        case .crossZoom(let center, let strength, let count, let seed):
            {
                let center = center.normalized
                let magnitude = Double(max(0, strength))
                let envelope = sin(.pi * p)
                let zoom = 1 / (1 + magnitude * envelope)
                let reach = (1 - zoom) * (1 + 0.5 * envelope) * extent * SIMD2(Double(max(center.x, 1 - center.x)), Double(max(center.y, 1 - center.y)))
                return Resolved(CrossZoom(center: center, strength: Float(magnitude), taps: taps(count), seed: seed), reach: reach)
            }()
        case .whipPan(let angle, let distance, let blur, let count, let seed):
            {
                let eased = p * p * (3 - 2 * p)
                let velocity = 6 * p * (1 - p)
                let distance = abs(Double(distance))
                let blur = max(0, Double(blur))
                let reach = distance * (eased + velocity * blur / 2) * SIMD2(abs(cos(angle.radians)), abs(sin(angle.radians)))
                return Resolved(WhipPan(distance: Float(distance), angle: Float(angle.radians), blur: Float(blur), taps: taps(count), seed: seed), reach: reach)
            }()
        case .pageCurl(let corner, let radius, let back, let shadow):
            {
                let radius = max(0.5, Double(radius))
                let record = PageCurl(back: context.resolveLinearSRGB(back), corner: corner.position(isRTL: context.isRTL).normalized, radius: Float(radius), shadow: transitionProgress(shadow))
                return Resolved(record, reach: SIMD2(repeating: radius * .pi) * extent / hypot(extent.x, extent.y))
            }()
        case .tileFlip(let columns, let rows, let axis, let delay, let amount, let perspective, let color):
            {
                let columns = min(max(columns, 1), 512)
                let rows = min(max(rows ?? Int((CGFloat(columns) * CGFloat(extent.y / extent.x)).rounded()), 1), 512)
                let count = SIMD2(Double(columns), Double(rows))
                let record = TileFlip(
                    ground: context.resolveLinearSRGB(color), map: sampled ? .sampled : delay.record, count: SIMD2<Float>(count), angle: Float(axis.radians), perspective: Float(max(0, perspective)),
                    delay: min(0.95, transitionProgress(amount)))
                return Resolved(record, reach: extent / count, grid: delay.grid)
            }()
        case .panelFold(let folds, let axis, let depth, let shade):
            {
                let folds = min(max(folds, 1), 128)
                let direction = SIMD2(abs(cos(axis.radians)), abs(sin(axis.radians)))
                let record = PanelFold(folds: Float(folds), angle: Float(axis.radians), depth: Float(max(0, depth)), shade: transitionProgress(shade))
                return Resolved(record, reach: direction * (direction.x + direction.y) * extent / Double(folds))
            }()
        }
    }
}

extension ImageTransition.Map {
    fileprivate var record: TransitionMap {
        switch self {
        case .direction(let angle): TransitionMap(origin: .zero, angle: Float(angle.radians), frequency: 0, kind: .direction, seed: 0)
        case .radial(let center): TransitionMap(origin: center.normalized, angle: 0, frequency: 0, kind: .radial, seed: 0)
        case .clock(let center, let start): TransitionMap(origin: center.normalized, angle: Float(start.radians), frequency: 0, kind: .clock, seed: 0)
        case .blinds(let count, let angle): TransitionMap(origin: .zero, angle: Float(angle.radians), frequency: Float(max(1, count)), kind: .blinds, seed: 0)
        case .grid(let count): TransitionMap(origin: .zero, angle: 0, frequency: Float(max(1, count)), kind: .grid, seed: 0)
        case .noise(let frequency, let seed): TransitionMap(origin: .zero, angle: 0, frequency: Float(max(0.01, frequency)), kind: .noise, seed: seed)
        case .sampled: .sampled
        }
    }

    fileprivate var grid: TransitionFieldGrid? {
        switch self {
        case .sampled(let grid): grid
        case .direction, .radial, .clock, .blinds, .grid, .noise: nil
        }
    }
}

extension TransitionMap { fileprivate static let sampled = Self(origin: .zero, angle: 0, frequency: 0, kind: .sampled, seed: 0) }

extension TransitionPixels {
    fileprivate var filtersLinearly: Bool {
        switch (encoding, alpha) {
        case (.displayP3, _), (.srgb, _), (_, .straight): false
        case (.linearSRGB, _), (.linearDisplayP3, _): true
        }
    }
}

extension UnitPoint { fileprivate var normalized: SIMD2<Float> { SIMD2(transitionProgress(x), transitionProgress(y)) } }

public enum RenderedImageTransition: Sendable {
    public struct Aperture: Equatable, Sendable {
        public let blades: Int
        public let rotation: Angle
        public let roundness: CGFloat
        public let obstruction: CGFloat
        public let squeeze: CGFloat

        public init(blades: Int = 7, rotation: Angle = .zero, roundness: CGFloat = 0.35, obstruction: CGFloat = 0, squeeze: CGFloat = 1) {
            self.blades = min(max(3, blades), 64)
            self.rotation = rotation
            self.roundness = CGFloat(transitionProgress(roundness))
            self.obstruction = CGFloat(min(0.99, transitionProgress(obstruction)))
            self.squeeze = min(max(squeeze, 0.125), 8)
        }
    }

    case bokehDissolve(aperture: Aperture = Aperture(), radius: CGFloat = 33, highlightGain: CGFloat = 0.45, seed: UInt32 = 1)
    case flowMorph(forward: any MTLTexture, backward: any MTLTexture, confidence: (any MTLTexture)? = nil, strength: CGFloat = 1, consistency: CGFloat = 0.015, maximumTravel: CGFloat = 0.4)
    case depthPush(from: any MTLTexture, to: any MTLTexture, direction: Angle = .zero, strength: CGFloat = 80, steps: Int = 24)
    case shardBreak(ShardTransition.Prepared)

    public func encode(
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil,
        pixels: (source: ImageTransition.Pixels?, destination: ImageTransition.Pixels?, output: ImageTransition.Pixels?) = (nil, nil, nil), context: EffectContext = .idle, budget: EffectBudget = .full
    ) throws(RenderingError) {
        let p = transitionProgress(progress)
        let frame = ImageTransition.Pixels.frame(pixels, progress: p, from: source, to: destination, into: output)
        switch self {
        case _ where budget.prefersTransitionCrossfade:
            try ImageTransition.linearCrossfade().encode(from: source, progress: progress, into: output, graph: &graph, to: destination, pixels: pixels, context: context, budget: budget)
        case .bokehDissolve(let aperture, let radius, let highlightGain, let seed):
            let reach = max(0, radius) * budget.sampleScale
            let iris = IrisParameters(
                blades: Int32(aperture.blades), rotation: Float(aperture.rotation.radians), roundness: Float(aperture.roundness), obstruction: Float(aperture.obstruction),
                squeeze: Float(aperture.squeeze), circumradius: 1)
            let record = BokehDissolve(iris: iris, radius: Float(reach), highlightGain: Float(max(0, highlightGain)), seed: seed)
            try encodePaired(record, frame: frame, from: source, to: destination, into: output, graph: &graph, filtering: reach * sin(CGFloat(p) * .pi) / min(1, aperture.squeeze))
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

extension EffectBudget {
    fileprivate var prefersTransitionCrossfade: Bool {
        switch self {
        case .reduced, .still, .minimal: true
        case .balanced, .full, .paused: false
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func transitionProgress(_ value: CGFloat) -> Float { value.isFinite ? Float(min(max(value, 0), 1)) : 0 }

private func encodePaired(
    _ record: some TransitionRecord & BitwiseCopyable, frame: TransitionFrame, from source: any MTLTexture, to destination: (any MTLTexture)?, into output: any MTLTexture, graph: inout PassGraph,
    maps: ((any MTLTexture)?, (any MTLTexture)?, (any MTLTexture)?) = (nil, nil, nil), filtering radius: CGFloat? = nil
) throws(RenderingError) {
    let filterable = { (image: any MTLTexture, pixels: TransitionPixels, graph: inout PassGraph) throws(RenderingError) in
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

private func filterablePyramid(
    _ source: any MTLTexture, pixels: TransitionPixels, radius: CGFloat, graph: inout PassGraph
) throws(RenderingError) -> (texture: any MTLTexture, pixels: TransitionPixels) {
    let footprint = min(max(1, radius / 5), CGFloat(max(source.width, source.height)))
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
        let pyramid: any MTLTexture =
            switch source.device.makeTexture(descriptor: descriptor) {
            case let texture?: texture
            case nil: throw .init(.unavailable(.texture(width: source.width, height: source.height)))
            }
        graph.residency.retain(pyramid)
        let base = { (image: any MTLTexture) throws(RenderingError) -> any MTLTexture in
            switch image.makeTextureView(pixelFormat: image.pixelFormat, textureType: .type2D, levels: 0..<1, slices: 0..<1) {
            case let level?: level
            case nil: throw .init(.unavailable(.texture(width: image.width, height: image.height)))
            }
        }
        let origin = TransitionFrame(progress: 0, source: pixels, destination: TransitionPixels(), output: TransitionPixels())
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
        return (pyramid, linearize ? TransitionPixels() : pixels)
    }
}
