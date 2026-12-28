internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

internal enum GeneratedLayer {
    static func table(_ colors: [SIMD4<Float>], in context: EffectContext, for format: MTLPixelFormat, on device: any MTLDevice) throws(RenderingError) -> ImageColorTable {
        let space = context.destination.stored(in: format).linear
        return try ImageColorTable(colors.map { color in EffectContext.convertLinearDisplayP3(color, to: space) }, on: device)
    }

    static func encode<Owner>(
        _: Owner.Type, over source: any MTLTexture, into destination: any MTLTexture, context: EffectContext, session: ComputeEffectSession, graph: inout PassGraph,
        composite: ImageComposite = ImageComposite(), _ make: (any MTLTexture) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) {
        let layer = try session.resources(of: Self.self, for: (ObjectIdentifier(Owner.self), source.width, source.height), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba16Float, label: "Effects.Layer")
        }
        let drawing = try make(layer)
        try EffectLibrary.filter(Owner.self, source: source, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
            try drawing + [.plan(ImageComposite.plan([.init(picture: layer, composite: composite)], over: input, into: output))]
        }
    }
}
