internal import EffectsLayout
internal import Foundation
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
        _ make: (any MTLTexture) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) {
        let layer = try session.resources(of: Self.self, for: (ObjectIdentifier(Owner.self), source.width, source.height), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba16Float, label: "Effects.Layer")
        }
        let drawing = try make(layer)
        try EffectLibrary.filter(Owner.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
            try drawing + ImageComposite().passes(backdrop: input, layer: layer, into: output)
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
        let side = max(1, pixels.min())
        var record = Population_layer(
            population: metal_population_parameters(elements: population.elements.elements, clusters: population.clusters, cluster: population.cluster), sprite: population.sprite)
        record.sprite.frame = metal_packed_float3x2(rows: (SIMD2(1 / side, 0), SIMD2(0, 1 / side), -pixels / (2 * side)))
        record.sprite.within = metal_packed_float3x2(rows: (SIMD2(side / pixels.x, 0), SIMD2(0, side / pixels.y), SIMD2(repeating: 0.5)))
        record.sprite.extent = pixels
        let maps = try coverages(of: population.elements, pictures: pictures, like: source, context: context, session: session, graph: &graph)
        let handles: [(WritableKeyPath<Population_layer, metal_table_texture>, (any MTLTexture)?)] = [
            (\.population.elements.density.coverage, maps[0]), (\.population.elements.size.coverage, maps[1]), (\.population.elements.gain.coverage, maps[2]),
            (\.population.elements.attractor.coverage, maps[3])
        ]
        handles.forEach { path, texture in texture.map { held in record[keyPath: path] = metal_table_texture(handle: held.gpuResourceID._impl) } }
        let bytes = Data(elements: [record])
        let data = bytes + Data(count: (16 - bytes.count % 16) % 16) + outline
        let reads = maps.compactMap { map in map.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } }
        try encode(owner, over: source, into: destination, context: context, session: session, graph: &graph) { layer throws(RenderingError) in
            [Pass("population_layer", bindings: Pass.bindings([layer, palette], buffers: [.bytes(Array(data), accesses: reads)]), library: .rendering)]
        }
    }

    static func coverages(
        of scatter: shader_scatter, pictures: (any MTLTexture)?, like source: any MTLTexture, context: EffectContext, session: ComputeEffectSession, graph: inout PassGraph
    ) throws(RenderingError) -> [(any MTLTexture)?] {
        let numbers = [scatter.elements.density, scatter.elements.size, scatter.elements.gain, scatter.elements.attractor]
        return try zip([scatter.density, scatter.size, scatter.gain, scatter.attractor], numbers).enumerated().map { index, pair throws(RenderingError) -> (any MTLTexture)? in
            let (shape, number) = pair
            switch number.least {
            case 1: return nil
            default:
                let baked = try session.resources(of: Self.self, for: ("coverage", index, source.width, source.height), in: graph) { allocator throws(RenderingError) in
                    try allocator.texture(width: source.width, height: source.height, pixelFormat: .r16Float, label: "Effects.Coverage.\(index)")
                }
                try EffectDraw(CoverageFunction.coverage, shape).encode(source: source, destination: baked, context: context, into: &graph, image: pictures)
                return baked
            }
        }
    }
}

extension metal_field_instruction_parameters {
    internal static func roundedBox(half: SIMD2<Float>, corner: Float) -> Self { Self(operation: .box, frame: .identity, first: SIMD4(half.x, half.y, corner, 0), second: .zero) }

    internal var reach: SIMD2<Float> { SIMD2(first.x, first.y) }

    internal var payload: Data {
        let held = Data(elements: [self])
        let padded = held + Data(count: (16 - held.count % 16) % 16)
        return Data(elements: [metal_step_header(stride: UInt32(MemoryLayout<metal_step_header>.stride + padded.count), reserved: (0, 0, 0))]) + padded
    }
}
