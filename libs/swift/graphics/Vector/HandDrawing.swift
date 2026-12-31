internal import Concurrency
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
public import ShadingLayout
public import VectorLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct HandDrawing: Sendable {
    @MemberwiseInit(.public) public struct Layer: Sendable {
        public var rows: imaging_stripes
        public var onset: Float = 0
        public var full: Float = 1
    }

    public var layers: [Layer]
    public var hand: vector_hand = .hatching
    public var medium: vector_medium = .pencil_2b
    public var paper: shading_paper_tooth = .copy
    public var width: Float
    public var color: SIMD4<Float>
    public var light: SIMD3<Float> = SIMD3(shading_color_gamut.rec709.to_xyz.c0.y, shading_color_gamut.rec709.to_xyz.c1.y, shading_color_gamut.rec709.to_xyz.c2.y)
}

extension HandDrawing {
    public var page: vector_page {
        var page = vector_page()
        (page.across, page.down) = (packed_float3(x: hand.unit, y: 0, z: 0), packed_float3(x: 0, y: hand.unit, z: 0))
        (page.unit, page.tooth) = (hand.unit, paper)
        return page
    }

    public func pass(of photograph: any MTLTexture, into target: any MTLTexture) -> Pass {
        .awaiting { [self] _, ring async throws(RenderingError) in
            let lines = try await lines(of: photograph, on: ring)
            return [.recorded("HandDrawing", filling: target) { graph throws(RenderingError) in try graph.encode(VectorLine.pass(lines, into: target, page: page, load: .clear, graph: &graph)) }]
        }
    }

    public func lines(of photograph: any MTLTexture, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        let (device, size) = (photograph.device, photograph.extent)
        func surface(_ extent: SIMD2<Int>, _ format: MTLPixelFormat, storage: MTLStorageMode = .private) throws(RenderingError) -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.plane(format, over: extent)
            descriptor.storageMode = storage
            return try device.texture(descriptor, label: "HandDrawing")
        }
        let small = SIMD2<Int>(max(size.x / 4, 1), max(size.y / 4, 1))
        let shade = try surface(small, .rgba32Float, storage: .shared)
        let forms = try Dictionary(uniqueKeysWithValues: Set(layers.map(\.rows.course.smoothing)).map { smoothing throws(RenderingError) in (smoothing, try surface(size, .rgba16Float)) })
        let solved = try layers.map { layer throws(RenderingError) in
            let led: [imaging_guide: any MTLTexture] = forms[layer.rows.course.smoothing].map { form in [.form: form] } ?? [:]
            return try layer.rows.solved(over: size, led: led) { extent throws(RenderingError) in try surface(extent, .rgba32Float) }
        }
        _ = try await ring.submit(label: "HandDrawing") { graph throws(RenderingError) in
            try graph.encode(forms.map { smoothing, form in .plan(imaging_structure(deviation: smoothing * Float(size.min())).plan(of: [.picture: photograph], into: form)) })
            try graph.encode(solved.map(\.pass))
            try graph.encode(MipPyramid.passes(of: photograph, into: [nil, nil, shade]))
        }.completion()
        let photographed = Shade(texels: try shade.rgba32FloatTexels(), extent: small, scale: SIMD2<Float>(size) / SIMD2<Float>(small), light: light)
        return try await layers.indices.concurrentMap { [self] index async throws(RenderingError) in
            let (layer, rows) = (layers[index], solved[index])
            let scale = SIMD2<Float>(size) / SIMD2(Float(rows.stripes.width), Float(rows.stripes.height))
            let contours = VectorContours(levels: [0], period: 1, frame: packed_float3x2(rows: (SIMD2(scale.x, 0), SIMD2(0, scale.y), .zero)))
            let drawn = try await VectorPenLine.drawn(contours.traced(in: rows.stripes, along: rows.waves, on: ring).map(\.path), by: hand)
            return drawn.map { line in VectorLine(line, width: width, color: color, medium: medium) { place in simd_smoothstep(layer.onset, layer.full, photographed.darkness(at: place)) } }
        }.flatMap(\.self)
    }
}

private struct Shade: Sendable {
    let texels: [SIMD4<Float>]
    let extent: SIMD2<Int>
    let scale: SIMD2<Float>
    let light: SIMD3<Float>

    func darkness(at place: SIMD2<Float>) -> Float {
        let cell = (place / scale).clamped(lowerBound: .zero, upperBound: SIMD2<Float>(extent &- 1))
        let texel = texels[Int(cell.y) * extent.x + Int(cell.x)]
        return min(max(1 - simd_dot(light, SIMD3(texel.x, texel.y, texel.z)), 0), 1)
    }
}
