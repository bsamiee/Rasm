public import CoreGraphics
public import Encoding
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShaderLayout
public import SwiftUI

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

    fileprivate func texture(on device: any MTLDevice) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: columns, height: rows, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let texture: any MTLTexture =
            switch device.makeTexture(descriptor: descriptor) {
            case .some(let texture): texture
            case .none: throw .init(subject: "TransitionFieldGrid", reason: .resourceCreationFailed("Transition field texture"))
            }
        values.withUnsafeBytes { bytes in
            unsafe bytes.baseAddress.map { address in
                unsafe texture.replace(region: MTLRegionMake2D(0, 0, columns, rows), mipmapLevel: 0, withBytes: address, bytesPerRow: columns * MemoryLayout<SIMD2<Float>>.stride)
            }
        }
        return texture
    }
}

public enum ImageTransition: Equatable, Sendable {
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
        case topLeading, topTrailing, bottomLeading, bottomTrailing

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
        let frame = transition.resolve(at: progress, size: size, context: context, budget: budget)
        let bytes = withUnsafeBytes(of: frame.uniforms) { raw in unsafe Data(raw) }
        let field = frame.field?.values ?? []
        let suffix = destination == nil ? "clear" : "image"
        let name = "transition_\(frame.name.rawValue)_\(suffix)"
        let shaders: [Shader.Argument] = [.boundingRect, .data(bytes), .floatArray(field), .workingColors(frame.uniforms.tint, frame.uniforms.ground)] + (destination.map { [.image($0)] } ?? [])
        let shader = Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: name), arguments: shaders)
        return .layer(shader, maxSampleOffset: CGSize(width: frame.reach.x, height: frame.reach.y))
    }

    public func encode(
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil, field: (any MTLTexture)? = nil,
        context: EffectContext = .idle, budget: EffectBudget = .full
    ) throws(DomainError<MetalPipelineReason>) {
        let transition = budget.prefersTransitionCrossfade ? Self.linearCrossfade() : self
        let frame = transition.resolve(at: progress, size: CGSize(width: output.width, height: output.height), context: context, budget: budget)
        let (uniforms, input): (PairedTransitionUniforms, (any MTLTexture)?) = try { () throws(DomainError<MetalPipelineReason>) in
            switch (budget.prefersTransitionCrossfade ? nil : field, transition) {
            case (.some(let texture), .mapWipe), (.some(let texture), .displaceCrossfade), (.some(let texture), .tileFlip):
                var uniforms = frame.uniforms
                uniforms.field = .texture
                return (uniforms, texture)
            case (.some, _): throw DomainError<MetalPipelineReason>(subject: frame.name.rawValue, reason: .invalidPassUsage("This transition has no external field"))
            case (.none, _):
                var uniforms = frame.uniforms
                uniforms.field = frame.field == nil ? uniforms.field : .texture
                return (uniforms, try frame.field.map { value throws(DomainError<MetalPipelineReason>) in try value.texture(on: output.device) })
            }
        }()
        try dispatchEffectKernel("pair_\(frame.name.rawValue)_kernel", uniforms: uniforms, output: output, reads: [source, destination, input, nil], graph: &graph)
    }

    private enum Name: String {
        case linearCrossfade = "linear_crossfade"
        case mapWipe = "map_wipe"
        case containerMorph = "container_morph"
        case displaceCrossfade = "displace_crossfade"
        case crossZoom = "cross_zoom"
        case whipPan = "whip_pan"
        case pageCurl = "page_curl"
        case tileFlip = "tile_flip"
        case panelFold = "panel_fold"
    }

    private func resolve(
        at progress: CGFloat, size: CGSize, context: EffectContext, budget: EffectBudget
    ) -> (name: Name, uniforms: PairedTransitionUniforms, reach: SIMD2<Double>, field: TransitionFieldGrid?) {
        let p = transitionProgress(progress)
        let extent = SIMD2(Double(max(1, size.width)), Double(max(1, size.height)))
        let pixel = context.pixelLength
        let span = Double.pi * Double(p)
        let taps = { (count: Int) in UInt32(max(1, min(48, Int(Double(min(max(1, count), 48)) * budget.sampleScale)))) }
        let point = { (value: UnitPoint) in SIMD2(transitionProgress(value.x), transitionProgress(value.y)) }
        let rect = { (value: CGRect) in SIMD4(Float(value.minX / extent.x), Float(value.minY / extent.y), Float(value.width / extent.x), Float(value.height / extent.y)) }

        let specification: (name: Name, uniforms: PairedTransitionUniforms, reach: SIMD2<Double>, field: TransitionFieldGrid?) =
            switch self {
            case .linearCrossfade(let weight): (.linearCrossfade, .init(progress: p, parameters: SIMD4(transitionProgress(weight), 0, 0, 0)), .zero, nil)
            case .mapWipe(let map, let softness, let edge, let inverted):
                {
                    let mapped = map.parameters
                    let width = edge.map { edge in Float(max(0, edge.width)) } ?? 0
                    let uniforms = PairedTransitionUniforms(
                        progress: p, parameters: SIMD4(Float(max(0, softness)), width, 0, 0), timing: mapped.timing, tint: edge.map { edge in context.resolveRGBA(edge.leading) } ?? .zero,
                        ground: edge.map { edge in context.resolveRGBA(edge.trailing) } ?? .zero, field: mapped.field, grid: mapped.grid, seed: mapped.seed, inverted: inverted)
                    return (.mapWipe, uniforms, .zero, mapped.grid)
                }()
            case .containerMorph(let from, let to, let fromRadius, let toRadius, let overlap, let shadow, let feather):
                (
                    .containerMorph,
                    .init(
                        progress: p, parameters: SIMD4(Float(max(0, fromRadius)), Float(max(0, toRadius)), transitionProgress(overlap), Float(pixel)), timing: SIMD4(0, 0, 0, Float(max(0, feather))),
                        fromRect: rect(from), toRect: rect(to), tint: context.resolveRGBA(shadow)), extent, nil
                )
            case .displaceCrossfade(let displacement, let strength, let angle):
                {
                    let shift = max(0, strength) * budget.sampleScale
                    let (field, grid, frequency, seed, blur): (PairedTransitionField, TransitionFieldGrid?, Float, UInt32, CGFloat) =
                        switch displacement {
                        case .noise(let frequency, let seed): (.vectorNoise, nil, Float(max(0.01, frequency)), seed, 0)
                        case .luminance(let radius): (.luminance, nil, 0, 0, max(1, radius))
                        case .sampled(let grid): (.samples, grid, 0, 0, 0)
                        }
                    let uniforms = PairedTransitionUniforms(
                        progress: p, parameters: SIMD4(Float(shift), Float(angle.radians), Float(blur), 0), timing: SIMD4(0, 0, 0, frequency), field: field, grid: grid, seed: seed)
                    let reach = SIMD2(repeating: Double(shift) * sqrt(2) * Double(p)) + SIMD2(repeating: Double(blur)) * (extent / min(extent.x, extent.y))
                    return (.displaceCrossfade, uniforms, reach, grid)
                }()
            case .crossZoom(let center, let strength, let count, let seed):
                {
                    let center = point(center)
                    let magnitude = Double(max(0, strength))
                    let envelope = sin(span)
                    let zoom = 1 / (1 + magnitude * envelope)
                    let reach = (1 - zoom) * (1 + 0.5 * envelope) * extent * SIMD2(Double(max(center.x, 1 - center.x)), Double(max(center.y, 1 - center.y)))
                    let uniforms = PairedTransitionUniforms(progress: p, parameters: SIMD4(Float(magnitude), 0, 0, 0), timing: SIMD4(0, center.x, center.y, 0), taps: taps(count), seed: seed)
                    return (.crossZoom, uniforms, reach, nil)
                }()
            case .whipPan(let angle, let distance, let blur, let count, let seed):
                {
                    let position = Double(p)
                    let eased = position * position * (3 - 2 * position)
                    let velocity = 6 * position * (1 - position)
                    let distance = abs(Double(distance))
                    let blur = max(0, Double(blur))
                    let reach = distance * (eased + velocity * blur / 2) * SIMD2(abs(cos(angle.radians)), abs(sin(angle.radians)))
                    let uniforms = PairedTransitionUniforms(progress: p, parameters: SIMD4(Float(distance), Float(angle.radians), Float(blur), 0), taps: taps(count), seed: seed)
                    return (.whipPan, uniforms, reach, nil)
                }()
            case .pageCurl(let corner, let radius, let back, let shadow):
                {
                    let center = point(corner.position(isRTL: context.isRTL))
                    let radius = max(0.5, Double(radius))
                    let reach = SIMD2(repeating: radius * .pi) * extent / hypot(extent.x, extent.y)
                    let uniforms = PairedTransitionUniforms(
                        progress: p, parameters: SIMD4(Float(radius), transitionProgress(shadow), 0, 0), timing: SIMD4(0, center.x, center.y, 0), tint: context.resolveRGBA(back))
                    return (.pageCurl, uniforms, reach, nil)
                }()
            case .tileFlip(let columns, let rows, let axis, let delay, let amount, let perspective, let color):
                {
                    let columns = min(max(columns, 1), 512)
                    let rows = min(max(rows ?? Int((CGFloat(columns) * CGFloat(extent.y / extent.x)).rounded()), 1), 512)
                    let count = SIMD2(Double(columns), Double(rows))
                    let mapped = delay.parameters
                    let uniforms = PairedTransitionUniforms(
                        progress: p, parameters: SIMD4(Float(columns), Float(rows), Float(axis.radians), Float(max(0, perspective))), timing: mapped.timing,
                        fromRect: SIMD4(0, 0, 0, min(0.95, transitionProgress(amount))), ground: context.resolveRGBA(color), field: mapped.field, grid: mapped.grid, seed: mapped.seed)
                    return (.tileFlip, uniforms, extent / count, mapped.grid)
                }()
            case .panelFold(let folds, let axis, let depth, let shade):
                {
                    let folds = min(max(folds, 1), 128)
                    let direction = SIMD2(abs(cos(axis.radians)), abs(sin(axis.radians)))
                    let reach = direction * (direction.x + direction.y) * extent / Double(folds)
                    let uniforms = PairedTransitionUniforms(progress: p, parameters: SIMD4(Float(folds), Float(axis.radians), Float(max(0, depth)), transitionProgress(shade)))
                    return (.panelFold, uniforms, reach, nil)
                }()
            }
        return specification
    }
}

extension ImageTransition.Map {
    fileprivate var parameters: (field: PairedTransitionField, timing: SIMD4<Float>, seed: UInt32, grid: TransitionFieldGrid?) {
        switch self {
        case .direction(let angle): (.direction, SIMD4(Float(angle.radians), 0, 0, 0), 0, nil)
        case .radial(let center): (.radial, SIMD4(0, transitionProgress(center.x), transitionProgress(center.y), 0), 0, nil)
        case .clock(let center, let angle): (.clock, SIMD4(Float(angle.radians), transitionProgress(center.x), transitionProgress(center.y), 0), 0, nil)
        case .blinds(let count, let angle): (.blinds, SIMD4(Float(angle.radians), 0, 0, Float(max(1, count))), 0, nil)
        case .grid(let count): (.grid, SIMD4(0, 0, 0, Float(max(1, count))), 0, nil)
        case .noise(let frequency, let seed): (.noise, SIMD4(0, 0, 0, Float(max(0.01, frequency))), seed, nil)
        case .sampled(let grid): (.samples, .zero, 0, grid)
        }
    }
}

extension PairedTransitionUniforms {
    internal init(
        progress: Float, parameters: SIMD4<Float> = .zero, timing: SIMD4<Float> = .zero, fromRect: SIMD4<Float> = .zero, toRect: SIMD4<Float> = .zero, tint: SIMD4<Float> = .zero,
        ground: SIMD4<Float> = .zero, field: PairedTransitionField = .direction, grid: TransitionFieldGrid? = nil, taps: UInt32 = 1, seed: UInt32 = 0, inverted: Bool = false, fieldPacking: UInt32 = 0
    ) {
        self.init(
            parameters: parameters, timing: timing, fromRect: fromRect, toRect: toRect, tint: tint, ground: ground,
            fieldSize: grid.map { grid in SIMD2(UInt32(grid.columns), UInt32(grid.rows)) } ?? .zero, progress: progress, taps: taps, field: field, seed: seed, invert: inverted ? 1 : 0,
            fieldPacking: fieldPacking)
    }
}

extension Shader.Argument {
    internal static func workingColors(_ colors: SIMD4<Float>...) -> Self { .colorArray([Color(.sRGBLinear, white: 0.5)] + colors.map(EffectContext.color(inLinearDisplayP3:))) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func transitionProgress(_ value: CGFloat) -> Float { value.isFinite ? Float(min(max(value, 0), 1)) : 0 }

// --- [MODELS] --------------------------------------------------------------------------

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
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil, context: EffectContext = .idle,
        budget: EffectBudget = .full
    ) throws(DomainError<MetalPipelineReason>) {
        let p = transitionProgress(progress)
        switch self {
        case _ where budget.prefersTransitionCrossfade:
            try ImageTransition.linearCrossfade().encode(from: source, progress: progress, into: output, graph: &graph, to: destination, context: context, budget: budget)
        case .bokehDissolve(let aperture, let radius, let highlightGain, let seed):
            let reach = max(0, radius) * budget.sampleScale
            let footprint = reach * sin(CGFloat(p) * .pi) / min(1, aperture.squeeze)
            let from = try bokehPyramid(source, radius: footprint, graph: &graph)
            let to = try destination.map { source throws(DomainError<MetalPipelineReason>) in try bokehPyramid(source, radius: footprint, graph: &graph) }
            let uniforms = PairedTransitionUniforms(
                progress: p, parameters: SIMD4(Float(reach), Float(max(0, highlightGain)), Float(aperture.roundness), Float(aperture.squeeze)),
                timing: SIMD4(Float(aperture.rotation.radians), 0, 0, Float(aperture.obstruction)), taps: UInt32(aperture.blades), seed: seed)
            try dispatchEffectKernel("pair_bokeh_dissolve_kernel", uniforms: uniforms, output: output, reads: [from, to], graph: &graph)
        case .flowMorph(let forward, let backward, let confidence, let strength, let consistency, let maximumTravel):
            let uniforms = PairedTransitionUniforms(progress: p, parameters: SIMD4(Float(max(0.0001, consistency)), transitionProgress(strength), Float(max(0.0002, maximumTravel)), 0))
            try dispatchEffectKernel("pair_flow_morph_kernel", uniforms: uniforms, output: output, reads: [source, destination, forward, backward, confidence], graph: &graph)
        case .depthPush(let fromDepth, let toDepth, let direction, let strength, let steps):
            let samples = min(64, max(4, Int(Double(min(64, max(4, steps))) * budget.sampleScale)))
            let uniforms = PairedTransitionUniforms(
                progress: p, parameters: SIMD4(Float(max(0, strength) * budget.sampleScale), Float(direction.radians), 0, 0), field: .texture, taps: UInt32(samples), fieldPacking: 1)
            try dispatchEffectKernel("pair_depth_push_kernel", uniforms: uniforms, output: output, reads: [source, destination, fromDepth, toDepth], graph: &graph)
        case .shardBreak(let prepared): try prepared.encode(from: source, to: destination, progress: p, into: output, context: context, graph: &graph)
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

private func bokehPyramid(_ source: any MTLTexture, radius: CGFloat, graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
    let footprint = min(max(1, radius / 5), CGFloat(max(source.width, source.height)))
    let levels = Int(ceil(log2(footprint))) + 1
    switch source.textureType {
    case .type2D where source.device === graph.commandQueue.device && !source.isFramebufferOnly: break
    default: throw .init(subject: "BokehDissolve", reason: .invalidPassUsage("The source must be a readable two-dimensional texture on the graph device"))
    }
    switch levels {
    case ...source.mipmapLevelCount: return source
    default:
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: source.pixelFormat, width: source.width, height: source.height, mipmapped: true)
        descriptor.mipmapLevelCount = min(descriptor.mipmapLevelCount, levels)
        descriptor.storageMode = .private
        descriptor.usage = .shaderRead
        let pyramid: any MTLTexture =
            switch source.device.makeTexture(descriptor: descriptor) {
            case .some(let texture): texture
            case .none: throw .init(subject: "BokehDissolve", reason: .resourceCreationFailed("Bokeh mip pyramid"))
            }
        graph.residency.retain(source)
        graph.residency.retain(pyramid)
        let dependencies = [PassResourceUsage(resource: source, access: .read(stages: .blit)), PassResourceUsage(resource: pyramid, access: .write(stages: .blit))]
        try graph.computePass(label: "Bokeh mip pyramid", usages: dependencies) { scope in
            scope.encoder.copy(sourceTexture: source, sourceSlice: 0, sourceLevel: 0, destinationTexture: pyramid, destinationSlice: 0, destinationLevel: 0, sliceCount: 1, levelCount: 1)
            scope.barrier(afterEncoderStages: .blit, beforeEncoderStages: .blit)
            scope.encoder.generateMipmaps(texture: pyramid)
        }
        return pyramid
    }
}
