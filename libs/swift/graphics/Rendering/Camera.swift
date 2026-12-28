internal import Darwin
internal import MemberwiseInit
@unsafe @preconcurrency package import Metal
public import ShadingLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum DepthOrder: Equatable, Sendable {
    case forward
    case reversed

    package var test: (clear: Float, compare: MTLCompareFunction) {
        switch self {
        case .forward: (1, .lessEqual)
        case .reversed: (0, .greaterEqual)
        }
    }
}

public enum CameraLens: Equatable, Sendable {
    case perspective(height: Float)
    case parallel(height: Float)
}

@MemberwiseInit(.public) public struct BoundingBox: Equatable, Sendable {
    public static let empty = Self(minimum: SIMD3(repeating: .infinity), maximum: SIMD3(repeating: -.infinity))

    public let minimum: SIMD3<Float>
    public let maximum: SIMD3<Float>

    public init(_ points: some Sequence<SIMD3<Float>>) { self = points.reduce(.empty) { held, point in Self(minimum: simd_min(held.minimum, point), maximum: simd_max(held.maximum, point)) } }

    public var isEmpty: Bool { any(minimum .> maximum) }

    public var center: SIMD3<Float> { (minimum + maximum) / 2 }

    public var corners: [SIMD3<Float>] {
        isEmpty ? [] : (0..<8).map { corner in minimum.replacing(with: maximum, where: [corner & 1 != 0, corner & 2 != 0, corner & 4 != 0]) }
    }

    public func union(_ other: Self) -> Self { Self(minimum: simd_min(minimum, other.minimum), maximum: simd_max(maximum, other.maximum)) }

    public func transformed(by placement: simd_float4x4) -> Self { Self(corners.map { corner in simd_make_float3(placement * SIMD4(corner, 1)) }) }
}

// --- [POSES] ---------------------------------------------------------------------------

public struct CameraPose: Equatable, Sendable {
    public var target: SIMD3<Float>
    public var lens: CameraLens
    public private(set) var distance: Float
    private var turn: simd_quatf

    public init?(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float> = SIMD3(0, 0, 1), lens: CameraLens = .perspective(height: 0.6)) {
        let distance = simd_distance(eye, target)
        let backward = (eye - target) / distance
        let across = [simd_normalize(up), SIMD3(0, 1, 0), SIMD3(1, 0, 0)].lazy.map { level in simd_cross(level, backward) }.first { axis in simd_length(axis) > 1e-3 }
        switch across {
        case let across?:
            let right = simd_normalize(across)
            (self.target, self.lens, self.distance) = (target, lens, distance)
            turn = simd_quatf(simd_float3x3(columns: (right, simd_cross(backward, right), backward)))
        case nil: return nil
        }
    }

    public var right: SIMD3<Float> { turn.act(SIMD3(1, 0, 0)) }
    public var up: SIMD3<Float> { turn.act(SIMD3(0, 1, 0)) }
    public var forward: SIMD3<Float> { turn.act(SIMD3(0, 0, -1)) }
    public var eye: SIMD3<Float> { target - forward * distance }

    public var visibleHeight: Float {
        switch lens {
        case .perspective(let height): 2 * distance * tan(height / 2)
        case .parallel(let height): height
        }
    }

    public func point(at place: SIMD2<Float>, aspect: Float) -> SIMD3<Float> {
        let offset = (place - 0.5) * SIMD2(aspect, -1) * visibleHeight
        return target + right * offset.x + up * offset.y
    }

    // --- [MOVEMENT]

    public func orbited(by angles: SIMD2<Float>, around pivot: SIMD3<Float>? = nil, vertical: SIMD3<Float> = SIMD3(0, 0, 1)) -> Self {
        turned(by: -angles, around: pivot ?? target, vertical: vertical)
    }

    public func looked(by angles: SIMD2<Float>, vertical: SIMD3<Float> = SIMD3(0, 0, 1)) -> Self { turned(by: angles, around: eye, vertical: vertical) }

    public func panned(by offset: SIMD2<Float>) -> Self { with { pose in pose.target += (up * offset.y - right * offset.x) * visibleHeight } }

    public func dollied(by factor: Float, toward point: SIMD3<Float>? = nil) -> Self {
        with { pose in
            let pivot = point ?? target
            pose.target = pivot + (target - pivot) * factor
            pose.distance *= factor
            pose.lens =
                switch lens {
                case .perspective: lens
                case .parallel(let height): .parallel(height: height * factor)
                }
        }
    }

    public func fitted(to bounds: BoundingBox, aspect: Float, filling share: Float = 0.9) -> Self {
        let corners = bounds.corners.map { corner in turn.inverse.act(corner - bounds.center) }
        let reaches = corners.map { corner in (side: max(abs(corner.x) / aspect, abs(corner.y)) / share, toward: corner.z) }
        let widest = reaches.lazy.map(\.side).max() ?? 0
        return widest > 0
            ? with { pose in
                pose.target = bounds.center
                switch lens {
                case .perspective(let height): pose.distance = reaches.lazy.map { reach in reach.side / tan(height / 2) + reach.toward }.max() ?? distance
                case .parallel: (pose.lens, pose.distance) = (.parallel(height: 2 * widest), simd_distance(bounds.minimum, bounds.maximum))
                }
            } : self
    }

    private func turned(by angles: SIMD2<Float>, around pivot: SIMD3<Float>, vertical: SIMD3<Float>) -> Self {
        let rotation = simd_quatf(angle: angles.x, axis: simd_normalize(vertical)) * simd_quatf(angle: angles.y, axis: right)
        return with { pose in
            pose.target = pivot + rotation.act(target - pivot)
            pose.turn = (rotation * turn).normalized
        }
    }

    private func with(_ edit: (inout Self) -> Void) -> Self {
        var pose = self
        edit(&pose)
        return pose
    }
}

// --- [CAMERAS] -------------------------------------------------------------------------

public struct Camera: Equatable, Sendable {
    public let clipFromWorld: simd_float4x4
    public let order: DepthOrder

    public init?(clipFromWorld: simd_float4x4, order: DepthOrder? = nil) {
        let columns = clipFromWorld.columns
        let rows = simd_double4x4(simd_double(columns.0), simd_double(columns.1), simd_double(columns.2), simd_double(columns.3)).transpose
        let (across, up, stored, weight) = rows.columns
        let (x, y, z, w) = (simd_make_double3(across), simd_make_double3(up), simd_make_double3(stored), simd_make_double3(weight))
        let normal = simd_cross(x, y)
        let divisor = simd_length_squared(w)
        let start: Double =
            switch divisor {
            case 0: simd_dot(z, normal) * weight.w
            case _ where simd_dot(w, normal) == 0: 0
            default: (stored.w * divisor).addingProduct(-simd_dot(z, w), weight.w)
            }
        let finite = [across, up, stored, weight].allSatisfy { row in row.indices.allSatisfy { row[$0].isFinite } }
        switch start {
        case _ where finite && start != 0:
            let inferred: DepthOrder =
                switch start.sign {
                case .minus: .forward
                case .plus: .reversed
                }
            self.clipFromWorld = clipFromWorld
            self.order = order ?? inferred
        default: return nil
        }
    }

    public init?(_ pose: CameraPose, aspect: Float, holding bounds: BoundingBox = .empty) {
        let eye = SIMD3<Double>(pose.eye)
        func row(_ axis: SIMD3<Float>) -> SIMD4<Double> {
            let direction = SIMD3<Double>(axis)
            return SIMD4(direction, -simd_dot(direction, eye))
        }
        func clip(halfHeight: Double, stored: SIMD4<Double>, weight: SIMD4<Double>) -> simd_float4x4 {
            simd_float4x4(rows: [row(pose.right) / (halfHeight * Double(aspect)), row(pose.up) / halfHeight, stored, weight].map { row in SIMD4<Float>(row) })
        }
        let ahead = row(pose.forward)
        let target = Double(pose.distance)
        switch pose.lens {
        case .perspective(let height): self.init(clipFromWorld: clip(halfHeight: tan(Double(height) / 2), stored: SIMD4(0, 0, 0, target / 1_000), weight: ahead), order: .reversed)
        case .parallel(let height):
            let depths = bounds.corners.map { corner in simd_dot(ahead, SIMD4(SIMD3<Double>(corner), 1)) }
            let nearest = depths.reduce(target, min) - Double(height)
            let farthest = depths.reduce(target, max) + Double(height)
            let stored = (SIMD4(0, 0, 0, farthest) - ahead) / (farthest - nearest)
            self.init(clipFromWorld: clip(halfHeight: Double(height) / 2, stored: stored, weight: SIMD4(0, 0, 0, 1)), order: .reversed)
        }
    }

    public func view(width: Int, height: Int, jitter: SIMD2<Float> = .zero) throws(RenderingError) -> metal_depth_view {
        try metal_depth_view(clipFromWorld: clipFromWorld, width: width, height: height, cleared: order.test.clear, jitter: jitter)
    }

    package func view(of target: any MTLTexture) throws(RenderingError) -> metal_depth_view { try view(width: target.width, height: target.height) }

    // --- [JITTER]

    public func jittered(pixels: SIMD2<Float>, extent: SIMD2<Float>) -> Self? {
        let offset = pixels * SIMD2(2, -2) / extent
        let (a, b, c, d) = clipFromWorld.columns
        let translation = SIMD4(offset.x, offset.y, 0, 0)
        return Self(clipFromWorld: simd_float4x4(columns: (a + translation * a.w, b + translation * b.w, c + translation * c.w, d + translation * d.w)), order: order)
    }

    public static func jitter(sample: UInt32) -> SIMD2<Float> {
        let index = sample &+ 1
        func radicalInverse(_ base: UInt32) -> Float {
            let scale = 1 / Double(base)
            let first = (digits: index, weight: scale)
            let places = sequence(first: first) { place -> (digits: UInt32, weight: Double)? in place.digits < base ? nil : (place.digits / base, place.weight * scale) }
            return Float(places.reduce(0.0) { sum, place in sum.addingProduct(Double(place.digits % base), place.weight) })
        }
        return SIMD2(radicalInverse(2), radicalInverse(3)) - 0.5
    }
}

extension metal_depth_view {
    public init(clipFromWorld: simd_float4x4, width: Int, height: Int, cleared: Float, jitter: SIMD2<Float> = .zero) throws(RenderingError) {
        let extent =
            switch (UInt32(exactly: width), UInt32(exactly: height)) {
            case (let width?, let height?) where min(width, height) > 0: SIMD2(width, height)
            default: throw RenderingError.unmet(.parameters)
            }
        let rows = simd_double4x4(simd_double(clipFromWorld.columns.0), simd_double(clipFromWorld.columns.1), simd_double(clipFromWorld.columns.2), simd_double(clipFromWorld.columns.3)).transpose
        let divisor = simd_make_double3(rows.columns.3)
        let perspective = simd_length_squared(divisor) > 0
        let (across, down, stored, weight) = (rows * (1 / (perspective ? simd_length(divisor) : rows.columns.3.w))).columns
        let near = 1 - Double(cleared)
        let away = simd_make_double3(perspective ? weight : stored * (1 - 2 * near))
        let heading = simd_normalize(away)
        func aligned(_ row: SIMD4<Double>) -> (axis: SIMD3<Double>, scale: Double, shift: Double) {
            let shift = simd_dot(simd_make_double3(row), heading)
            let lateral = simd_make_double3(row) - shift * heading
            return (simd_normalize(lateral), simd_length(lateral), shift)
        }
        let (right, up, depth) = (aligned(across), aligned(down), aligned(stored))
        let planes = simd_double3x3(simd_make_double3(across), simd_make_double3(down), simd_make_double3(perspective ? weight : stored)).transpose
        let origin = planes.inverse * SIMD3(-across.w, -down.w, perspective ? -weight.w : near - stored.w)
        let start = simd_dot(simd_make_double3(stored), origin) + stored.w
        let coding = SIMD2<Float>(perspective ? SIMD2(1, -depth.shift) / start : SIMD2(1, -start) / depth.shift)
        let size = SIMD2<Float>(SIMD2(2 / right.scale, 2 / up.scale))
        let center = SIMD2<Float>(SIMD2(-right.shift / right.scale, -up.shift / up.scale))
        let skew = max(abs(simd_dot(right.axis, up.axis)), depth.scale / simd_length(simd_make_double3(stored)))
        let axis = { (vector: SIMD3<Double>, weight: Float) in SIMD4(SIMD3<Float>(vector), weight) }
        let basis = (axis(right.axis, 0), axis(up.axis, 0), axis(-heading, 0), axis(origin, 1))
        let packed = [basis.0, basis.1, basis.2, basis.3, SIMD4(lowHalf: size, highHalf: center), SIMD4(lowHalf: coding, highHalf: jitter)]
        let finite = packed.allSatisfy { row in row.indices.allSatisfy { row[$0].isFinite } }
        try RenderingError.require((cleared == 0 || cleared == 1) && finite && size.min() > 0 && coding.x != 0 && skew < Self.largestSkew, .parameters)
        self.init(
            camera: metal_camera_parameters(
                view_to_world: metal_packed_float4x4(rows: basis),
                lens: metal_projection_parameters(
                    kind: perspective ? .rectilinear : .orthographic, upright: 1, width: extent.x, height: extent.y, across: .clamp, down: .clamp, center: center, size: size, has_distortion: 0,
                    distortion: metal_lens_distortion_parameters(), sweep: 0, focal_ratio: 0, panini: .zero, alpha: 0)),
            depth: metal_depth_coding(scale: coding.x, offset: coding.y, empty: cleared, reciprocal: perspective ? 1 : 0), jitter: jitter)
    }

    private static var largestSkew: Double { 1e-3 }
}
