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

@MemberwiseInit(.public) public struct BoundingBox: Equatable, Sendable {
    public static let empty = Self(minimum: SIMD3(repeating: .infinity), maximum: SIMD3(repeating: -.infinity))

    public let minimum: SIMD3<Double>
    public let maximum: SIMD3<Double>

    public init(_ points: some Sequence<SIMD3<Double>>) { self = points.reduce(.empty) { held, point in Self(minimum: simd_min(held.minimum, point), maximum: simd_max(held.maximum, point)) } }

    public var isEmpty: Bool { any(minimum .> maximum) }

    public var center: SIMD3<Double> { (minimum + maximum) / 2 }

    public var corners: [SIMD3<Double>] {
        isEmpty ? [] : (0..<8).map { corner in minimum.replacing(with: maximum, where: [corner & 1 != 0, corner & 2 != 0, corner & 4 != 0]) }
    }

    public func span(along axis: SIMD3<Double>) -> (least: Double, most: Double) {
        let middle = simd_dot(center, axis)
        let reach = simd_dot((maximum - minimum) / 2, simd_abs(axis))
        return (middle - reach, middle + reach)
    }

    public func union(_ other: Self) -> Self { Self(minimum: simd_min(minimum, other.minimum), maximum: simd_max(maximum, other.maximum)) }

    public func transformed(by placement: simd_double4x4) -> Self { Self(corners.map { corner in simd_make_double3(placement * SIMD4(corner, 1)) }) }
}

// --- [LENSES] --------------------------------------------------------------------------

public struct CameraLens: Equatable, Sendable {
    public var projection: shading_camera_lens

    public init(_ projection: shading_camera_lens) { self.projection = projection }

    public init(_ projection: shading_camera_lens, height angle: Double) {
        let edge = shading_camera_point(projection, packed_float3(x: 0, y: Float(sin(angle / 2)), z: Float(-cos(angle / 2))))
        self.projection = projection
        self.projection.size.y = 2 * edge.y
    }

    private init(_ kind: shading_camera_projection, height angle: Double, _ edit: (inout shading_camera_lens) -> Void = { _ in }) {
        var projection = shading_camera_lens()
        projection.kind = kind
        edit(&projection)
        self.init(projection, height: angle)
    }

    public static func perspective(height angle: Double) -> Self { Self(.rectilinear, height: angle) }

    public static func parallel(height: Double) -> Self {
        var lens = Self(.orthographic, height: 0)
        lens.projection.size.y = Float(height)
        return lens
    }

    public static func fisheye(height angle: Double, factor: Double = 0, sweep: Double = 0) -> Self {
        Self(.fisheye, height: angle) { lens in (lens.factor, lens.sweep) = (Float(factor), Float(sweep)) }
    }

    public static func panorama(height angle: Double = .pi) -> Self { Self(.equirectangular, height: angle) }

    public static func cylindrical(height angle: Double) -> Self { Self(.cylindrical, height: angle) }

    public static func panini(height angle: Double, distance: Double = 1, straightening: Double = 0) -> Self {
        Self(.panini, height: angle) { lens in lens.panini = SIMD2(Float(distance), Float(straightening)) }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.projection, rhs.projection) }

    public var isParallel: Bool { projection.kind == .orthographic }

    public var isFlat: Bool { [.rectilinear, .orthographic].contains(projection.kind) && !shading_camera_bends(projection.distortion) }

    public var height: Double { Double(projection.size.y) }

    public var shift: SIMD2<Double> {
        get { center / height }
        set { projection.center = SIMD2<Float>(newValue * height) }
    }

    var center: SIMD2<Double> { SIMD2<Double>(projection.center) }

    func filling(aspect: Double) -> shading_camera_lens {
        var lens = projection
        (lens.width, lens.height, lens.size.x) = (1, 1, projection.size.y * Float(aspect))
        return lens
    }

    func scaled(by share: Double) -> Self {
        var lens = self
        lens.projection.size *= Float(share)
        lens.projection.center *= Float(share)
        return lens
    }
}

// --- [POSES] ---------------------------------------------------------------------------

public struct CameraPose: Equatable, Sendable {
    private static let heights = 1e-9...1e12

    public var target: SIMD3<Double>
    public var lens: CameraLens
    public private(set) var distance: Double
    private var turn: simd_quatd

    public init?(eye: SIMD3<Double>, target: SIMD3<Double>, up: SIMD3<Double> = SIMD3(0, 0, 1), lens: CameraLens = .perspective(height: 0.6)) {
        let distance = simd_distance(eye, target)
        let backward = (eye - target) / distance
        let levels: [SIMD3<Double>] = [simd_normalize(up), SIMD3(0, 1, 0), SIMD3(1, 0, 0)]
        switch levels.lazy.map({ level in simd_cross(level, backward) }).first(where: { axis in simd_length(axis) > 1e-3 }) {
        case let across?:
            (self.target, self.lens, self.distance) = (target, lens, distance)
            turn = Self.turn(right: simd_normalize(across), backward: backward)
        case nil: return nil
        }
    }

    private static func turn(right: SIMD3<Double>, backward: SIMD3<Double>) -> simd_quatd { simd_quatd(simd_double3x3(right, simd_cross(backward, right), backward)) }

    public var right: SIMD3<Double> { turn.act(SIMD3(1, 0, 0)) }
    public var up: SIMD3<Double> { turn.act(SIMD3(0, 1, 0)) }
    public var forward: SIMD3<Double> { turn.act(SIMD3(0, 0, -1)) }
    public var eye: SIMD3<Double> { target - forward * distance }
    public var visibleHeight: Double { visibleHeight(at: target) }

    public func visibleHeight(at point: SIMD3<Double>) -> Double { lens.height * (lens.isParallel ? 1 : simd_dot(point - eye, forward)) }

    public func direction(at place: SIMD2<Double>, aspect: Double) -> SIMD3<Double>? {
        let seen = shading_camera_direction(lens.filling(aspect: aspect), SIMD2<Float>(place))
        return seen.z.isFinite ? across(SIMD2(Double(seen.x), Double(seen.y))) - forward * Double(seen.z) : nil
    }

    public func point(at place: SIMD2<Double>, aspect: Double) -> SIMD3<Double> {
        let window: SIMD2<Double> = SIMD2(aspect, -1) * lens.height
        let image: SIMD2<Double> = lens.center + (place - 0.5) * window
        let bent: SIMD3<Double>? = lens.isFlat ? nil : direction(at: place, aspect: aspect).map { direction in eye + direction * distance } ?? target
        return bent ?? target + across(image) * (lens.isParallel ? 1 : distance)
    }

    public func origin(keeping held: SIMD3<Double>? = nil) -> SIMD3<Double> {
        let center = lens.isParallel ? target : eye
        let reach = 4 * visibleHeight
        return held.flatMap { held in simd_distance(held, center) <= reach ? held : nil } ?? center
    }

    // --- [MOVEMENT]

    public func orbited(by angles: SIMD2<Double>, around pivot: SIMD3<Double>? = nil, vertical: SIMD3<Double> = SIMD3(0, 0, 1)) -> Self {
        turned(by: -angles, around: pivot ?? target, vertical: vertical)
    }

    public func looked(by angles: SIMD2<Double>, vertical: SIMD3<Double> = SIMD3(0, 0, 1)) -> Self { turned(by: angles, around: eye, vertical: vertical) }

    public func panned(by offset: SIMD2<Double>, holding point: SIMD3<Double>? = nil) -> Self {
        let held = point.map { point in visibleHeight(at: point) } ?? 0
        let height = held > 0 ? held : visibleHeight
        return with { pose in pose.target += across(SIMD2(-offset.x, offset.y)) * height }
    }

    public func dollied(by factor: Double, toward point: SIMD3<Double>? = nil) -> Self {
        let pivot = point ?? target
        let height = min(max(visibleHeight * factor, Self.heights.lowerBound), Self.heights.upperBound)
        let share = height / visibleHeight
        return with { pose in
            pose.target = pivot + (target - pivot) * share
            pose.distance *= share
            pose.lens = lens.isParallel ? lens.scaled(by: share) : lens
        }
    }

    // --- [FRAMING]

    public func fitted(to bounds: BoundingBox, aspect: Double, filling share: Double = 0.9) -> Self {
        lens.isFlat || bounds.isEmpty ? fittedFlat(to: bounds, aspect: aspect, filling: share) : fittedRound(to: bounds, aspect: aspect, filling: share)
    }

    private func fittedRound(to bounds: BoundingBox, aspect: Double, filling share: Double) -> Self {
        let middle = direction(at: SIMD2(0.5, 0.5), aspect: aspect) ?? forward
        let steps: [Double] = (-8...8).map { step in Double(step) / 16 }
        let border: [SIMD2<Double>] = steps.flatMap { step in [SIMD2(step, -0.5), SIMD2(step, 0.5), SIMD2(-0.5, step), SIMD2(0.5, step)] }
        let edges = border.compactMap { place in direction(at: 0.5 + place * share, aspect: aspect) }
        let cosine: Double = edges.map { edge in simd_dot(edge, middle) }.reduce(0, max)
        let radius = simd_distance(bounds.minimum, bounds.maximum) / 2
        let reach: Double = radius > 0 && cosine < 1 ? radius / (1 - cosine * cosine).squareRoot() : distance
        return with { pose in (pose.target, pose.distance) = (bounds.center + (forward - middle) * reach, reach) }
    }

    private func fittedFlat(to bounds: BoundingBox, aspect: Double, filling share: Double) -> Self {
        let half: SIMD2<Double> = SIMD2(aspect, 1) * (lens.height * share / 2)
        let (low, high) = (lens.center - half, lens.center + half)
        let slope: Double = lens.isParallel ? 0 : 1
        let edges = bounds.corners.map { corner in
            let place = turn.inverse.act(corner - bounds.center)
            let (side, toward) = (SIMD2(place.x, place.y), place.z * slope)
            return (least: side + low * toward, most: side + high * toward)
        }
        let least = edges.reduce(SIMD2(repeating: Double.infinity)) { held, edge in simd_min(held, edge.least) }
        let most = edges.reduce(SIMD2(repeating: -Double.infinity)) { held, edge in simd_max(held, edge.most) }
        let reach = simd_reduce_max((most - least) / (high - low))
        let middle: SIMD2<Double> = (most + least) / 2
        return switch reach {
        case Double.leastNonzeroMagnitude...Double.greatestFiniteMagnitude:
            with { pose in
                pose.target = bounds.center + across(middle - lens.center * reach)
                (pose.lens, pose.distance) = lens.isParallel ? (lens.scaled(by: reach), simd_distance(bounds.minimum, bounds.maximum)) : (lens, reach)
            }
        case 0: with { pose in pose.target = bounds.center }
        default: self
        }
    }

    public func framed(through lens: CameraLens) -> Self {
        let share = visibleHeight / lens.height
        return with { pose in (pose.lens, pose.distance) = lens.isParallel ? (lens.scaled(by: share), distance) : (lens, share) }
    }

    public func twoPointPerspective(vertical: SIMD3<Double> = SIMD3(0, 0, 1)) -> Self? {
        let axis = simd_normalize(vertical)
        let rise = simd_dot(forward, axis)
        let level = forward - axis * rise
        let run = simd_length(level)
        return switch run {
        case _ where lens.isParallel: self
        case 1e-3... where [.rectilinear, .cylindrical, .panini].contains(lens.projection.kind):
            with { pose in
                let ahead = level / run
                pose.turn = Self.turn(right: simd_cross(ahead, axis), backward: -ahead)
                pose.distance = distance * run
                pose.target = eye + ahead * pose.distance
                pose.lens = lens.scaled(by: 1 / run)
                pose.lens.projection.center.y += Float(rise / run)
            }
        default: nil
        }
    }

    // --- [STEPS]

    private func across(_ image: SIMD2<Double>) -> SIMD3<Double> { right * image.x + up * image.y }

    private func turned(by angles: SIMD2<Double>, around pivot: SIMD3<Double>, vertical: SIMD3<Double>) -> Self {
        let axis = simd_normalize(vertical)
        let sense: Double = simd_dot(up, axis) < -1e-9 ? -1 : 1
        let rotation = simd_quatd(angle: sense * angles.x, axis: axis) * simd_quatd(angle: angles.y, axis: right)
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
    public let origin: SIMD3<Double>
    public let visibleHeight: Double?
    private let placement: shading_camera_pose
    private let depth: shading_camera_depth
    private let whole: shading_camera_lens

    private init(origin: SIMD3<Double>, placement: shading_camera_pose, depth: shading_camera_depth, visibleHeight: Double?, within whole: shading_camera_lens? = nil) {
        (self.origin, self.placement, self.depth, self.visibleHeight, self.whole) = (origin, placement, depth, visibleHeight, whole ?? placement.lens)
    }

    private init?(
        origin: SIMD3<Double>, right: SIMD3<Double>, up: SIMD3<Double>, forward: SIMD3<Double>, eye: SIMD3<Double>, lens: shading_camera_lens, depth: shading_camera_depth,
        visibleHeight: Double?
    ) {
        let (right, up, backward, eye) = (SIMD3<Float>(right), SIMD3<Float>(up), SIMD3<Float>(-forward), SIMD3<Float>(eye))
        let camera = Self(
            origin: origin, placement: shading_camera_pose(view_to_world: metal_packed_float4x4(rows: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(backward, 0), SIMD4(eye, 1))), lens: lens), depth: depth,
            visibleHeight: visibleHeight)
        switch camera.drawable {
        case let camera?: self = camera
        case nil: return nil
        }
    }

    public init?(clipFromWorld: simd_double4x4, from origin: SIMD3<Double> = .zero, order: DepthOrder? = nil) {
        var clipFromScene = clipFromWorld
        clipFromScene.columns.3 = clipFromWorld * SIMD4(origin, 1)
        let rows = clipFromScene.transpose
        let divisor = simd_make_double3(rows.columns.3)
        let divides = simd_length_squared(divisor) > 0
        let (x, y, z, w) = (rows * (1 / (divides ? simd_length(divisor) : rows.columns.3.w))).columns
        let (across, up, stored, ahead) = (simd_make_double3(x), simd_make_double3(y), simd_make_double3(z), simd_make_double3(w))
        let sides = simd_double3x3(across, up, divides ? ahead : stored).transpose.inverse
        func place(_ third: Double) -> SIMD3<Double> { sides * SIMD3(-x.w, -y.w, third) }
        let start = divides ? simd_dot(stored, place(-w.w)) + z.w : simd_dot(stored, simd_cross(across, up))
        let order: DepthOrder = order ?? (start > 0 ? .reversed : .forward)
        let near = 1 - Double(order.test.clear)
        let forward = simd_normalize(divides ? ahead : stored * (1 - 2 * near))
        func aligned(_ row: SIMD3<Double>) -> (axis: SIMD3<Double>, scale: Double, shift: Double) {
            let shift = simd_dot(row, forward)
            let lateral = row - forward * shift
            return (simd_normalize(lateral), simd_length(lateral), shift)
        }
        let (right, top, line) = (aligned(across), aligned(up), aligned(stored))
        let slant = SIMD2(right.shift / right.scale, top.shift / top.scale)
        let coding: SIMD2<Double> = divides ? SIMD2(1, -line.shift) / start : SIMD2(1, -near) / line.shift
        let isSquare = abs(simd_dot(right.axis, top.axis)) < Self.skew && line.scale <= Self.skew * simd_length(stored) && (divides || simd_reduce_max(simd_abs(slant)) < Self.skew)
        var lens = shading_camera_lens()
        (lens.kind, lens.width, lens.height) = (divides ? .rectilinear : .orthographic, 1, 1)
        lens.size = SIMD2<Float>(SIMD2(2 / right.scale, 2 / top.scale))
        lens.center = divides ? SIMD2<Float>(-slant) : .zero
        switch start {
        case _ where isSquare && start != 0:
            self.init(
                origin: origin, right: right.axis, up: top.axis, forward: forward, eye: place(divides ? -w.w : near - z.w), lens: lens,
                depth: shading_camera_depth(scale: Float(coding.x), offset: Float(coding.y), empty: order.test.clear, reciprocal: divides ? 1 : 0),
                visibleHeight: divides ? nil : 2 / top.scale)
        default: return nil
        }
    }

    public init?(clipFromScene: simd_float4x4, from origin: SIMD3<Double> = .zero, order: DepthOrder? = nil) {
        let (a, b, c, d) = clipFromScene.columns
        let camera = Self(clipFromWorld: simd_double4x4(simd_double(a), simd_double(b), simd_double(c), simd_double(d)), order: order)
        switch camera {
        case let camera?: self.init(origin: origin, placement: camera.placement, depth: camera.depth, visibleHeight: camera.visibleHeight)
        case nil: return nil
        }
    }

    public init?(_ pose: CameraPose, aspect: Double, from origin: SIMD3<Double> = .zero, holding boxes: [BoundingBox] = []) {
        let (right, up, forward) = (pose.right, pose.up, pose.forward)
        let lens = pose.lens.filling(aspect: aspect)
        let (eye, depth): (SIMD3<Double>, shading_camera_depth) =
            switch pose.lens.isParallel {
            case true: Self.parallelDepth(of: pose, through: lens, holding: boxes)
            case false: (pose.eye, shading_camera_depth(scale: Float(0x1p20 / pose.distance), offset: 0, empty: 0, reciprocal: 1))
            }
        self.init(origin: origin, right: right, up: up, forward: forward, eye: eye - origin, lens: lens, depth: depth, visibleHeight: pose.visibleHeight)
    }

    private static func parallelDepth(of pose: CameraPose, through lens: shading_camera_lens, holding boxes: [BoundingBox]) -> (eye: SIMD3<Double>, depth: shading_camera_depth) {
        func meets(_ box: BoundingBox, _ axis: SIMD3<Double>, center: Float, size: Float) -> Bool {
            let span = box.span(along: axis)
            let middle = simd_dot(pose.target, axis) + Double(center)
            let half = Double(size) / 2
            return span.least <= middle + half && span.most >= middle - half
        }
        let depths = boxes.filter { box in
            !box.isEmpty && meets(box, pose.right, center: lens.center.x, size: lens.size.x) && meets(box, pose.up, center: lens.center.y, size: lens.size.y)
        }.map { box in box.span(along: pose.forward) }
        let place = simd_dot(pose.target, pose.forward)
        let nearest = (depths.lazy.map(\.least).min() ?? place) - pose.lens.height
        let farthest = (depths.lazy.map(\.most).max() ?? place) + pose.lens.height
        return (pose.target + pose.forward * (nearest - place), shading_camera_depth(scale: Float(farthest - nearest), offset: 0, empty: 1, reciprocal: 0))
    }

    private static let skew = 1e-3

    private var drawable: Self? {
        let (right, up, backward, eye) = placement.view_to_world.rows
        let rows = [right, up, backward, eye, SIMD4(depth.scale, depth.offset, 0, 0)]
        let isFinite = rows.allSatisfy { row in row.indices.allSatisfy { lane in row[lane].isFinite } }
        return isFinite && shading_camera_exists(placement.lens) && depth.scale != 0 ? self : nil
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.origin == rhs.origin && lhs.visibleHeight == rhs.visibleHeight && identical(lhs.placement, rhs.placement) && identical(lhs.depth, rhs.depth) && identical(lhs.whole, rhs.whole)
    }

    public var order: DepthOrder { depth.empty == DepthOrder.reversed.test.clear ? .reversed : .forward }

    public func view(width: Int, height: Int, jitter: SIMD2<Float> = .zero) throws(RenderingError) -> shading_camera_view {
        switch (UInt32(exactly: width), UInt32(exactly: height)) {
        case (let width?, let height?) where min(width, height) > 0:
            var seen = placement
            (seen.lens.width, seen.lens.height) = (width, height)
            return shading_camera_view(camera: seen, depth: depth, jitter: jitter)
        default: throw .unmet(.parameters)
        }
    }

    package func view(of target: any MTLTexture) throws(RenderingError) -> shading_camera_view { try view(width: target.width, height: target.height) }

    package func whole(of part: any MTLTexture) throws(RenderingError) -> shading_camera_view {
        let size = SIMD2(Double(part.width), Double(part.height)) * SIMD2<Double>(whole.size) / SIMD2<Double>(placement.lens.size)
        let pose = shading_camera_pose(view_to_world: placement.view_to_world, lens: whole)
        return try Self(origin: origin, placement: pose, depth: depth, visibleHeight: visibleHeight).view(width: Int(size.x.rounded()), height: Int(size.y.rounded()))
    }

    package func flatView(of target: any MTLTexture) throws(RenderingError) -> shading_camera_view {
        _ = try matrix
        return try view(of: target)
    }

    package var matrix: simd_float4x4 {
        get throws(RenderingError) {
            switch clipFromScene {
            case let matrix?: matrix
            case nil: throw .refused(RenderingError.Refusal(.unsupported, at: "lens", stating: "This pass draws straight lines, and the lens bends them"))
            }
        }
    }

    public var clipFromScene: simd_float4x4? {
        let matrices = shading_camera_matrices_of(shading_camera_view(camera: placement, depth: depth, jitter: .zero))
        return matrices.exact == 0 ? nil : simd_float4x4(columns: matrices.view_to_clip.rows) * simd_float4x4(columns: matrices.world_to_view.rows)
    }

    // --- [PLACES]

    public func scene(_ place: SIMD3<Double>) -> SIMD3<Float> { SIMD3<Float>(place - origin) }

    public func scene(_ placement: simd_double4x4) -> simd_float4x4 {
        let (x, y, z, place) = placement.columns
        return simd_float4x4(SIMD4<Float>(x), SIMD4<Float>(y), SIMD4<Float>(z), SIMD4(scene(simd_make_double3(place)), 1))
    }

    public func world(_ point: SIMD3<Float>) -> SIMD3<Double> { origin + SIMD3<Double>(point) }

    public func place(of point: SIMD3<Double>) -> SIMD2<Double>? {
        let (right, up, backward, eye) = placement.view_to_world.rows
        let offset = point - world(simd_make_float3(eye))
        let view = [right, up, backward].map { axis in Float(simd_dot(offset, SIMD3<Double>(simd_make_float3(axis)))) }
        let place = shading_camera_image_point(placement.lens, packed_float3(x: view[0], y: view[1], z: view[2]))
        return place.x.isFinite && place.y.isFinite ? SIMD2<Double>(place) : nil
    }

    public func measured(from origin: SIMD3<Double>) -> Self {
        var moved = placement
        let eye = world(simd_make_float3(placement.view_to_world.rows.3))
        moved.view_to_world.rows.3 = SIMD4(SIMD3<Float>(eye - origin), 1)
        return Self(origin: origin, placement: moved, depth: depth, visibleHeight: visibleHeight, within: whole)
    }

    // --- [PICTURES]

    public func cropped(to corner: SIMD2<Double>, size share: SIMD2<Double>) -> Self? {
        var part = placement
        let size = SIMD2<Double>(placement.lens.size)
        let offset: SIMD2<Double> = (corner + share / 2 - 0.5) * size
        part.lens.center += SIMD2<Float>(SIMD2(offset.x, -offset.y))
        part.lens.size = SIMD2<Float>(size * share)
        return Self(origin: origin, placement: part, depth: depth, visibleHeight: visibleHeight, within: whole).drawable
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
