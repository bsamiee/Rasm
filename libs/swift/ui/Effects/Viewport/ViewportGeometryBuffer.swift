internal import Algorithms
internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportGeometryBuffer<Element: BitwiseCopyable & Sendable>: Sendable {
    public let buffer: any MTLBuffer
    public let count: Int

    public init?(buffer: any MTLBuffer, count: Int) {
        switch count {
        case 0...min(buffer.length / MemoryLayout<Element>.stride, Int(UInt32.max / 16)):
            self.buffer = buffer
            self.count = count
        default: return nil
        }
    }

    public init(_ elements: [Element], device: any MTLDevice) throws(RenderingError) {
        let maximum = Int(UInt32.max / 16)
        try RenderingError.require(elements.count <= maximum, .capacity(elements.count, limit: maximum))
        buffer = try device.buffer(copying: elements.span)
        count = elements.count
    }
}

public struct ViewportLineSegment: BitwiseCopyable, Sendable {
    public enum ArcCoordinates: Sendable {
        case world
        case projected(camera: Camera, pixels: SIMD2<Float>)

        fileprivate var projection: (clipFromScene: simd_float4x4, pixels: SIMD2<Float>)? {
            switch self {
            case .world: nil
            case .projected(let camera, let pixels): camera.clipFromScene.map { clipFromScene in (clipFromScene, pixels) }
            }
        }
    }

    private let record: shader_line_segment

    public init(start: SIMD3<Float>, end: SIMD3<Float>, arc: ClosedRange<Float>, projectedArc: Bool, edgeID: UInt32) {
        record = shader_line_segment(
            start: packed_float3(start), start_arc: arc.lowerBound, end: packed_float3(end), end_arc: arc.upperBound, length: simd_distance(start, end), edge: edgeID, projected: projectedArc ? 1 : 0)
    }

    public static func segments(of points: [SIMD3<Float>], arc: ArcCoordinates, edgeID: UInt32) -> [Self] {
        let (projected, length): (Bool, (SIMD3<Float>, SIMD3<Float>) -> Float) =
            switch arc.projection {
            case nil: (false, { a, b in simd_distance(a, b) })
            case let (clipFromScene, pixels)?:
                (
                    true,
                    { a, b in
                        let first = clipFromScene * SIMD4(a, 1)
                        let second = clipFromScene * SIMD4(b, 1)
                        func span(_ head: Float, _ tail: Float) -> SIMD2<Float> {
                            switch (head < 0, tail < 0) {
                            case (true, true): SIMD2(1, 0)
                            case (true, false): SIMD2(head / (head - tail), 1)
                            case (false, true): SIMD2(0, head / (head - tail))
                            case (false, false): SIMD2(0, 1)
                            }
                        }
                        let near = span(first.z, second.z)
                        let far = span(first.w - first.z, second.w - second.z)
                        let eye = span(first.w - 1e-6, second.w - 1e-6)
                        let start = max(near.x, far.x, eye.x)
                        let end = min(near.y, far.y, eye.y)
                        func projectedPoint(_ at: Float) -> SIMD2<Float> {
                            let clip = first + (second - first) * at
                            return clip.lowHalf / max(clip.w, 1e-6)
                        }
                        return start < end ? simd_length((projectedPoint(end) - projectedPoint(start)) * pixels * 0.5) : 0
                    }
                )
            }
        let pairs = points.adjacentPairs()
        let distance = pairs.lazy.map { length($0.0, $0.1) }.reductions(Float.zero) { total, leg in
            let next = total + leg
            return next.isFinite ? next : total
        }
        return zip(pairs, distance.adjacentPairs()).enumerated().map { index, sample in
            let ((start, end), (lower, upper)) = sample
            return Self(start: start, end: end, arc: lower...upper, projectedArc: projected, edgeID: edgeID &+ UInt32(truncatingIfNeeded: index))
        }
    }
}

public struct ViewportMeshVertex: BitwiseCopyable, Sendable {
    private let record: shader_mesh_vertex

    public init(position: SIMD3<Float>, normal: SIMD3<Float>, color: SIMD4<Float>, objectID: UInt32 = .max) {
        let direction: SIMD3<Float> = simd_clamp(simd_normalize(normal), SIMD3(repeating: -1), SIMD3(repeating: 1))
        let steps = SIMD3<Int32>((direction * 511).rounded(.toNearestOrEven))
        let lanes = SIMD3<UInt32>(truncatingIfNeeded: steps) & 0x3FF
        record = shader_mesh_vertex(position: packed_float3(position), object: objectID, color: SIMD4<Float16>(color), normal: lanes.x | lanes.y << 10 | lanes.z << 20)
    }
}

public struct ViewportGaussian: BitwiseCopyable, Sendable {
    public struct Harmonic: BitwiseCopyable, Sendable {
        private let red: Float16
        private let green: Float16
        private let blue: Float16

        public init(_ color: SIMD3<Float>) { (red, green, blue) = (Float16(color.x), Float16(color.y), Float16(color.z)) }
    }

    private let record: shader_splat

    public init(center: SIMD3<Float>, opacity: Float, covarianceAxes: simd_float3x3) {
        let (first, second, third) = covarianceAxes.columns
        record = shader_splat(center: packed_float3(center), opacity: min(max(0, opacity), 1), axes: (packed_float3(first), packed_float3(second), packed_float3(third)))
    }
}
