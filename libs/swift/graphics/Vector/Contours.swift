internal import Concurrency
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
internal import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorContours: Sendable {
    public var levels: [Float]
    public var period: Float = 0
    public var smoothness: Float = 1
    public var leastLoop: Float = 0
    public var channels: SIMD4<Float> = SIMD4(1, 0, 0, 0)
    public var frame: packed_float3x2 = .identity
}

extension VectorContours {
    public func traced(in field: any MTLTexture, along slopes: (any MTLTexture)? = nil, on ring: FrameRing) async throws(RenderingError) -> [(level: Int, path: VectorPath)] {
        try RenderingError.require(field.device === ring.device, .sameDevice)
        let guides = [slopes].compactMap(\.self)
        try RenderingError.requireMatchingExtent(guides, field)
        try RenderingError.require(field.allows(.shaderRead) && guides.allSatisfy { guide in guide.allows(.shaderRead) }, .textureUsage(.shaderRead))
        try RenderingError.require(Double(levels.count), in: 1...Double(vector_level_limit), at: "level_count")
        let levelCount = UInt32(levels.count)
        let reading: [vector_contours_role: Pass.Plan.Resource?] = [.field: .texture(field), .slopes: slopes.map { slopes in .texture(slopes) }]
        var paths: [(level: Int, path: VectorPath)] = []
        func needed(_ size: SIMD2<UInt32>) async throws(RenderingError) -> SIMD2<UInt32>? {
            try RenderingError.checkCancellation()
            let bytes = max(Int(size.x) * MemoryLayout<vector_curve>.stride, (Int(size.x) * (smoothness > 0 ? 3 : 1) + Int(size.y)) * MemoryLayout<SIMD2<Float>>.stride)
            try RenderingError.require(bytes <= ring.device.maxBufferLength, .capacity(bytes, limit: ring.device.maxBufferLength))
            let plan = unsafe Pass.Plan(vector_contours_plan, reading: reading, making: [.paths, .verbs, .points, .levels, .counts], library: .bundle(VectorScene.shaders)) { arena in
                unsafe vector_contours(
                    frame: frame, channels: channels, levels: arena.copy(levels), level_count: levelCount, period: period, smoothness: smoothness, curve_capacity: size.x, path_capacity: size.y,
                    least_loop: leastLoop)
            }
            let results = try await plan.run(label: "VectorContours", on: ring)
            try RenderingError.checkCancellation()
            let counts = try unsafe results.withRows(of: vector_contour_counts.self, for: vector_contours_role.counts, in: 0..<1) { rows in rows[0] }
            let room = pointwiseMax(size, SIMD2(counts.curve_count, counts.path_count))
            try RenderingError.require(room.max() <= vector_curve_limit, .capacity(Int(room.max()), limit: Int(vector_curve_limit)))
            paths = try room == size ? lines(in: results, counts: counts) : []
            return room == size ? nil : room
        }
        var size = SIMD2<UInt32>(1 << 16, 1 << 12)
        while let larger = try await needed(size) { size = larger }
        return paths
    }

    private func lines(in results: Pass.Plan.Results, counts: vector_contour_counts) throws(RenderingError) -> [(level: Int, path: VectorPath)] {
        let (paths, verbs, points) = (Int(counts.path_count), Int(counts.verb_count), Int(counts.point_count))
        let (joined, rest) = (points - paths).quotientAndRemainder(dividingBy: smoothness > 0 ? 3 : 1)
        let closed = verbs - paths - joined
        try RenderingError.require(rest == 0 && (0...Int(counts.curve_count)).contains(joined) && (0...paths).contains(closed), .unavailable(.plan))
        try RenderingError.require(paths > 0 || (points == 0 && verbs == 0), .unavailable(.plan))
        switch paths {
        case 0: return []
        default: break
        }
        let outlines: [VectorPath] = try unsafe results.withRows(of: vector_path.self, for: vector_contours_role.paths, in: 0..<paths) { rows throws(RenderingError) in
            try RenderingError.require(rows.indices.allSatisfy { index in rows[index].sample_count == 0 }, .unavailable(.plan))
            return try unsafe results.withRows(of: vector_verb.self, for: vector_contours_role.verbs, in: 0..<verbs) { codes throws(RenderingError) in
                try unsafe results.withRows(of: SIMD2<Float>.self, for: vector_contours_role.points, in: 0..<points) { places throws(RenderingError) in
                    try VectorPath.paths(rows, verbs: codes, points: places, weights: Span())
                }
            }
        }
        let loops = outlines.count { path in path.verbs.last == .close }
        try RenderingError.require(loops == closed, .unavailable(.plan))
        let kind: vector_verb = smoothness > 0 ? .cubic : .line
        return try unsafe results.withRows(of: UInt32.self, for: vector_contours_role.levels, in: 0..<paths) { indices throws(RenderingError) in
            try outlines.enumerated().map { index, path throws(RenderingError) in
                let level = Int(indices[index])
                let codes = path.verbs.dropFirst().dropLast(path.verbs.last == .close ? 1 : 0)
                try RenderingError.require(levels.indices.contains(level) && path.verbs.first == .move && codes.allSatisfy { verb in verb == kind }, .unavailable(.plan))
                return (level: level, path: path)
            }
        }
    }
}
