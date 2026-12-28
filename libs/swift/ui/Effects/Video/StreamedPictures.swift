internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

internal struct StreamedPictures: Sendable {
    let stream = Pass.Plan.Stream()
    let shown: [any MTLTexture]

    init(like picture: any MTLTexture, by allocator: ComputeEffectSession.Allocator, first plan: (SimulationStep, StreamedPictures) throws(RenderingError) -> Pass.Plan) throws(RenderingError) {
        shown = try (0..<2).map { _ throws(RenderingError) in try allocator.texture(width: picture.width, height: picture.height, pixelFormat: .rgba16Float, label: "Effects.Streamed") }
        try stream.allocate(plan(.first, self), on: allocator.device, reusing: allocator.earlier)
        allocator.track(stream.allocations)
    }

    func picture(at last: SimulationStep, share: Double) -> any MTLTexture {
        let (before, after) = last.states(in: shown)
        return share > 0 ? after : before
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SimulationStep { internal static let first = Self(index: 0, time: 0, seconds: 0) }

extension EffectTextures {
    internal func working(_ transfer: shading_color_transfer, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, encoding: metal_pixel_encoding) {
        let input = try frame.context.destination.stored(in: content().pixelFormat).displayEncoding
        return try working(in: shading_color_encoding(primaries: input.primaries, transfer: transfer), of: frame, into: &graph)
    }

    internal func working(in wanted: shading_color_encoding, of frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (picture: any MTLTexture, encoding: metal_pixel_encoding) {
        let source = try content()
        try destination.requireExtent(of: [source])
        let isWorking = frame.context.destination.stored(in: source.pixelFormat).displayEncoding == wanted
        let encoding = metal_pixel_encoding(encoding: wanted, alpha: .premultiplied)
        let picture = try isWorking ? source : graph.effectTexture(like: source, format: .rgba16Float, label: "Effects.Working")
        let authored = metal_pixel_encoding(space: frame.context.destination)
        try graph.encode(isWorking ? [] : ImagePresentation.copy(source, into: picture, color: .init(from: authored, to: encoding)))
        return (picture, encoding)
    }

    internal func present(_ picture: any MTLTexture, as encoding: metal_pixel_encoding, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try graph.encode(ImagePresentation.copy(picture, into: destination, color: .init(from: encoding, to: metal_pixel_encoding(space: frame.context.destination))))
    }
}
