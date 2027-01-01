internal import Concurrency
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
internal import ShadingLayout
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
    @concurrent public func traced(in field: any MTLTexture, along slopes: (any MTLTexture)? = nil, on ring: FrameRing) async throws(RenderingError) -> [(level: Int, path: VectorPath)] {
        try RenderingError.checkCancellation()
        try RenderingError.require(field.device === ring.device, .sameDevice)
        let inputs = [field, slopes].compactMap(\.self)
        try RenderingError.requireMatchingExtent(inputs, field)
        try RenderingError.require(inputs.allSatisfy { $0.allows(.shaderRead) }, .textureUsage(.shaderRead))
        try RenderingError.require(inputs.allSatisfy { $0.pixelFormat.layout.sampled == .float }, .parameters)
        let levelCount = try UInt32(rows: levels.count)
        let reading: [vector_contours_role: Pass.Plan.Resource?] = [.field: .texture(field), .slopes: slopes.map { .texture($0) }]
        let limit = min(Int(vector_curve_limit), ring.device.maxBufferLength / MemoryLayout<vector_curve>.stride)
        try RenderingError.require(limit > 0, .capacity(1, limit: limit))
        let curves = UInt32(min(limit, max(field.extent.max() - 1, levels.count)))
        var paths: [(level: Int, path: VectorPath)] = []
        func trace(_ room: (curves: UInt32, paths: UInt32)) async throws(RenderingError) -> (curves: UInt32, paths: UInt32)? {
            try RenderingError.checkCancellation()
            let plan = Pass.Plan(reading: reading, making: [.paths, .verbs, .points, .levels, .counts], library: .bundle(VectorScene.shaders)) { request, storage, bytes, refusal in
                @unsafe func apply(_ values: UnsafePointer<Float>) -> Int {
                    var shape = unsafe vector_contours(
                        frame: frame, channels: channels, levels: values, level_count: levelCount, period: period, smoothness: smoothness, curve_capacity: room.curves, path_capacity: room.paths,
                        least_loop: leastLoop)
                    return unsafe vector_contours_plan(&shape, request, storage, bytes, refusal)
                }
                return unsafe apply(levels)
            }
            let results = try await plan.run(label: "VectorContours", on: ring)
            try RenderingError.checkCancellation()
            let counts = try unsafe results.withRows(of: vector_contour_counts.self, for: vector_contours_role.counts, in: 0..<1) { rows in rows[0] }
            try RenderingError.require(counts.curve_count <= limit, .capacity(Int(counts.curve_count), limit: limit))
            try RenderingError.require(counts.path_count <= counts.curve_count, .unavailable(.plan))
            switch (counts.curve_count, counts.path_count) {
            case (let required, _) where required > room.curves: return (required, room.paths)
            case (_, let required) where required > room.paths: return (room.curves, required)
            default:
                paths = try lines(in: results, counts: counts)
                return nil
            }
        }
        var room = (curves: curves, paths: min(levelCount, curves))
        while let needed = try await trace(room) { room = needed }
        return paths
    }

    private func lines(in results: Pass.Plan.Results, counts: vector_contour_counts) throws(RenderingError) -> [(level: Int, path: VectorPath)] {
        let (paths, verbs, points) = (Int(counts.path_count), Int(counts.verb_count), Int(counts.point_count))
        try RenderingError.require(paths > 0 || points == 0 && verbs == 0, .unavailable(.plan))
        let kind: vector_verb = smoothness > 0 ? .cubic : .line
        func column<Row: BitwiseCopyable, Value>(_ type: Row.Type, _ role: vector_contours_role, _ count: Int, _ read: (Span<Row>) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
            try unsafe results.withRows(of: type, for: role, in: 0..<count, read)
        }
        return try paths == 0
            ? []
            : column(vector_path.self, .paths, paths) { rows throws(RenderingError) in
                try column(vector_verb.self, .verbs, verbs) { codes throws(RenderingError) in
                    try column(SIMD2<Float>.self, .points, points) { places throws(RenderingError) in
                        try column(UInt32.self, .levels, paths) { indices throws(RenderingError) in
                            var joined = 0
                            return try VectorPath.paths(rows, verbs: codes, points: places, weights: Span()) { path, index, samples throws(RenderingError) in
                                try RenderingError.checkCancellation()
                                let level = Int(indices[index])
                                let segments = path.verbs.dropFirst().dropLast(path.verbs.last == .close ? 1 : 0)
                                joined += segments.count
                                try RenderingError.require(samples == 0 && levels.indices.contains(level) && joined <= counts.curve_count, .unavailable(.plan))
                                try RenderingError.require(!segments.isEmpty && segments.allSatisfy { $0 == kind }, .unavailable(.plan))
                                return (level: level, path: path)
                            }
                        }
                    }
                }
            }
    }
}
