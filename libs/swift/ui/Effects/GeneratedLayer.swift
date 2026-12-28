internal import EffectsLayout
internal import Foundation
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

internal enum GeneratedLayer {
    static var coverageChannels: [WritableKeyPath<metal_scatter_parameters, metal_varying_parameters>] { [\.density, \.size, \.gain, \.attractor] }

    static func centered(in pixels: SIMD2<Float>) -> (frame: metal_packed_float3x2, within: metal_packed_float3x2) {
        let extent = pointwiseMax(pixels, .one)
        let side = extent.min()
        return (.init(rows: (SIMD2(1 / side, 0), SIMD2(0, 1 / side), -extent / (2 * side))), .init(rows: (SIMD2(side / extent.x, 0), SIMD2(0, side / extent.y), SIMD2(repeating: 0.5))))
    }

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

    static func encode<Owner>(
        _ owner: Owner.Type, population: shader_population_field, outline: Data, colors: [SIMD4<Float>], pictures: (any MTLTexture)?, over source: any MTLTexture, into destination: any MTLTexture,
        context: EffectContext, session: ComputeEffectSession, graph: inout PassGraph
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        let space = context.destination.stored(in: source.pixelFormat).linear
        let palette = try EffectLibrary.table(.init([colors.map { color in EffectContext.convertLinearDisplayP3(color, to: space) }]), on: device)
        let pixels = SIMD2(Float(source.width), Float(source.height))
        var record = Population_layer(
            population: metal_population_parameters(elements: population.elements.elements, clusters: population.clusters, cluster: population.cluster), sprite: population.sprite)
        (record.sprite.frame, record.sprite.within) = centered(in: pixels)
        record.sprite.extent = pixels
        let maps = try coverages(of: population.elements, pictures: pictures, like: source, context: context, session: session, graph: &graph)
        let reads = zip(coverageChannels, maps).compactMap { path, texture in
            texture.map { held in
                record.population.elements[keyPath: path].coverage = metal_table_texture(handle: held.gpuResourceID._impl)
                return PassResourceUsage(resource: held, access: .read(stages: .dispatch))
            }
        }
        let data = Data(padded: record, payload: outline)
        try encode(owner, over: source, into: destination, context: context, session: session, graph: &graph) { layer throws(RenderingError) in
            [Pass("population_layer", bindings: Pass.bindings([layer, palette], buffers: [.bytes(Array(data), accesses: reads)]), library: .bundle(EffectLibrary.bundle))]
        }
    }

    static func coverages(
        of scatter: shader_scatter, pictures: (any MTLTexture)?, like source: any MTLTexture, context: EffectContext, session: ComputeEffectSession, graph: inout PassGraph
    ) throws(RenderingError) -> [(any MTLTexture)?] { try coverages(of: scatter, like: source, context: context, session: session, graph: &graph) { _, field in (field, pictures) } }

    static func coverages(
        of scatter: shader_scatter, like source: any MTLTexture, context: EffectContext, session: ComputeEffectSession, graph: inout PassGraph,
        input: (Int, shader_coverage) -> (field: shader_coverage?, texture: (any MTLTexture)?)
    ) throws(RenderingError) -> [(any MTLTexture)?] {
        let sources = [scatter.density, scatter.size, scatter.gain, scatter.attractor].enumerated().map { input($0.offset, $0.element) }
        let controls = coverageChannels.map { scatter.elements[keyPath: $0] }
        let required = sources.indices.filter { controls[$0].least != 1 && sources[$0].field != nil }
        let maps = try session.resources(of: shader_scatter.self, for: (source.width, source.height, required), in: graph) { allocator throws(RenderingError) in
            try Dictionary(
                uniqueKeysWithValues: required.map { index throws(RenderingError) in
                    (index, try allocator.texture(width: source.width, height: source.height, pixelFormat: .r16Float, label: "Effects.Coverage.\(index)"))
                })
        }
        let working = context.withTime(context.time, destination: context.destination.stored(in: source.pixelFormat))
        return try sources.enumerated().map { index, input throws(RenderingError) in
            switch (input.field, maps[index]) {
            case (nil, _): return input.texture
            case (let field?, let baked?):
                let picture: (any MTLTexture)?
                switch field.kind {
                case .stretched, .contained, .covering:
                    try RenderingError.require(input.texture != nil, .requiredInput)
                    picture = try input.texture.map { texture throws(RenderingError) in
                        try Coverage.Raster(texture).mask(fit: nil, over: texture, session: session.instance(ObjectIdentifier(Self.self)), into: &graph).texture
                    }
                default: picture = nil
                }
                try EffectDraw(CoverageFunction.coverage, field).encode(
                    source: field.kind == .light ? source : nil, destination: baked, in: EffectFrame(covering: baked, context: working),
                    into: &graph, image: picture.map { picture in .texture(picture) })
                return baked
            case (.some, nil): return nil
            }
        }
    }
}

extension metal_field_instruction_parameters {
    internal static func roundedBox(half: SIMD2<Float>, corner: Float) -> Self { Self(operation: .box, frame: .identity, first: SIMD4(half.x, half.y, corner, 0), second: .zero) }

    internal var reach: SIMD2<Float> { SIMD2(first.x, first.y) }

    internal var payload: Data { Data(step: self) }
}
