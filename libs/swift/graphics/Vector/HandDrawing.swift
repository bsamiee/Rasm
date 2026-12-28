internal import Concurrency
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import VectorLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorContours: Sendable {
    public var levels: [Float]
    public var period: Float = 0
    public var smoothness: Float = 1
    public var leastLoop: Float = 0
    public var channels: SIMD4<Float> = SIMD4(1, 0, 0, 0)
    public var frame: metal_packed_float3x2 = .unplaced
}

@MemberwiseInit(.public) public struct HandDrawing: Sendable {
    @MemberwiseInit(.public) public struct Layer: Sendable {
        public var rows: Stripes
        public var onset: Float = 0
        public var full: Float = 1
    }

    public var layers: [Layer]
    public var hand: vector_hand = .hatching
    public var medium: vector_medium = .pencil_2b
    public var paper: paper_tooth = .copy
    public var width: Float
    public var color: SIMD4<Float>
    public var light: SIMD3<Float> = SIMD3(0.2126, 0.7152, 0.0722)
}

// --- [LEVEL_LINES] ---------------------------------------------------------------------

extension VectorContours {
    public func traced(in field: any MTLTexture, along slopes: (any MTLTexture)? = nil, on ring: FrameRing) async throws(RenderingError) -> [(level: Int, path: VectorPath)] {
        try RenderingError.require(!levels.isEmpty, .parameters)
        return try await traced(in: field, along: slopes, room: (curves: 1 << 16, paths: 1 << 12), on: ring)
    }

    private func traced(
        in field: any MTLTexture, along slopes: (any MTLTexture)?, room: (curves: UInt32, paths: UInt32), on ring: FrameRing
    ) async throws(RenderingError) -> [(level: Int, path: VectorPath)] {
        let results = try await plan(in: field, along: slopes, room: room).run(label: "VectorContours", on: ring)
        func rows<Row: BitwiseCopyable>(_ role: vector_contours_role, _ count: UInt32) -> [Row] { Array(results?[role]?.buffer?.rows(of: Row.self).prefix(Int(count)) ?? []) }
        let counts = rows(.counts, 1).first ?? vector_contour_counts()
        let wanted = (curves: max(room.curves, counts.curve_count), paths: max(room.paths, counts.path_count))
        let paths = VectorPath.paths(rows(.paths, counts.path_count), verbs: rows(.verbs, counts.verb_count), points: rows(.points, counts.point_count))
        let lines = zip(rows(.levels, counts.path_count) as [UInt32], paths).map { level, path in (level: Int(level), path: path) }
        return try await wanted == room ? lines : traced(in: field, along: slopes, room: wanted, on: ring)
    }

    private func plan(in field: any MTLTexture, along slopes: (any MTLTexture)?, room: (curves: UInt32, paths: UInt32)) -> Pass.Plan {
        let reading: [vector_contours_role: Pass.Plan.Resource?] = [.field: .texture(field), .slopes: slopes.map { slopes in .texture(slopes) }]
        return Pass.Plan(reading: reading, making: [.paths, .verbs, .points, .levels, .counts], library: .bundle(VectorScene.shaders)) { request, storage, size, refusal in
            unsafe levels.withUnsafeBufferPointer { levels in
                var contours = unsafe vector_contours()
                unsafe (contours.levels, contours.level_count) = (levels.baseAddress.unsafelyUnwrapped, UInt32(levels.count))
                unsafe (contours.frame, contours.channels, contours.period) = (frame, channels, period)
                unsafe (contours.smoothness, contours.least_loop) = (smoothness, leastLoop)
                unsafe (contours.curve_capacity, contours.path_capacity) = (room.curves, room.paths)
                return unsafe vector_contours_plan(&contours, request, storage, size, refusal)
            }
        }
    }
}

// --- [HATCHED_DRAWINGS] ----------------------------------------------------------------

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
        let (device, size) = (photograph.device, SIMD2(photograph.width, photograph.height))
        func surface(_ extent: SIMD2<Int>, _ format: MTLPixelFormat, storage: MTLStorageMode = .private) throws(RenderingError) -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: extent.x, height: extent.y, mipmapped: false)
            (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], storage)
            return try device.texture(descriptor, label: "HandDrawing")
        }
        let small = SIMD2(max(size.x >> 2, 1), max(size.y >> 2, 1))
        let (form, shade) = (try surface(size, .rgba16Float), try surface(small, .rgba32Float, storage: .shared))
        let smoothing = (layers.first?.rows.course.smoothing ?? 0) * Float(min(size.x, size.y))
        let solved = try layers.map { layer throws(RenderingError) in
            try layer.rows.solved(over: size, led: [.form: form]) { extent throws(RenderingError) in try surface(extent, .rgba32Float) }
        }
        _ = try await ring.submit(label: "HandDrawing") { graph throws(RenderingError) in
            try graph.encode(imaging_structure(deviation: smoothing).plan(of: [.picture: photograph], into: form))
            try graph.encode(solved.map(\.pass) + ImagePyramid.passes(of: photograph, into: [nil, nil, shade], reduction: .average))
        }.completion()
        let texels = unsafe [SIMD4<Float>](unsafeUninitializedCapacity: small.x * small.y) { texels, count in
            count = small.x * small.y
            unsafe shade.getBytes(
                texels.baseAddress.unsafelyUnwrapped, bytesPerRow: small.x * MemoryLayout<SIMD4<Float>>.stride, from: MTLRegionMake2D(0, 0, small.x, small.y), mipmapLevel: 0)
        }
        let photographed = Shade(texels: texels, extent: small, scale: SIMD2<Float>(size) / SIMD2<Float>(small), light: light)
        return try await Array(zip(layers, solved)).concurrentMap { [self] layer, rows async throws(RenderingError) in
            let scale = SIMD2<Float>(size) / SIMD2(Float(rows.stripes.width), Float(rows.stripes.height))
            let contours = VectorContours(levels: [0], period: 1, frame: metal_packed_float3x2(rows: (SIMD2(scale.x, 0), SIMD2(0, scale.y), .zero)))
            let drawn = try await VectorPenLine.drawn(contours.traced(in: rows.stripes, along: rows.waves, on: ring).map(\.path), by: hand)
            return drawn.map { line in
                VectorLine(line, width: width, color: color, medium: medium) { place in simd_smoothstep(layer.onset, layer.full, photographed.darkness(at: place)) }
            }
        }.flatMap(\.self)
    }
}
