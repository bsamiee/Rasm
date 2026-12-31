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
        try await traced(in: field, along: slopes, room: (curves: 1 << 16, paths: 1 << 12), on: ring)
    }

    private func traced(
        in field: any MTLTexture, along slopes: (any MTLTexture)?, room: (curves: UInt32, paths: UInt32), on ring: FrameRing
    ) async throws(RenderingError) -> [(level: Int, path: VectorPath)] {
        let reading: [vector_contours_role: Pass.Plan.Resource?] = [.field: .texture(field), .slopes: slopes.map { slopes in .texture(slopes) }]
        let plan = unsafe Pass.Plan(vector_contours_plan, reading: reading, making: [.paths, .verbs, .points, .levels, .counts], library: .bundle(VectorScene.shaders)) { arena in
            unsafe vector_contours(
                frame: frame, channels: channels, levels: arena.copy(levels), level_count: UInt32(clamping: levels.count), period: period, smoothness: smoothness, curve_capacity: room.curves,
                path_capacity: room.paths, least_loop: leastLoop)
        }
        let results = try await plan.run(label: "VectorContours", on: ring)
        func rows<Row: BitwiseCopyable>(_ role: vector_contours_role, _ count: UInt32) throws(RenderingError) -> [Row] { try unsafe results.rows(of: Row.self, for: role, in: 0..<Int(count)) }
        let counts: vector_contour_counts = try rows(.counts, 1)[0]
        let wanted = (curves: max(room.curves, counts.curve_count), paths: max(room.paths, counts.path_count))
        func lines() throws(RenderingError) -> [(level: Int, path: VectorPath)] {
            let levels: [UInt32] = try rows(.levels, counts.path_count)
            let paths = try VectorPath.paths(rows(.paths, counts.path_count), verbs: rows(.verbs, counts.verb_count), points: rows(.points, counts.point_count), weights: [])
            return zip(levels, paths).map { level, path in (level: Int(level), path: path) }
        }
        return try await wanted == room ? lines() : traced(in: field, along: slopes, room: wanted, on: ring)
    }
}
