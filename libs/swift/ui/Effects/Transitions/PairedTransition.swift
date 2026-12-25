public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum TransitionFunction: String, EffectFunction {
    case linearCrossfade = "linear_crossfade"
    case mapWipe = "map_wipe"
    case containerMorph = "container_morph"
    case displaceCrossfade = "displace_crossfade"
    case crossZoom = "cross_zoom"
    case whipPan = "whip_pan"
    case pageCurl = "page_curl"
    case tileFlip = "tile_flip"
    case panelFold = "panel_fold"
    case liquidWipe = "liquid_wipe"
    case genie = "genie_warp"
    case crosswarp
    case swirl
    case pixelate
    case radialSweep = "radial_sweep"
    case windDissolve = "wind_dissolve"
    case geometricGrid = "geometric_grid"
    case fluidDust = "fluid_dust"

    var name: String { "transition_\(rawValue)" }
    var usage: Shader.UsageType { .layerEffect }
}

public nonisolated protocol PairedTransition: Transition, Equatable, Sendable {
    var drivers: EffectDriver { get }
    var authoredColors: Set<Color> { get }
    var readsPicture: Bool { get }

    func draw(in stage: TransitionStage) -> TransitionDraw
}

public struct TransitionStage: Sendable {
    internal enum Share: Sendable {
        case whole
        case leaving
        case arriving
    }

    public let progress: Double
    public let size: CGSize
    public let context: EffectContext
    public let budget: EffectBudget
    internal var share: Share = .whole
    internal var readsField = false

    internal var extent: SIMD2<Double> { SIMD2(Double(max(1, size.width)), Double(max(1, size.height))) }

    internal func flow(toward edge: SwiftUI.Edge) -> SIMD2<Float> {
        let outward = edge.physical(in: context.isRTL ? .rightToLeft : .leftToRight).outwardNormal
        return SIMD2(Float(outward.dx), Float(outward.dy))
    }

    internal func length(along flow: SIMD2<Float>) -> CGFloat { flow.y == 0 ? size.width : size.height }

    internal func reach(along flow: SIMD2<Float>) -> SIMD2<Double> { SIMD2(Double(abs(flow.x)), Double(abs(flow.y))) }

    internal func ink(_ color: Color?, drawnBy side: Share) -> SIMD4<Float> {
        color.flatMap { color in share == .whole || share == side ? context.resolveLinearSRGB(color) : nil } ?? .zero
    }

    internal func record(of map: ImageTransition.Map) -> TransitionMap { readsField && map.shape?.readsPicture != true ? .sampled : map.record(at: context.time, over: extent) }
}

public struct TransitionDraw: Sendable {
    internal let function: TransitionFunction
    internal let argument: Pass.Argument
    internal let record: Data
    internal let reach: SIMD2<Double>
    internal let coverage: Coverage?
    internal let grid: TransitionFieldGrid?
    internal let readsField: Bool
    internal let minifies: Bool

    internal init(
        _ function: TransitionFunction, _ record: some BitwiseCopyable, reach: SIMD2<Double> = .zero, order: ImageTransition.Map? = nil, grid: TransitionFieldGrid? = nil, readsField: Bool = false,
        minifies: Bool = false
    ) {
        self.function = function
        self.argument = .value(record)
        self.record = Data(elements: [record])
        self.reach = reach
        self.coverage = order?.shape
        self.grid = order?.sampled ?? grid
        self.readsField = readsField || order != nil
        self.minifies = minifies
    }
}

public struct TransitionFrame<Base: PairedTransition>: DrawnEffect {
    public let transition: Base
    public let progress: CGFloat
    public let destination: Image?

    public var drivers: EffectDriver { transition.drivers }
    public var authoredColors: Set<Color> { transition.authoredColors }

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        transition.layer(at: progress, in: size, to: destination, context: context, budget: budget)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PairedTransition {
    public var drivers: EffectDriver { [] }
    public var authoredColors: Set<Color> { [] }
    public var readsPicture: Bool { false }

    public func frame(at progress: CGFloat, to destination: Image? = nil) -> TransitionFrame<Self> { TransitionFrame(transition: self, progress: progress, destination: destination) }

    // --- [DRAWING]

    internal func layer(
        at progress: CGFloat, in size: CGSize, to destination: Image? = nil, share: TransitionStage.Share = .whole, context: EffectContext, budget: EffectBudget
    ) -> EffectDraw {
        let stage = TransitionStage(progress: Double(transitionProgress(progress)), size: size, context: context, budget: budget, share: share)
        let fades = budget.prefersTransitionCrossfade || (destination != nil && readsPicture)
        let draw = fades ? ImageTransition.LinearCrossfade().draw(in: stage) : draw(in: stage)
        let second: TransitionSecond = share == .arriving ? .layer : destination == nil ? .cleared : .image
        let record = TransitionLayer(progress: Float(stage.progress), second: second, columns: UInt32(draw.grid?.columns ?? 0), rows: UInt32(draw.grid?.rows ?? 0))
        let padding = Data(count: (16 - draw.record.count % 16) % 16)
        return EffectDraw(
            draw.function, record, payload: draw.record + padding + Data(elements: draw.grid?.vectors ?? []), images: [destination ?? draw.coverage?.picture(in: size)?.image],
            reach: CGSize(width: draw.reach.x, height: draw.reach.y))
    }

    // --- [ENCODING]

    public func encode(
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil, field: (any MTLTexture)? = nil,
        pixels: (source: PixelEncoding?, destination: PixelEncoding?, output: PixelEncoding?) = (nil, nil, nil), context: EffectContext = .idle, budget: EffectBudget = .full
    ) throws(RenderingError) {
        let fades = budget.prefersTransitionCrossfade
        let field = fades ? nil : field
        let stage = TransitionStage(
            progress: Double(transitionProgress(progress)), size: CGSize(width: output.width, height: output.height), context: context, budget: budget, readsField: field != nil)
        let draw = fades ? ImageTransition.LinearCrossfade().draw(in: stage) : draw(in: stage)
        try RenderingError.require(draw.coverage?.readsPicture != true || field != nil, .requiredInput)
        try RenderingError.require(field == nil || draw.readsField, .effectCase)
        let map: (any MTLTexture)? =
            switch (field, draw.grid) {
            case (let field?, _): field
            case (nil, let grid?): try grid.texture(on: output.device)
            case (nil, nil): nil
            }
        let frame = PairFrame(pixels, progress: Float(stage.progress), from: source, to: destination, into: output)
        try encodePair(draw.function.rawValue, draw.argument, frame: frame, from: source, to: destination, into: output, graph: &graph, maps: (map, nil, nil), filtering: draw.minifies ? 0 : nil)
    }
}

internal func transitionProgress(_ value: CGFloat) -> Float { value.isFinite ? Float(min(max(value, 0), 1)) : 0 }

// --- [PAIRS]

extension PairFrame {
    internal init(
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

extension PixelEncoding {
    fileprivate var filtersLinearly: Bool {
        switch (encoding, alpha) {
        case (.displayP3, _), (.srgb, _), (_, .straight): false
        case (.linearSRGB, _), (.linearDisplayP3, _), (.linearBT2020, _): true
        }
    }
}

internal func encodePair(
    _ name: String, _ record: Pass.Argument, frame: PairFrame, from source: any MTLTexture, to destination: (any MTLTexture)?, into output: any MTLTexture, graph: inout PassGraph,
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
    let filtered = PairFrame(progress: frame.progress, source: from.pixels, destination: to?.pixels ?? frame.destination, output: frame.output)
    let pass = EffectLibrary.pass(
        "pair_\(name)_kernel", textures: [output, from.texture, to?.texture, maps.0, maps.1, maps.2], buffers: [.value(filtered), record],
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
        let format = linearize ? PixelContract.sdr.pixelFormat(for: .working) : source.pixelFormat
        let pyramid = try MipPyramid(width: source.width, height: source.height, pixelFormat: format, levels: levels, in: &graph)
        let origin = PairFrame(progress: 0, source: pixels, destination: PixelEncoding(), output: PixelEncoding())
        let passes = try pyramid.passes { base throws(RenderingError) in
            switch (linearize, source.makeTextureView(pixelFormat: source.pixelFormat, textureType: .type2D, levels: 0..<1, slices: 0..<1)) {
            case (true, _):
                EffectLibrary.pass("pair_\(TransitionFunction.linearCrossfade.rawValue)_kernel", textures: [base, source, nil, nil, nil, nil], buffers: [.value(origin), .value(LinearCrossfadeRecord())])
            case (false, let first?): Pass.copy(from: first, to: base)
            case (false, nil): throw .unavailable(.texture(width: source.width, height: source.height))
            }
        }
        try EffectLibrary.encode(passes, into: &graph)
        return (pyramid.texture, linearize ? PixelEncoding() : pixels)
    }
}
