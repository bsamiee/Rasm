public import Containers
internal import CoreGraphics
internal import EffectsLayout
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public protocol RenderedTransition: Ranged<TransitionStage>, Editable, Sendable { func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) }

public enum TransitionExposure: Sendable {
    case film(imaging_film_burning, wear: WornPicture? = nil)
    case tape(imaging_video_path, seconds: Double, glitch: imaging_glitch_settings? = nil)
    case transmitted(any MTLTexture)
    case played(any MTLTexture)
}

@MemberwiseInit(.public) public struct TransitionMaps: Sendable {
    public var exposure: TransitionExposure? = nil
    public var labels: (any MTLTexture)? = nil
    public var guide: (any MTLTexture)? = nil
    public var motion: (any MTLTexture)? = nil
    public var returning: (any MTLTexture)? = nil
    public var sourceDepth: (any MTLTexture)? = nil
    public var destinationDepth: (any MTLTexture)? = nil
}

public struct TransitionPair: Sendable {
    public let source: any MTLTexture
    public let destination: (any MTLTexture)?
    public let output: any MTLTexture
    public let stage: TransitionStage
    public let maps: TransitionMaps
    public let pixels: (source: shading_color_pixel, destination: shading_color_pixel, output: shading_color_pixel)
}

extension RenderedTransition {
    public func refusals(in _: TransitionStage) -> [RenderingError.Refusal] { [] }

    public func encode(
        from source: any MTLTexture, progress: Double, rate: Double? = nil, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil,
        reading maps: TransitionMaps = TransitionMaps(), pixels: (source: shading_color_pixel?, destination: shading_color_pixel?, output: shading_color_pixel?) = (nil, nil, nil),
        in frame: EffectFrame? = nil
    ) throws(RenderingError) {
        let stage = TransitionStage(progress: progress, rate: rate, frame: frame ?? EffectFrame(covering: output))
        let arriving = destination.map { image in shading_color_pixel.stated(pixels.destination, in: image.pixelFormat) } ?? .init()
        let pair = TransitionPair(
            source: source, destination: destination, output: output, stage: stage, maps: maps,
            pixels: (.stated(pixels.source, in: source.pixelFormat), arriving, .stated(pixels.output, in: output.pixelFormat)))
        try stage.frame.budget.prefersTransitionCrossfade ? PictureTransition<FlatGeometry>.crossfade.encode(pair, into: &graph) : encode(pair, into: &graph)
    }
}

extension TransitionExposure {
    fileprivate func shown(over pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) -> (effect_transition_role, any MTLTexture) {
        let pixels = shading_color_pixel(encoding: .init(), alpha: .premultiplied)
        func picture(_ label: String, in graph: inout PassGraph) throws(RenderingError) -> any MTLTexture { try graph.effectTexture(like: pair.source, format: .rgba16Float, label: label) }
        func light(in graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
            let first = try picture("Transition.Light", in: &graph)
            try graph.encode(ImagePresentation.copy(pair.source, into: first, color: .init(from: pair.pixels.source, to: pixels)))
            return first
        }
        switch self {
        case .transmitted(let film): return (.transmitted, film)
        case .played(let tape): return (.played, tape)
        case .film(let burning, let wear):
            let first = try light(in: &graph)
            let strip =
                try wear.map { wear throws(RenderingError) in
                    let worn = try picture("Transition.Wear", in: &graph)
                    try graph.encode(wear.passes(from: first, on: burning.frame, into: worn))
                    return worn
                } ?? first
            let passed = try picture("Transition.Film", in: &graph)
            try graph.encode(burning.passes(from: strip, into: passed))
            return (.transmitted, passed)
        case .tape(let path, let seconds, let glitch):
            let first = try light(in: &graph)
            let signal =
                try glitch.map { glitch throws(RenderingError) in
                    let torn = try picture("Transition.Signal", in: &graph)
                    _ = try graph.encode(glitch.plan(of: first, holding: pixels, following: pair.maps.motion, into: torn))
                    return torn
                } ?? first
            let played = try picture("Transition.Tape", in: &graph)
            var video = imaging_video()
            (video.path, video.seconds) = (path, seconds)
            video.path.receiver.open_lines = 1
            let plan = Pass.Plan(
                unsafe imaging_video_plan, video, size: SIMD2(first.width, first.height), reading: [imaging_video_role.picture: .texture(signal)], writing: [.seen: .texture(played)], library: .imaging
            )
            _ = try graph.encode(plan)
            return (.played, played)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension shading_color_pixel {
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

extension EffectFrame {
    fileprivate var canvasRegion: SIMD4<Float>? {
        canvas.flatMap { canvas in
            canvas == bounds
                ? nil
                : SIMD4(Float((bounds.minX - canvas.minX) / canvas.width), Float((bounds.minY - canvas.minY) / canvas.height), Float(bounds.width / canvas.width), Float(bounds.height / canvas.height))
        }
    }
}

// --- [PICTURES]

extension PictureTransition: RenderedTransition {
    public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) { try encode(pair, stating: nil, into: &graph) }

    func encode(_ pair: TransitionPair, stating moments: (any MTLTexture)?, into graph: inout PassGraph) throws(RenderingError) {
        let (stage, maps, output) = (pair.stage, pair.maps, pair.output)
        var record = held(in: stage)
        try RenderingError.require(!stage.changes || record.scene.flow.carried == 0 || maps.motion != nil || motion != nil, .requiredInput)
        try RenderingError.require(!stage.changes || record.scene.camera.parallax == .zero || (maps.sourceDepth != nil && maps.destinationDepth != nil), .requiredInput)
        let arriving = try stage.changes ? arrival(record, over: pair, into: &graph) : nil
        let scattered = try (Geometry.code == .shatter && maps.labels == nil && record.shatter.sites > 0 ? density : nil).map { field throws(RenderingError) in
            Pass.Plan.Resource.texture(try laid(field, at: 0, over: pair, label: "Transition.Density", into: &graph), version: UInt64(bitPattern: Int64(field.hashValue)))
        }
        let gridded = try (maps.motion == nil ? motion : nil).map { grid throws(RenderingError) in try grid.texture(on: output.device) }
        let drift = maps.motion ?? gridded
        record.scene.motion = (maps.motion == nil ? motion?.field : nil) ?? record.scene.motion.stated(over: 1)
        record.scene.returning = record.scene.returning.stated(over: -1)
        let region = stage.frame.canvasRegion
        record.scene.frame.window = region ?? record.scene.frame.window
        let extent = SIMD2(Float(output.width), Float(output.height)) * (region?.highHalf ?? .one)
        let footprint = withUnsafePointer(to: record) { transition in unsafe effect_transition_footprint(transition, extent) }
        let shrinks = stage.changes && (footprint > 1 || record.scene.frame.taps > 1)
        let filtered = { (image: any MTLTexture, pixels: shading_color_pixel, graph: inout PassGraph) throws(RenderingError) in
            try shrinks ? pyramid(image, pixels: pixels, footprint: footprint, graph: &graph) : (texture: image, pixels: pixels)
        }
        let first = try filtered(pair.source, pair.pixels.source, &graph)
        let second = try pair.destination.map { image throws(RenderingError) in try filtered(image, pair.pixels.destination, &graph) }
        (record.scene.frame.source, record.scene.frame.destination, record.scene.frame.output) = (first.pixels, second?.pixels ?? pair.pixels.destination, pair.pixels.output)
        let exposure = try (stage.changes && Geometry.code == .flat ? maps.exposure : nil).map { exposure throws(RenderingError) in try exposure.shown(over: pair, into: &graph) }
        let sources: [effect_transition_role: (any MTLTexture)?] = [
            .first: first.texture, .second: second?.texture, .motion: drift, .returning: maps.returning, .first_depth: maps.sourceDepth, .second_depth: maps.destinationDepth, .guide: arriving,
            .labels: Geometry.code == .shatter ? maps.labels : nil
        ]
        let fields = sources.merging(exposure.map { [$0.0: $0.1] } ?? [:]) { given, _ in given }
        let overlaps = fields.values.compactMap(\.self).contains { image in StorageIdentity.overlaps(image, output) }
        let target = try overlaps ? graph.effectTexture(like: output, label: "Transition.Picture") : output
        let reading = fields.compactMapValues(\.self).mapValues { image in Pass.Plan.Resource.texture(image) }
        let dense: [effect_transition_role: Pass.Plan.Resource] = scattered.map { field in [.density: field] } ?? [:]
        let written: [effect_transition_role: (any MTLTexture)?] = [.picture: target, .arrival: moments]
        let plan = unsafe Pass.Plan(
            effect_transition_plan, record, size: SIMD2(output.width, output.height), reading: reading.merging(dense) { given, _ in given },
            writing: written.compactMapValues(\.self).mapValues { image in Pass.Plan.Resource.texture(image) }, library: .bundle(EffectLibrary.bundle))
        _ = try graph.encode(plan)
        try graph.encode(overlaps ? ImagePresentation.copy(target, into: output) : [])
    }

    private func arrival(_ record: effect_transition, over pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) -> (any MTLTexture)? {
        let wipe = record.scene.wipe
        let outlined = record.geometry == .container && record.container.drawn != 0
        switch (guide, pair.maps.guide) {
        case _ where !outlined && (wipe.influence <= 0 || wipe.light.x != wipe.light.y): return nil
        case (.sampled(let grid, _)?, _): return try grid.texture(on: pair.output.device)
        case (.field(let field, _)?, _): return try laid(field, at: pair.stage.frame.context.time, over: pair, label: "Transition.Guide", into: &graph)
        case (_, let texture?): return texture
        default: throw .unmet(.requiredInput)
        }
    }

    private func laid(_ field: Field, at time: Double, over pair: TransitionPair, label: String, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let picture = try graph.effectTexture(like: pair.output, format: .r16Float, label: label)
        try graph.encode(Pass.fields([FieldTarget(field, into: picture)], over: FieldBox(SIMD2<Float>(pair.stage.extent)), time: time).passes)
        return picture
    }
}

private func pyramid(_ source: any MTLTexture, pixels: shading_color_pixel, footprint: Float, graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pixels: shading_color_pixel) {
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
        return (pyramid.texture, linearize ? shading_color_pixel() : pixels)
    }
}
