public import Containers
internal import CoreGraphics
internal import EffectsLayout
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol RenderedTransition: Ranged<TransitionStage>, Editable, Sendable { func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) }

extension RenderedTransition {
    public func refusals(in _: TransitionStage) -> [RenderingError.Refusal] { [] }

    public func encode(
        from source: any MTLTexture, progress: Double, rate: Double? = nil, into output: any MTLTexture, graph: inout PassGraph, to destination: (any MTLTexture)? = nil,
        reading maps: TransitionMaps = TransitionMaps(), pixels: (source: shading_color_pixel?, destination: shading_color_pixel?, output: shading_color_pixel?) = (nil, nil, nil),
        in frame: EffectFrame? = nil, session: ComputeEffectSession? = nil
    ) throws(RenderingError) {
        let stage = TransitionStage(progress: progress, rate: rate, frame: frame ?? EffectFrame(covering: output))
        let arriving = destination.map { image in shading_color_pixel.stated(pixels.destination, in: image.pixelFormat) } ?? .init()
        let fades = stage.frame.budget.prefersTransitionCrossfade
        let pair = TransitionPair(
            source: source, destination: destination, output: output, stage: stage, maps: fades ? TransitionMaps() : maps,
            pixels: (.stated(pixels.source, in: source.pixelFormat), arriving, .stated(pixels.output, in: output.pixelFormat)), session: session)
        try fades ? PictureTransition<FlatGeometry>.crossfade.encode(pair, into: &graph) : encode(pair, into: &graph)
    }
}

public enum TransitionExposure: Sendable {
    case film(imaging_film_burning, wear: WornPicture? = nil)
    case tape(imaging_video_path, seconds: Double, glitch: imaging_glitch_settings? = nil)
    case transmitted(any MTLTexture)
    case played(any MTLTexture)
}

extension TransitionExposure {
    fileprivate func shown(over pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) -> (effect_transition_role, any MTLTexture) {
        let pixels = shading_color_pixel(encoding: .init(), alpha: .premultiplied)
        func picture(_ label: String, in graph: inout PassGraph) throws(RenderingError) -> any MTLTexture { try graph.effectTexture(like: pair.source, format: .rgba16Float, label: label) }
        func light(in graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
            let first = try picture("Transition.Light", in: &graph)
            try graph.transferEffect(pair.source, into: first, from: pair.pixels.source, to: pixels)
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
                    try graph.encode(glitch.plan(of: first, holding: pixels, following: pair.maps.motion, into: torn))
                    return torn
                } ?? first
            let played = try picture("Transition.Tape", in: &graph)
            var video = imaging_video()
            (video.path, video.seconds) = (path, seconds)
            video.path.receiver.open_lines = 1
            let plan = Pass.Plan(
                unsafe imaging_video_plan, video, size: SIMD2(first.width, first.height), reading: [imaging_video_role.picture: .texture(signal)], writing: [.seen: .texture(played)], library: .imaging
            )
            try graph.encode(plan)
            return (.played, played)
        }
    }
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
    let session: ComputeEffectSession?

    fileprivate func texture(of grid: TransitionFieldGrid, for role: effect_transition_role, in graph: borrowing PassGraph) throws(RenderingError) -> any MTLTexture {
        switch session {
        case let session?:
            try session.instance(role.rawValue).resources(of: TransitionFieldGrid.self, for: .init(grid), in: graph) { allocator throws(RenderingError) -> any MTLTexture in
                let texture = try grid.texture(on: allocator.device)
                allocator.track(texture)
                return texture
            }
        case nil: try grid.texture(on: output.device)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PictureTransition: RenderedTransition {
    public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) { try encode(pair, stating: nil, into: &graph) }

    func encode(_ pair: TransitionPair, stating moments: (any MTLTexture)?, into graph: inout PassGraph) throws(RenderingError) {
        let (stage, maps, output) = (pair.stage, pair.maps, pair.output)
        var record = held(in: stage)
        try RenderingError.require(!stage.changes || record.scene.flow.carried == 0 || maps.motion != nil || motion != nil, .requiredInput)
        try RenderingError.require(!stage.changes || record.scene.camera.parallax == .zero || (maps.sourceDepth != nil && maps.destinationDepth != nil), .requiredInput)
        let arriving = try stage.changes ? arrival(record, over: pair, into: &graph) : nil
        let scattered = try (stage.changes && Geometry.code == .shatter && maps.labels == nil && record.shatter.sites > 0 ? density : nil).map { field throws(RenderingError) in
            try laid(field, at: 0, over: pair, label: "Transition.Density", into: &graph)
        }
        let grid = maps.motion == nil ? motion : nil
        let gridded = try (stage.changes ? grid : nil).map { grid throws(RenderingError) in try pair.texture(of: grid, for: .motion, in: graph) }
        record.scene.motion = grid?.field ?? record.scene.motion.stated(over: 1)
        record.scene.returning = record.scene.returning.stated(over: -1)
        let region = stage.frame.canvasRegion
        record.scene.frame.window = region ?? record.scene.frame.window
        let extent = SIMD2(Float(output.width), Float(output.height)) * (region?.highHalf ?? .one)
        let footprint = withUnsafePointer(to: record) { transition in unsafe effect_transition_footprint(transition, extent) }
        let shrinks = stage.changes && (footprint > 1 || record.scene.frame.taps > 1)
        let filtered = { (image: any MTLTexture, pixels: shading_color_pixel, graph: inout PassGraph) throws(RenderingError) in
            try shrinks ? filterable(image, pixels: pixels, footprint: footprint, graph: &graph) : (texture: image, pixels: pixels)
        }
        let first = try filtered(pair.source, pair.pixels.source, &graph)
        let second = try pair.destination.map { image throws(RenderingError) in try filtered(image, pair.pixels.destination, &graph) }
        (record.scene.frame.source, record.scene.frame.destination, record.scene.frame.output) = (first.pixels, second?.pixels ?? pair.pixels.destination, pair.pixels.output)
        let exposure = try (stage.changes && Geometry.code == .flat ? maps.exposure : nil).map { exposure throws(RenderingError) in try exposure.shown(over: pair, into: &graph) }
        let sources: [effect_transition_role: (any MTLTexture)?] = [
            .first: first.texture, .second: second?.texture, .motion: maps.motion ?? gridded, .returning: maps.returning, .first_depth: maps.sourceDepth, .second_depth: maps.destinationDepth,
            .guide: arriving, .labels: Geometry.code == .shatter ? maps.labels : nil, .density: scattered
        ]
        let fields = sources.merging(exposure.map { [$0.0: $0.1] } ?? [:]) { given, _ in given }
        let isStaged = !output.allows(.shaderWrite) || fields.values.lazy.compactMap(\.self).contains { image in StorageIdentity.overlaps(image, output) }
        let target = try isStaged ? graph.effectTexture(like: output, format: output.pixelFormat.working, label: "Transition.Picture") : output
        let written: [effect_transition_role: (any MTLTexture)?] = [.picture: target, .arrival: moments]
        let plan = unsafe Pass.Plan(
            effect_transition_plan, record, size: SIMD2(output.width, output.height), reading: .pictures(fields), writing: .pictures(written), library: .bundle(EffectLibrary.bundle))
        try graph.encode(plan)
        try graph.transferEffect(target, into: output, from: pair.pixels.output, to: pair.pixels.output)
    }

    private func arrival(_ record: effect_transition, over pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) -> (any MTLTexture)? {
        let wipe = record.scene.wipe
        let outlined = record.geometry == .container && record.container.drawn != 0
        switch (guide, pair.maps.guide) {
        case _ where !outlined && (wipe.influence <= 0 || wipe.light.x != wipe.light.y): return nil
        case (.sampled(let grid, _)?, _): return try pair.texture(of: grid, for: .guide, in: graph)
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

private func filterable(
    _ source: any MTLTexture, pixels: shading_color_pixel, footprint: Float, graph: inout PassGraph
) throws(RenderingError) -> (texture: any MTLTexture, pixels: shading_color_pixel) {
    let available = MipPyramid.levelCount(width: source.width, height: source.height)
    let levels = min(available, Int(log2(min(max(1, footprint), Float(source.extent.max()))).rounded(.up)) + 1)
    let (format, linear) = (source.pixelFormat.working(on: source.device), shading_color_pixel())
    return switch (levels, pixels.filtersLinearly && source.pixelFormat.canFilter(on: source.device)) {
    case (...source.mipmapLevelCount, true): (source, pixels)
    case (_, true): (try graph.pyramid(of: source, levels: levels, pixelFormat: format), pixels)
    case (_, false): (try graph.pyramid(of: source, levels: levels, pixelFormat: format, converting: (from: pixels, to: linear)), linear)
    }
}

extension shading_color_pixel {
    fileprivate var filtersLinearly: Bool { encoding.transfer == .linear && alpha != .straight }

    static func stated(_ encoding: Self?, in format: MTLPixelFormat) -> Self {
        switch (encoding, format) {
        case (let value?, _): value.stored(in: format)
        case (nil, _) where format.appliesSRGBTransfer: .init(encoding: .init(), alpha: .premultiplied)
        case (nil, .r8Unorm), (nil, .rg8Unorm), (nil, .rgba8Unorm), (nil, .bgra8Unorm): .init(space: .sRGB)
        case (nil, .bgr10a2Unorm): .init(space: .displayP3)
        default: .init(space: .extendedLinearDisplayP3)
        }
    }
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
