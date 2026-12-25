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
        case projected(camera: ViewportCamera, pixels: SIMD2<Float>)
    }

    private let record: LineSegmentRecord

    public init(start: SIMD3<Float>, end: SIMD3<Float>, arc: ClosedRange<Float>, projectedArc: Bool, edgeID: UInt32) {
        record = LineSegmentRecord(
            start: PackedFloat3(start), startArc: arc.lowerBound, end: PackedFloat3(end), endArc: arc.upperBound, length: simd_distance(start, end), edge: edgeID, projected: projectedArc ? 1 : 0)
    }

    public static func segments(of points: [SIMD3<Float>], arc: ArcCoordinates, edgeID: UInt32) -> [Self] {
        let (projected, length): (Bool, (SIMD3<Float>, SIMD3<Float>) -> Float) =
            switch arc {
            case .world: (false, { a, b in simd_distance(a, b) })
            case .projected(let camera, let pixels):
                (
                    true,
                    { a, b in
                        let first = camera.clipFromWorld * SIMD4(a, 1)
                        let second = camera.clipFromWorld * SIMD4(b, 1)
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
    private let record: MeshVertexRecord

    public init(position: SIMD3<Float>, normal: SIMD3<Float>, color: SIMD4<Float>, objectID: UInt32 = .max) {
        let steps = SIMD3<Int32>((simd_clamp(simd_normalize(normal), -1, 1) * 511).rounded(.toNearestOrEven))
        let lanes = SIMD3<UInt32>(truncatingIfNeeded: steps) & 0x3FF
        record = MeshVertexRecord(position: PackedFloat3(position), object: objectID, color: SIMD4<Float16>(color), normal: lanes.x | lanes.y << 10 | lanes.z << 20)
    }
}

public struct ViewportGaussian: BitwiseCopyable, Sendable {
    public struct Harmonic: BitwiseCopyable, Sendable {
        private let red: Float16
        private let green: Float16
        private let blue: Float16

        public init(_ color: SIMD3<Float>) { (red, green, blue) = (Float16(color.x), Float16(color.y), Float16(color.z)) }
    }

    private let record: SplatRecord

    public init(center: SIMD3<Float>, opacity: Float, covarianceAxes: simd_float3x3) {
        let (first, second, third) = covarianceAxes.columns
        record = SplatRecord(center: PackedFloat3(center), opacity: min(max(0, opacity), 1), axes: (PackedFloat3(first), PackedFloat3(second), PackedFloat3(third)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PackedFloat3 { fileprivate init(_ value: SIMD3<Float>) { self.init(x: value.x, y: value.y, z: value.z) } }
