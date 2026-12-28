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

internal protocol TransitionRecord: Sendable {
    static var name: String { get }

    var bytes: Data { get }
    var frame: EffectsLayout.shader_transition_frame { get set }
    var delayGrid: CGSize? { get }

    init()

    func passes(from inputs: [(any MTLTexture)?], into output: any MTLTexture, graph: inout PassGraph) throws(RenderingError) -> [Pass]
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

        var pictured: Float { self == .arriving ? -1 : 0 }
    }

    public let progress: Double
    public let size: CGSize
    public let context: EffectContext
    public let budget: EffectBudget
    internal var readsField = false

    internal var extent: SIMD2<Double> { SIMD2(Double(max(1, size.width)), Double(max(1, size.height))) }

    internal func flow(toward edge: SwiftUI.Edge) -> SIMD2<Float> {
        let outward = edge.physical(in: context.isRTL ? .rightToLeft : .leftToRight).outwardNormal
        return SIMD2(Float(outward.dx), Float(outward.dy))
    }

    internal func length(along flow: SIMD2<Float>) -> CGFloat { flow.y == 0 ? size.width : size.height }

    internal func reach(along flow: SIMD2<Float>) -> SIMD2<Double> { SIMD2(Double(abs(flow.x)), Double(abs(flow.y))) }

    internal func record(of map: ImageTransition.Map) -> shader_order {
        switch (readsField, map) {
        case (true, .coverage):
            var record = map.record(at: context.time)
            record.coverage.kind = .constant
            return record
        case (true, _): return .sampled
        case (false, _): return map.record(at: context.time)
        }
    }

    internal var side: Float { Float(min(extent.x, extent.y)) }

    internal func taps(_ count: Int) -> UInt32 {
        let limit = min(48, Int(shader_transition_limit.taps.rawValue))
        return UInt32(min(max(1, Int(Double(min(max(1, count), limit)) * budget.sampleScale)), limit))
    }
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

    internal func layer(
        at progress: CGFloat, in size: CGSize, to destination: Image? = nil, separation: CGFloat = 0, share: TransitionStage.Share = .whole, context: EffectContext, budget: EffectBudget
    ) -> InlinePass {
        let held = transitionProgress(progress)
        let stage = TransitionStage(progress: Double(held), size: size, context: context, budget: budget)
        let draw = budget.prefersTransitionCrossfade ? ImageTransition.LinearCrossfade().draw(in: stage) : draw(in: stage)
        func shader<Record: TransitionRecord>(_ stated: Record) -> Shader {
            var record = stated
            record.frame.progress = held
            let arguments: [Shader.Argument] = [
                .data(record.bytes), .floatArray((draw.grid?.vectors ?? []).flatMap { vector in [vector.x, vector.y] }), .float2(Float(draw.grid?.columns ?? 0), Float(draw.grid?.rows ?? 0))
            ]
            let name = Record.name
            let coverage = draw.coverage?.picture(in: size)
            let (image, pictured): (Image, Float) =
                switch (record.delayGrid, destination, coverage, share) {
                case (let grid?, let target, let mask, let side) where held > 0 && held < 1:
                    (
                        delayImage(
                            size: grid, extent: stage.extent, destination: target, function: "\(name)_delays_view",
                            arguments: arguments + [.float(Float(context.pixelLength)), .image(mask?.image ?? EffectDraw.blank)]), target == nil ? side.pictured : 1
                    )
                case (_, let target?, let mask?, _) where held > 0 && held < 1: (maskedDestination(target, coverage: mask, extent: stage.extent), 2)
                case (_, let target?, _, _): (target, 1)
                case (_, nil, let mask, let side): (mask?.image ?? EffectDraw.blank, side.pictured)
                }
            return Shader(
                function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "\(name)_view"),
                arguments: [.boundingRect] + arguments + EffectDraw.destinationColorProbes.map(Shader.Argument.color) + [.image(image), .float2(pictured, Float(separation))])
        }
        let reach = CGSize(width: min(size.width, draw.reach.x), height: min(size.height, draw.reach.y) + abs(separation))
        return .layer(shader(draw.record), maxSampleOffset: reach)
    }

    // --- [ENCODING]

    public func encode(
        from source: any MTLTexture, progress: CGFloat, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil, field: (any MTLTexture)? = nil,
        pixels: (source: metal_pixel_encoding?, destination: metal_pixel_encoding?, output: metal_pixel_encoding?) = (nil, nil, nil), context: EffectContext = .idle, budget: EffectBudget = .full
    ) throws(RenderingError) {
        let fades = budget.prefersTransitionCrossfade
        let field = fades ? nil : field
        let stage = TransitionStage(
            progress: Double(transitionProgress(progress)), size: CGSize(width: output.width, height: output.height), context: context, budget: budget, readsField: field != nil)
        let draw = fades ? ImageTransition.LinearCrossfade().draw(in: stage) : draw(in: stage)
        let usesField = stage.progress > 0 && stage.progress < 1
        try RenderingError.require(!usesField || draw.coverage?.readsPicture != true || field != nil, .requiredInput)
        try RenderingError.require(field == nil || draw.readsField, .effectCase)
        let map: (any MTLTexture)?
        switch (field, draw.grid, draw.coverage) {
        case _ where !usesField: map = nil
        case (let field?, _, let coverage?) where coverage.readsPicture:
            let raster = try Coverage.Raster(field).record(fit: coverage.pictureFit)
            let baked = try graph.effectTexture(like: output, format: .r16Float, label: "Transition.Coverage")
            try EffectLibrary.encode([EffectLibrary.pass("coverage_raster", textures: [baked, field], buffers: [.value(raster)])], into: &graph)
            map = baked
        case (let field?, _, _): map = field
        case (nil, let grid?, _): map = try grid.texture(on: output.device)
        case (nil, nil, let coverage?) where !coverage.needsLight:
            var mask = coverage.record(at: context.time)
            mask.inverted = 0
            let baked = try graph.effectTexture(like: output, format: .r16Float, label: "Transition.Coverage")
            try EffectDraw(CoverageFunction.coverage, mask).encode(source: nil, destination: baked, context: context, into: &graph)
            map = baked
        default: map = nil
        }
        let frame = EffectsLayout.shader_transition_frame(pixels, progress: Float(stage.progress), from: source, to: destination, into: output)
        try encodePair(draw.record, frame: frame, from: source, to: destination, into: output, graph: &graph, maps: (map, nil, nil), filtering: draw.footprint)
    }
}

internal func transitionProgress(_ value: CGFloat) -> Float { value.isFinite ? Float(min(max(value, 0), 1)) : 0 }

private func maskedDestination(_ image: Image, coverage: (image: Image, fit: Coverage.ImageFit), extent: SIMD2<Double>) -> Image {
    let size = CGSize(width: extent.x.rounded(.up), height: extent.y.rounded(.up))
    let target = CGRect(origin: .zero, size: size)
    let mask = target.offsetBy(dx: 0, dy: size.height)
    return Image(size: CGSize(width: size.width, height: size.height * 2), colorMode: .extendedLinear) { context in
        context.draw(image, in: target)
        let resolved = context.resolve(coverage.image)
        let ratios = (size.width / max(resolved.size.width, 1), size.height / max(resolved.size.height, 1))
        let fitted = { (scale: CGFloat) in
            let width = resolved.size.width * scale
            let height = resolved.size.height * scale
            return CGRect(x: mask.midX - width / 2, y: mask.midY - height / 2, width: width, height: height)
        }
        let frame =
            switch coverage.fit {
            case .stretch: mask
            case .contain: fitted(min(ratios.0, ratios.1))
            case .cover: fitted(max(ratios.0, ratios.1))
            }
        context.clip(to: Path(mask), style: FillStyle(antialiased: false))
        context.draw(resolved, in: frame)
    }
}

private func delayImage(size: CGSize, extent: SIMD2<Double>, destination: Image?, function: String, arguments: [Shader.Argument]) -> Image {
    let picture = destination == nil ? CGSize.zero : CGSize(width: extent.x.rounded(.up), height: extent.y.rounded(.up))
    let sheet = CGSize(width: max(size.width, picture.width), height: size.height + picture.height)
    var delays = Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: function), arguments: arguments)
    delays.dithersColor = false
    let shading = GraphicsContext.Shading.shader(delays)
    return Image(size: sheet, colorMode: .extendedLinear) { context in
        context.fill(Path(CGRect(origin: .zero, size: size)), with: shading, style: FillStyle(antialiased: false))
        switch destination {
        case let image?: context.draw(image, in: CGRect(origin: CGPoint(x: 0, y: size.height), size: picture))
        case nil: ()
        }
    }
}

// --- [RECORDS]

extension TransitionRecord {
    var delayGrid: CGSize? { nil }

    func passes(from inputs: [(any MTLTexture)?], into output: any MTLTexture, graph _: inout PassGraph) throws(RenderingError) -> [Pass] {
        [transitionPass(Self.name, from: inputs, into: output, buffers: [.bytes(Array(bytes), accesses: [])])]
    }
}
extension TransitionRecord where Self: BitwiseCopyable { var bytes: Data { Data(elements: [self]) } }

extension shader_order_transition: TransitionRecord { static let name = "transition_order" }
extension shader_camera_transition: TransitionRecord { static let name = "transition_camera" }
extension shader_container_transition: TransitionRecord { static let name = "transition_container" }
extension shader_genie_transition: TransitionRecord { static let name = "transition_genie" }
extension shader_prism_transition: TransitionRecord {
    static let name = "transition_prism"

    var delayGrid: CGSize? { stagger > 0 && order.coverage.kind != .light ? CGSize(width: CGFloat(count.x), height: CGFloat(count.y)) : nil }

    func passes(from inputs: [(any MTLTexture)?], into output: any MTLTexture, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        var prism = self
        prism.extent = SIMD2(Float(output.width), Float(output.height))
        let samples = min(max(Int(frame.taps), Int(shader_prism_samples)), Int(shader_transition_lanes))
        let width = Int(shader_transition_lanes) >> (Int.bitWidth - (samples - 1).leadingZeroBitCount)
        let grid = Pass.Grid.cooperative(MTLSize(width: (output.width + width - 1) / width, height: output.height, depth: 1), simdgroups: 1)
        let record = Pass.Argument.value(prism)
        func draw(_ delays: (any MTLTexture)?) -> Pass { transitionPass(Self.name, from: [inputs[0], inputs[1], delays, nil, nil], into: output, buffers: [record], grid: grid) }
        switch (stagger, frame.progress) {
        case (0, _), (_, 0), (_, 1): return [draw(nil)]
        default:
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: Int(count.x), height: Int(count.y), mipmapped: false)
            descriptor.usage = [.shaderWrite, .shaderRead]
            descriptor.storageMode = .private
            let delays = try graph.texture(descriptor, label: "Prism.Delays")
            return [transitionPass("\(Self.name)_delays", from: inputs, into: delays, buffers: [record]), draw(delays)]
        }
    }
}
extension shader_panel_transition: TransitionRecord { static let name = "transition_panel" }
extension shader_page_transition: TransitionRecord { static let name = "transition_page" }
extension shader_morph_transition: TransitionRecord { static let name = "transition_morph" }
extension shader_parallax_transition: TransitionRecord { static let name = "transition_parallax" }

// --- [PAIRS]

extension EffectsLayout.shader_transition_frame {
    internal init(
        _ pixels: (source: metal_pixel_encoding?, destination: metal_pixel_encoding?, output: metal_pixel_encoding?), progress: Float, from source: any MTLTexture, to destination: (any MTLTexture)?,
        into output: any MTLTexture
    ) {
        func resolve(_ encoding: metal_pixel_encoding?, _ format: MTLPixelFormat) -> metal_pixel_encoding {
            switch (encoding, format) {
            case (let value?, _): value.stored(in: format)
            case (nil, _) where format.appliesSRGBTransfer: .init(encoding: .linear_srgb, alpha: .premultiplied)
            case (nil, .r8Unorm), (nil, .rg8Unorm), (nil, .rgba8Unorm), (nil, .bgra8Unorm): .init(space: .sRGB)
            case (nil, .bgr10a2Unorm): .init(space: .displayP3)
            default: .init(space: .extendedLinearDisplayP3)
            }
        }
        self.init()
        self.progress = progress
        self.source = resolve(pixels.source, source.pixelFormat)
        self.destination = destination.map { image in resolve(pixels.destination, image.pixelFormat) } ?? metal_pixel_encoding()
        self.output = resolve(pixels.output, output.pixelFormat)
        taps = 1
        shutter.interval = 1
    }
}

extension metal_pixel_encoding {
    fileprivate var filtersLinearly: Bool {
        switch (encoding, alpha) {
        case (.display_p3, _), (.srgb, _), (_, .straight): false
        case (.linear_srgb, _), (.linear_display_p3, _), (.linear_bt2020, _): true
        }
    }
}

internal func encodePair(
    _ stated: some TransitionRecord, frame: EffectsLayout.shader_transition_frame, from source: any MTLTexture, to destination: (any MTLTexture)?, into output: any MTLTexture, graph: inout PassGraph,
    maps: ((any MTLTexture)?, (any MTLTexture)?, (any MTLTexture)?) = (nil, nil, nil), filtering radius: CGFloat? = nil
) throws(RenderingError) {
    let filterable = { (image: any MTLTexture, pixels: metal_pixel_encoding, graph: inout PassGraph) throws(RenderingError) in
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
    let passes = try record.passes(from: [from.texture, to?.texture, maps.0, maps.1, maps.2], into: output, graph: &graph)
    try EffectLibrary.encode(passes, into: &graph)
}

private func transitionPass(_ name: String, from inputs: [(any MTLTexture)?], into output: any MTLTexture, buffers: [Pass.Argument], grid: Pass.Grid? = nil) -> Pass {
    EffectLibrary.pass(name, textures: [output] + inputs, buffers: buffers, constants: [0: .bool(!output.device.supports32BitFloatFiltering)], grid: grid)
}

private func filterablePyramid(
    _ source: any MTLTexture, pixels: metal_pixel_encoding, radius: CGFloat, graph: inout PassGraph
) throws(RenderingError) -> (texture: any MTLTexture, pixels: metal_pixel_encoding) {
    let footprint = min(max(1, radius), CGFloat(max(source.width, source.height)))
    let levels = Int(ceil(log2(footprint))) + 1
    let needsFilterableFormat = !source.device.supports32BitFloatFiltering && [.r32Float, .rg32Float, .rgba32Float].contains(source.pixelFormat)
    let linearize = !pixels.filtersLinearly || needsFilterableFormat
    switch (levels, linearize) {
    case (...source.mipmapLevelCount, false): return (source, pixels)
    default:
        let format = linearize ? PixelContract.sdr.pixelFormat(for: .working) : source.pixelFormat
        let pyramid = try MipPyramid(width: source.width, height: source.height, pixelFormat: format, levels: levels, in: &graph)
        var origin = shader_order_transition()
        (origin.frame.source, origin.frame.taps, origin.frame.shutter.interval) = (pixels, 1, 1)
        let passes = try pyramid.passes { base throws(RenderingError) in
            switch (linearize, source.makeTextureView(pixelFormat: source.pixelFormat, textureType: .type2D, levels: 0..<1, slices: 0..<1)) {
            case (true, _): transitionPass(shader_order_transition.name, from: [source, nil, nil, nil, nil], into: base, buffers: [.value(origin)])
            case (false, let first?): Pass.copy(from: first, to: base)
            case (false, nil): throw .unavailable(.texture(width: source.width, height: source.height))
            }
        }
        try EffectLibrary.encode(passes, into: &graph)
        return (pyramid.texture, linearize ? metal_pixel_encoding() : pixels)
    }
}
