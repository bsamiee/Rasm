public import CoreGraphics
internal import EffectsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public protocol RenderedTransition: Sendable { func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) }

@MemberwiseInit(.public) public struct TransitionMaps: Sendable {
    public var guide: (any MTLTexture)? = nil
    public var motion: (any MTLTexture)? = nil
    public var returning: (any MTLTexture)? = nil
    public var confidence: (any MTLTexture)? = nil
    public var sourceDepth: (any MTLTexture)? = nil
    public var destinationDepth: (any MTLTexture)? = nil
}

public struct TransitionPair: Sendable {
    public let source: any MTLTexture
    public let destination: (any MTLTexture)?
    public let output: any MTLTexture
    public let stage: TransitionStage
    public let maps: TransitionMaps
    public let pixels: (source: metal_pixel_encoding, destination: metal_pixel_encoding, output: metal_pixel_encoding)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderedTransition {
    public func with(_ edit: (inout Self) -> Void) -> Self {
        var copy = self
        edit(&copy)
        return copy
    }

    public func encode(
        from source: any MTLTexture, progress: Double, rate: Double? = nil, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil,
        reading maps: TransitionMaps = TransitionMaps(), pixels: (source: metal_pixel_encoding?, destination: metal_pixel_encoding?, output: metal_pixel_encoding?) = (nil, nil, nil),
        in frame: EffectFrame? = nil
    ) throws(RenderingError) {
        let stage = TransitionStage(progress: progress, rate: rate, frame: frame ?? EffectFrame(covering: output))
        let arriving = destination.map { image in metal_pixel_encoding.stated(pixels.destination, in: image.pixelFormat) } ?? .init()
        let pair = TransitionPair(
            source: source, destination: destination, output: output, stage: stage, maps: maps,
            pixels: (.stated(pixels.source, in: source.pixelFormat), arriving, .stated(pixels.output, in: output.pixelFormat)))
        try stage.frame.budget.prefersTransitionCrossfade ? PictureTransition<FlatGeometry>.crossfade.encode(pair, into: &graph) : encode(pair, into: &graph)
    }
}

extension metal_pixel_encoding {
    fileprivate static func stated(_ encoding: Self?, in format: MTLPixelFormat) -> Self {
        switch (encoding, format) {
        case (let value?, _): value.stored(in: format)
        case (nil, _) where format.appliesSRGBTransfer: .init(encoding: .init(), alpha: .premultiplied)
        case (nil, .r8Unorm), (nil, .rg8Unorm), (nil, .rgba8Unorm), (nil, .bgra8Unorm): .init(space: .sRGB)
        case (nil, .bgr10a2Unorm): .init(space: .displayP3)
        default: .init(space: .extendedLinearDisplayP3)
        }
    }

    fileprivate var filtersLinearly: Bool { encoding.transfer == .linear && alpha != .straight }
}

// --- [PICTURES]

extension PictureTransition: RenderedTransition {
    public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) {
        let (stage, maps, output) = (pair.stage, pair.maps, pair.output)
        var record = stated(in: stage)
        try RenderingError.require(maps.guide == nil || record.scene.wipe.influence > 0, .effectCase)
        try RenderingError.require(!stage.changes || Geometry.code != .morph || (maps.motion != nil && maps.returning != nil), .requiredInput)
        try RenderingError.require(!stage.changes || record.scene.camera.parallax == .zero || (maps.sourceDepth != nil && maps.destinationDepth != nil), .requiredInput)
        let arriving = try stage.changes ? arrival(record.scene.wipe, over: pair, into: &graph) : nil
        let drift = try maps.motion ?? motion.map { grid throws(RenderingError) in try grid.texture(on: output.device) }
        let extent = SIMD2(Float(output.width), Float(output.height))
        let footprint = withUnsafePointer(to: record) { transition in unsafe effect_transition_footprint(transition, extent) }
        let shrinks = stage.changes && (footprint > 1 || record.scene.frame.taps > 1)
        let filtered = { (image: any MTLTexture, pixels: metal_pixel_encoding, graph: inout PassGraph) throws(RenderingError) in
            try shrinks ? pyramid(image, pixels: pixels, footprint: footprint, graph: &graph) : (texture: image, pixels: pixels)
        }
        let first = try filtered(pair.source, pair.pixels.source, &graph)
        let second = try pair.destination.map { image throws(RenderingError) in try filtered(image, pair.pixels.destination, &graph) }
        (record.scene.frame.source, record.scene.frame.destination, record.scene.frame.output) = (first.pixels, second?.pixels ?? pair.pixels.destination, pair.pixels.output)
        record.scene.wipe.guide.kind = maps.guide != nil && record.scene.wipe.guide.kind == .light ? .constant : record.scene.wipe.guide.kind
        let fields: [effect_transition_role: (any MTLTexture)?] = [
            .first: first.texture, .second: second?.texture, .motion: drift, .returning: maps.returning, .confidence: maps.confidence, .first_depth: maps.sourceDepth,
            .second_depth: maps.destinationDepth, .guide: arriving
        ]
        let overlaps = fields.values.compactMap(\.self).contains { image in StorageIdentity.overlaps(image, output) }
        let target = try overlaps ? graph.effectTexture(like: output, label: "Transition.Picture") : output
        let plan = Pass.Plan(
            effect_transition_plan, record, size: SIMD2(output.width, output.height), reading: fields.compactMapValues(\.self).mapValues { image in .texture(image) },
            writing: [effect_transition_role.picture: .texture(target)], library: .bundle(EffectLibrary.bundle))
        _ = try graph.encode(plan)
        try graph.encode(overlaps ? ImagePresentation.copy(target, into: output) : [])
    }

    private func arrival(_ wipe: effect_transition_wipe, over pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) -> (any MTLTexture)? {
        func baked(_ draw: (any MTLTexture, inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) -> any MTLTexture {
            let field = try graph.effectTexture(like: pair.output, format: .r16Float, label: "Transition.Coverage")
            try draw(field, &graph)
            return field
        }
        switch (pair.maps.guide, guide?.grid, wipe.guide.kind) {
        case _ where wipe.influence <= 0: return nil
        case (let field?, _, .stretched), (let field?, _, .contained), (let field?, _, .covering):
            return try baked { target, graph throws(RenderingError) in
                let raster = try Coverage.Raster(field).record(fit: guide?.coverage?.pictureFit)
                try EffectLibrary.encode([EffectLibrary.pass("coverage_raster", textures: [target, field], buffers: [.value(raster)])], into: &graph)
            }
        case (let field?, _, _): return field
        case (nil, let grid?, _): return try grid.texture(on: pair.output.device)
        case (nil, nil, .stretched), (nil, nil, .contained), (nil, nil, .covering): throw .unmet(.requiredInput)
        case (nil, nil, .light): return nil
        default:
            return try baked { target, graph throws(RenderingError) in
                var shape = wipe.guide
                shape.inverted = 0
                try EffectDraw(CoverageFunction.coverage, shape).encode(source: nil, destination: target, in: EffectFrame(covering: target, context: pair.stage.frame.context), into: &graph)
            }
        }
    }
}

private func pyramid(_ source: any MTLTexture, pixels: metal_pixel_encoding, footprint: Float, graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pixels: metal_pixel_encoding)
{
    let levels = Int(log2(min(max(1, footprint), Float(max(source.width, source.height)))).rounded(.up)) + 1
    let needsFilterableFormat = !source.device.supports32BitFloatFiltering && [.r32Float, .rg32Float, .rgba32Float].contains(source.pixelFormat)
    let linearize = !pixels.filtersLinearly || needsFilterableFormat
    switch (levels, linearize) {
    case (...source.mipmapLevelCount, false): return (source, pixels)
    default:
        let format = linearize ? PixelContract.sdr.pixelFormat(for: .working) : source.pixelFormat
        let pyramid = try MipPyramid(width: source.width, height: source.height, pixelFormat: format, levels: levels, in: &graph)
        var scene = effect_transition_scene()
        (scene.frame.source, scene.frame.taps) = (pixels, 1)
        let passes = try pyramid.passes { base throws(RenderingError) in
            switch (linearize, source.makeTextureView(pixelFormat: source.pixelFormat, textureType: .type2D, levels: 0..<1, slices: 0..<1)) {
            case (true, _): EffectLibrary.pass("effect_transition_flat", textures: [base, source], buffers: [.value(scene)])
            case (false, let first?): Pass.copy(from: first, to: base)
            case (false, nil): throw .unavailable(.texture(width: source.width, height: source.height))
            }
        }
        try EffectLibrary.encode(passes, into: &graph)
        return (pyramid.texture, linearize ? metal_pixel_encoding() : pixels)
    }
}
