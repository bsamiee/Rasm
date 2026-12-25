internal import CasePathsCore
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
    case order
    case camera
    case container
    case genie
    case prism
    case panel
    case page

    var name: String { "transition_\(rawValue)_view" }
    var usage: Shader.UsageType { .layerEffect }
}

internal protocol TransitionRecord: Sendable {
    static var name: String { get }

    var bytes: Data { get }
    var frame: EffectsLayout.TransitionFrame { get set }
    var reversed: Self { get }

    init()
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

    internal func ink(_ color: Color?, drawnBy side: Share) -> SIMD4<Float> { color.flatMap { color in share == .whole || share == side ? context.resolveLinearSRGB(color) : nil } ?? .zero }

    internal func record(of map: ImageTransition.Map) -> OrderUniforms { readsField && map.shape?.readsPicture != true ? .sampled : map.record(at: context.time, over: extent) }

    internal var side: Float { Float(min(extent.x, extent.y)) }

    internal func taps(_ count: Int) -> UInt32 { UInt32(min(max(1, Int(Double(min(max(1, count), 48)) * budget.sampleScale)), 48)) }
}

public struct TransitionDraw: Sendable {
    internal let record: any TransitionRecord
    internal let reach: SIMD2<Double>
    internal let coverage: Coverage?
    internal let grid: TransitionFieldGrid?
    internal let readsField: Bool
    internal let footprint: CGFloat?

    internal init<Record: TransitionRecord>(
        reach: SIMD2<Double> = .zero, order: ImageTransition.Map? = nil, grid: TransitionFieldGrid? = nil, readsField: Bool = false, footprint: CGFloat? = nil, _ fill: (inout Record) -> Void
    ) {
        var record = Record()
        record.frame.taps = 1
        record.frame.shutter.interval = 1
        fill(&record)
        self.record = record
        self.reach = reach
        self.coverage = order?.shape
        self.grid = order?.sampled ?? grid
        self.readsField = readsField || order != nil
        self.footprint = footprint
    }
}

public struct TransitionFrame<Base: PairedTransition>: InlineSurfaceEffect {
    public let transition: Base
    public let progress: CGFloat
    public let destination: Image?

    public var drivers: EffectDriver { transition.drivers }
    public var authoredColors: Set<Color> { transition.authoredColors }

    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass { transition.layer(at: progress, in: size, to: destination, context: context, budget: budget) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PairedTransition {
    public var drivers: EffectDriver { [] }
    public var authoredColors: Set<Color> { [] }
    public var readsPicture: Bool { false }

    public func with(_ edit: (inout Self) -> Void) -> Self {
        var copy = self
        edit(&copy)
        return copy
    }

    public func frame(at progress: CGFloat, to destination: Image? = nil) -> TransitionFrame<Self> { TransitionFrame(transition: self, progress: progress, destination: destination) }

    // --- [DRAWING]

    internal func layer(at progress: CGFloat, in size: CGSize, to destination: Image? = nil, share: TransitionStage.Share = .whole, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let held = share == .arriving ? 1 - transitionProgress(progress) : transitionProgress(progress)
        let stage = TransitionStage(progress: Double(held), size: size, context: context, budget: budget, share: share)
        let fades = budget.prefersTransitionCrossfade || (destination != nil && readsPicture)
        let draw = fades ? ImageTransition.LinearCrossfade().draw(in: stage) : draw(in: stage)
        let image = destination ?? draw.coverage?.picture(in: size)?.image ?? EffectDraw.blank
        func shader(_ stated: some TransitionRecord) -> Shader {
            var record = share == .arriving ? stated.reversed : stated
            record.frame.progress = held
            return Shader(
                function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "transition_\(type(of: record).name)_view"),
                arguments: [
                    .boundingRect, .data(record.bytes), .floatArray((draw.grid?.vectors ?? []).flatMap { vector in [vector.x, vector.y] }),
                    .float2(Float(draw.grid?.columns ?? 0), Float(draw.grid?.rows ?? 0))
                ] + EffectDraw.destinationColorProbes.map(Shader.Argument.color) + [.image(image), .float(destination == nil ? 0 : 1)])
        }
        return .layer(shader(draw.record), maxSampleOffset: CGSize(width: draw.reach.x, height: draw.reach.y))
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
        let frame = EffectsLayout.TransitionFrame(pixels, progress: Float(stage.progress), from: source, to: destination, into: output)
        try encodePair(draw.record, frame: frame, from: source, to: destination, into: output, graph: &graph, maps: (map, nil, nil), filtering: draw.footprint)
    }
}

internal func transitionProgress(_ value: CGFloat) -> Float { value.isFinite ? Float(min(max(value, 0), 1)) : 0 }

// --- [RECORDS]

extension TransitionRecord { var reversed: Self { self } }
extension TransitionRecord where Self: BitwiseCopyable { var bytes: Data { Data(elements: [self]) } }

extension OrderTransition: TransitionRecord {
    static var name: String { TransitionFunction.order.rawValue }

    var reversed: Self {
        var turned = self
        turned.order.inverted = 1 - order.inverted
        return turned
    }
}
extension CameraTransition: TransitionRecord { static var name: String { TransitionFunction.camera.rawValue } }
extension ContainerTransition: TransitionRecord { static var name: String { TransitionFunction.container.rawValue } }
extension GenieTransition: TransitionRecord { static var name: String { TransitionFunction.genie.rawValue } }
extension PrismTransition: TransitionRecord { static var name: String { TransitionFunction.prism.rawValue } }
extension PanelTransition: TransitionRecord { static var name: String { TransitionFunction.panel.rawValue } }
extension PageTransition: TransitionRecord { static var name: String { TransitionFunction.page.rawValue } }
extension MorphTransition: TransitionRecord { static var name: String { "morph" } }
extension ParallaxTransition: TransitionRecord { static var name: String { "parallax" } }

// --- [PAIRS]

extension EffectsLayout.TransitionFrame {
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
        self.init()
        self.progress = progress
        self.source = resolve(pixels.source, source.pixelFormat)
        self.destination = destination.map { image in resolve(pixels.destination, image.pixelFormat) } ?? PixelEncoding()
        self.output = resolve(pixels.output, output.pixelFormat)
        taps = 1
        shutter.interval = 1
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
    _ stated: some TransitionRecord, frame: EffectsLayout.TransitionFrame, from source: any MTLTexture, to destination: (any MTLTexture)?, into output: any MTLTexture, graph: inout PassGraph,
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
    var record = stated
    record.frame.progress = frame.progress
    (record.frame.source, record.frame.destination, record.frame.output) = (from.pixels, to?.pixels ?? frame.destination, frame.output)
    try EffectLibrary.encode(
        [transitionPass(type(of: record).name, from: [from.texture, to?.texture, maps.0, maps.1, maps.2], into: output, buffers: [.bytes(Array(record.bytes), accesses: [])])], into: &graph)
}

internal func transitionPass(_ name: String, from inputs: [(any MTLTexture)?], into output: any MTLTexture, buffers: [Pass.Argument]) -> Pass {
    EffectLibrary.pass("transition_\(name)", textures: [output] + inputs, buffers: buffers, constants: [0: .bool(!output.device.supports32BitFloatFiltering)])
}

private func filterablePyramid(_ source: any MTLTexture, pixels: PixelEncoding, radius: CGFloat, graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pixels: PixelEncoding) {
    let footprint = min(max(1, radius), CGFloat(max(source.width, source.height)))
    let levels = Int(ceil(log2(footprint))) + 1
    let needsFilterableFormat = !source.device.supports32BitFloatFiltering && [.r32Float, .rg32Float, .rgba32Float].contains(source.pixelFormat)
    let linearize = !pixels.filtersLinearly || needsFilterableFormat
    switch (levels, linearize) {
    case (...source.mipmapLevelCount, false): return (source, pixels)
    default:
        let format = linearize ? PixelContract.sdr.pixelFormat(for: .working) : source.pixelFormat
        let pyramid = try MipPyramid(width: source.width, height: source.height, pixelFormat: format, levels: levels, in: &graph)
        var origin = OrderTransition()
        (origin.frame.source, origin.frame.taps, origin.frame.shutter.interval) = (pixels, 1, 1)
        let passes = try pyramid.passes { base throws(RenderingError) in
            switch (linearize, source.makeTextureView(pixelFormat: source.pixelFormat, textureType: .type2D, levels: 0..<1, slices: 0..<1)) {
            case (true, _): transitionPass(OrderTransition.name, from: [source, nil, nil, nil, nil], into: base, buffers: [.value(origin)])
            case (false, let first?): Pass.copy(from: first, to: base)
            case (false, nil): throw .unavailable(.texture(width: source.width, height: source.height))
            }
        }
        try EffectLibrary.encode(passes, into: &graph)
        return (pyramid.texture, linearize ? PixelEncoding() : pixels)
    }
}
