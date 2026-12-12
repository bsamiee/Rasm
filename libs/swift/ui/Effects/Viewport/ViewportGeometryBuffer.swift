internal import Algorithms
public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
public import simd

// --- [MODELS] --------------------------------------------------------------------------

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

    public init(_ elements: [Element], device: any MTLDevice) throws(DomainError<MetalPipelineReason>) {
        let stride = MemoryLayout<Element>.stride
        let maximum = min(device.maxBufferLength / stride, Int(UInt32.max / 16))
        let uploaded: (any MTLBuffer)? =
            switch elements.count {
            case 0: device.makeBuffer(length: stride, options: .storageModeShared)
            case ..<(maximum + 1):
                elements.withUnsafeBytes { bytes in unsafe bytes.baseAddress.flatMap { address in unsafe device.makeBuffer(bytes: address, length: bytes.count, options: .storageModeShared) } }
            default: throw .init(subject: "Viewport.Geometry", reason: .invalidPassUsage("The geometry exceeds Metal's buffer or index limit"))
            }
        buffer = try viewportResource(uploaded, label: "Viewport.Geometry")
        count = elements.count
    }
}

public struct ViewportLineSegment: BitwiseCopyable, Sendable {
    public enum ArcCoordinates: Sendable {
        case world
        case projected(camera: ViewportCamera, pixels: SIMD2<Float>)
    }

    private let start: SIMD4<Float>
    private let end: SIMD4<Float>
    private let attributes: SIMD4<Float>

    public init(start: SIMD3<Float>, end: SIMD3<Float>, arc: ClosedRange<Float>, projectedArc: Bool, edgeID: UInt32) {
        self.start = SIMD4(start, arc.lowerBound)
        self.end = SIMD4(end, arc.upperBound)
        attributes = SIMD4(Float(bitPattern: edgeID), projectedArc ? 1 : 0, simd_distance(start, end), 0)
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
                        let ka = min(first.z, first.w - 1e-6)
                        let kb = min(second.z, second.w - 1e-6)
                        let t = ka / (ka - kb)
                        let crossing = first + (second - first) * t
                        let start = ka >= 0 ? first : crossing
                        let end = kb >= 0 ? second : crossing
                        let a = SIMD2(start.x, start.y) / max(start.w, 1e-6)
                        let b = SIMD2(end.x, end.y) / max(end.w, 1e-6)
                        return max(ka, kb) >= 0 ? simd_length((b - a) * pixels * 0.5) : 0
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
    private let position: SIMD4<Float>
    private let normal: SIMD4<Float>
    private let color: SIMD4<Float>

    public init(position: SIMD3<Float>, normal: SIMD3<Float>, color: SIMD4<Float>, objectID: UInt32 = .max) {
        self.position = SIMD4(position, Float(bitPattern: objectID))
        self.normal = SIMD4(normal, 0)
        self.color = color
    }
}

public struct ViewportGaussian: BitwiseCopyable, Sendable {
    private let centerOpacity: SIMD4<Float>
    private let xDeviation: SIMD4<Float>
    private let yDeviation: SIMD4<Float>
    private let zDeviation: SIMD4<Float>

    public init(center: SIMD3<Float>, opacity: Float, covarianceAxes: simd_float3x3) {
        centerOpacity = SIMD4(center, min(max(0, opacity), 1))
        xDeviation = SIMD4(covarianceAxes.columns.0, 0)
        yDeviation = SIMD4(covarianceAxes.columns.1, 0)
        zDeviation = SIMD4(covarianceAxes.columns.2, 0)
    }
}
