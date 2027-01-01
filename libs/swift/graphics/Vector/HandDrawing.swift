internal import Concurrency
internal import Encoding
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
    public var shadeLevel: Int = 2
    public var width: Float
    public var color: SIMD4<Float>
    public var light: SIMD3<Float> = SIMD3(shading_color_gamut.rec709.to_xyz.c0.y, shading_color_gamut.rec709.to_xyz.c1.y, shading_color_gamut.rec709.to_xyz.c2.y)
    public var guides: [imaging_guide: any MTLTexture] = [:]
}

extension HandDrawing {
    public var page: vector_page { vector_page(unit: hand.unit, tooth: paper) }

    public func pass(of photograph: any MTLTexture, into target: any MTLTexture) -> Pass {
        .awaiting { [self, page] _, ring async throws(RenderingError) in
            let lines = try await lines(of: photograph, on: ring)
            return [
                .recorded("HandDrawing", filling: target) { graph throws(RenderingError) in
                    let pass = try VectorLine.pass(lines, into: target, page: page, load: .clear, graph: &graph)
                    try graph.encode(pass)
                }
            ]
        }
    }

    @concurrent public func lines(of photograph: any MTLTexture, on ring: FrameRing) async throws(RenderingError) -> [VectorLine] {
        try RenderingError.checkCancellation()
        switch layers.first {
        case nil: return []
        case .some: break
        }
        let (device, size) = (photograph.device, photograph.extent)
        try RenderingError.require(device === ring.device, .sameDevice)
        try RenderingError.require((0..<Int(imaging_pyramid_level_slots)).contains(shadeLevel), .parameters)
        try RenderingError.require(width.isFinite && width >= 0 && color.isFinite && light.isFinite, .parameters)
        let outlines = guides[.outlines]
        let tensors = try layers.map { layer throws(RenderingError) -> SIMD2<Float>? in
            try RenderingError.require(none: layer.rows.refusals)
            let course = layer.rows.course
            try RenderingError.require((layer.full - layer.onset).isFinite && layer.rows.crowding.isFinite && layer.rows.angle.isFinite && course.hand.isFinite, .parameters)
            return course.following > 0 && (course.bordering == 0 || outlines == nil) ? SIMD2(course.smoothing * Float(size.min()), course.faint) : nil
        }
        let follows = tensors.contains { $0 != nil }
        let supplied = follows ? guides[.form] : nil
        let directions = follows && supplied == nil ? guides : [:]
        let structure: [imaging_structure_role: (any MTLTexture)?] = [
            .picture: photograph, .outlines: outlines, .strokes: directions[.strokes], .positions: directions[.positions], .normals: directions[.normals]
        ]
        let inputs = structure.compactMapValues(\.self)
        let sources = [supplied].compactMap(\.self) + inputs.values
        try RenderingError.requireMatchingExtent(sources, photograph)
        try RenderingError.require(sources.allSatisfy { $0.allows(.shaderRead) }, .textureUsage(.shaderRead))
        try RenderingError.require(inputs.values.allSatisfy { $0.pixelFormat.layout.sampled == .float } && supplied?.pixelFormat.canFilter(on: device) != false, .parameters)
        let small = pointwiseMax(size &>> SIMD2(repeating: shadeLevel), .one)
        let descriptor = MTLTextureDescriptor.plane(.rgba32Float, over: small, usage: .shaderWrite)
        (descriptor.storageMode, descriptor.allowGPUOptimizedContents) = (.shared, false)
        let stride = MemoryLayout<SIMD4<Float>>.stride
        let row = RecordArena.aligned(small.x * stride, alignment: device.minimumLinearTextureAlignment(for: descriptor.pixelFormat))
        let pixels = try device.buffer(of: UInt8.self, count: row * small.y, options: .storageModeShared, label: "HandDrawing")
        let shade = try RenderingError.require(pixels.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: row), or: .unavailable(.texture(width: small.x, height: small.y)))
        struct Stripes: Sendable {
            let stripes: any MTLTexture
            let waves: any MTLTexture
            let onset: Float
            let full: Float
        }
        let ready = Deferred<[Stripes], RenderingError>()
        _ = try await ring.submit(label: "HandDrawing") { graph throws(RenderingError) in
            var forms: [SIMD2<Float>: any MTLTexture] = [:]
            let fields = try zip(layers, tensors).map { layer, tensor throws(RenderingError) in
                try RenderingError.checkCancellation()
                var led: [imaging_guide: any MTLTexture] = [:]
                led[.outlines] = outlines
                led[.form] = try tensor.map { key throws(RenderingError) -> any MTLTexture in
                    switch supplied ?? forms[key] {
                    case let form?: return form
                    case nil:
                        let form = try graph.texture(.plane(.rgba16Float, over: size), label: "HandDrawing")
                        try graph.encode(imaging_structure(deviation: key.x, faint: key.y).plan(of: inputs, into: form))
                        forms[key] = form
                        return form
                    }
                }
                let solved = try layer.rows.solved(over: size, led: led) { extent throws(RenderingError) in
                    try RenderingError.require(extent.min() >= 2 && extent.max() <= Int(shading_grid_longest_side), .parameters)
                    return try device.texture(.plane(.rgba32Float, over: extent), label: "HandDrawing")
                }
                try graph.encode(solved.pass)
                return Stripes(stripes: solved.stripes, waves: solved.waves, onset: layer.onset, full: layer.full)
            }
            try graph.encode(MipPyramid.passes(of: photograph, into: Array(repeating: nil, count: shadeLevel) + [shade]))
            graph.onSubmission(of: ready) { ready.resolve(fields) }
        }.completion()
        try RenderingError.checkCancellation()
        let fields = try (ready.result ?? .failure(.unavailable(.plan))).get()
        let pixel = SIMD2<Float>(size) / SIMD2<Float>(small)
        let last = SIMD2<Float>(small &- 1)
        let pitch = row / stride
        return try await fields.concurrentMap { [hand, width, color, medium, light] rows async throws(RenderingError) in
            let scale = SIMD2<Float>(size) / SIMD2<Float>(rows.stripes.extent)
            let contours = VectorContours(levels: [0], period: 1, frame: packed_float3x2(rows: (SIMD2(scale.x, 0), SIMD2(0, scale.y), .zero)))
            let paths = try await contours.traced(in: rows.stripes, along: rows.waves, on: ring)
            try RenderingError.checkCancellation()
            let drawn = try paths.isEmpty ? [] : VectorPenLine.drawn(paths.map(\.path), by: hand)
            return try unsafe pixels.withRows(of: SIMD4<Float>.self) { texels throws(RenderingError) in
                func pressure(at place: SIMD2<Float>) throws(RenderingError) -> Float {
                    let cell = (place / pixel).clamped(lowerBound: .zero, upperBound: last)
                    let texel = texels[Int(cell.y) * pitch + Int(cell.x)]
                    let value = simd_dot(light, SIMD3(texel.x, texel.y, texel.z))
                    try RenderingError.require(value.isFinite, .parameters)
                    let darkness = simd_clamp(1 - value, 0, 1)
                    return rows.onset == rows.full ? simd_step(rows.onset, darkness) : simd_smoothstep(rows.onset, rows.full, darkness)
                }
                return try drawn.map { line throws(RenderingError) in
                    try RenderingError.checkCancellation()
                    return try VectorLine(line, width: width, color: color, medium: medium, pressed: pressure)
                }
            }
        }.flatMap(\.self)
    }
}
