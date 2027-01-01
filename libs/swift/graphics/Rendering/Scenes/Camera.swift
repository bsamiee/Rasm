internal import Algorithms
public import Containers
internal import Darwin
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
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
    public let minimum: SIMD3<Double>
    public let maximum: SIMD3<Double>

    public var isEmpty: Bool { !all(minimum .<= maximum) }

    public var center: SIMD3<Double> {
        let sum = minimum + maximum
        return (sum / 2).replacing(with: minimum / 2 + maximum / 2, where: simd_abs(sum) .== Double.infinity)
    }

    public var corners: [SIMD3<Double>] { isEmpty ? [] : (0..<8).map { corner in minimum.replacing(with: maximum, where: [corner & 1 != 0, corner & 2 != 0, corner & 4 != 0]) } }

    public func span(along axis: SIMD3<Double>) -> (least: Double, most: Double) {
        let negative = axis .< 0
        let least = minimum.replacing(with: maximum, where: negative)
        let most = maximum.replacing(with: minimum, where: negative)
        return isEmpty ? (.infinity, -.infinity) : (simd_dot(least, axis), simd_dot(most, axis))
    }

    fileprivate func relative(to origin: SIMD3<Double>) -> Self { Self(minimum: minimum - origin, maximum: maximum - origin) }
}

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

    public var isParallel: Bool { projection.kind == .orthographic }
    public var isFlat: Bool { (isParallel || projection.kind == .rectilinear) && !shading_camera_bends(projection.distortion) }
    public var height: Double { Double(projection.size.y) }

    var center: SIMD2<Double> { SIMD2<Double>(projection.center) }

    public static func perspective(height angle: Double) -> Self { Self(.rectilinear, height: angle) }

    public static func parallel(height: Double) -> Self {
        var lens = shading_camera_lens()
        (lens.kind, lens.size.y) = (.orthographic, Float(height))
        return Self(lens)
    }

    public static func fisheye(height angle: Double, factor: Double = 0, sweep: Double = 0) -> Self {
        Self(.fisheye, height: angle) { lens in (lens.factor, lens.sweep) = (Float(factor), Float(sweep)) }
    }

    public static func panorama(height angle: Double = .pi) -> Self { Self(.equirectangular, height: angle) }
    public static func cylindrical(height angle: Double) -> Self { Self(.cylindrical, height: angle) }

    public static func panini(height angle: Double, distance: Double = 1, straightening: Double = 0) -> Self {
        Self(.panini, height: angle) { lens in lens.panini = SIMD2(Float(distance), Float(straightening)) }
    }

    func filling(aspect: Double) -> shading_camera_lens {
        var lens = projection
        (lens.width, lens.height, lens.size.x) = (1, 1, Float(height * aspect))
        return lens
    }

    func scaled(by share: Double) -> Self {
        var lens = self
        lens.projection.size = SIMD2<Float>(SIMD2<Double>(projection.size) * share)
        lens.projection.center = SIMD2<Float>(center * share)
        return lens
    }
}

public struct CameraPose: Editable, Equatable, Sendable {
    public var target: SIMD3<Double>
    public var lens: CameraLens
    public private(set) var distance: Double
    private var turn: simd_quatd

    public init?(eye: SIMD3<Double>, target: SIMD3<Double>, up: SIMD3<Double> = SIMD3(0, 0, 1), lens: CameraLens = .perspective(height: 0.6)) {
        let offset = eye - target
        let distance = offset.magnitude
        switch offset.direction {
        case let backward? where distance.isFinite && up.isFinite && lens.height.isFinite && lens.height > 0:
            let across = simd_cross(up.direction ?? .zero, backward)
            let other = backward.y * backward.y < 0.5 ? SIMD3<Double>(0, 1, 0) : SIMD3<Double>(1, 0, 0)
            let right = simd_normalize(simd_length_squared(across) > 1e-6 ? across : simd_cross(other, backward))
            (self.target, self.lens, self.distance) = (target, lens, distance)
            turn = simd_quatd(simd_double3x3(right, simd_cross(backward, right), backward)).normalized
        default: return nil
        }
    }

    public var right: SIMD3<Double> { turn.act(SIMD3(1, 0, 0)) }
    public var up: SIMD3<Double> { turn.act(SIMD3(0, 1, 0)) }
    public var forward: SIMD3<Double> { turn.act(SIMD3(0, 0, -1)) }
    public var eye: SIMD3<Double> { target.addingProduct(forward, -distance) }
    public var visibleHeight: Double { lens.height * (lens.isParallel ? 1 : distance) }

    // --- [MOVEMENT]

    public func orbited(by angles: SIMD2<Double>, vertical: SIMD3<Double> = SIMD3(0, 0, 1)) -> Self {
        switch vertical.direction {
        case let axis? where angles.isFinite:
            with { pose in
                let sense: Double = simd_dot(up, axis) < -1e-9 ? -1 : 1
                let rotation = simd_quatd(angle: -sense * angles.x, axis: axis) * simd_quatd(angle: -angles.y, axis: right)
                pose.turn = (rotation * turn).normalized
            }
        default: self
        }
    }

    public func dollied(by factor: Double, within heights: ClosedRange<Double> = 1e-9...1e12) -> Self {
        let height = min(max(visibleHeight * factor, heights.lowerBound), heights.upperBound)
        let share = height / visibleHeight
        let next = lens.isParallel ? distance * share : height / lens.height
        let fitted = lens.isParallel ? lens.scaled(by: share) : lens
        return next.isFinite && next > 0 && !factor.isNaN && fitted.height.isFinite && fitted.height > 0 && fitted.center.isFinite ? with { pose in (pose.distance, pose.lens) = (next, fitted) } : self
    }

    // --- [FRAMING]

    public func fitted(to bounds: BoundingBox, aspect: Double, filling share: Double = 0.9, samplesPerEdge: Int = 16) -> Self {
        let window = lens.filling(aspect: aspect)
        let framed = !bounds.isEmpty && bounds.minimum.isFinite && bounds.maximum.isFinite && share > 0 && share.isFinite && shading_camera_exists(window)
        return !framed ? self : lens.isFlat ? fittedFlat(to: bounds, aspect: aspect, filling: share) : fittedRound(to: bounds, through: window, filling: share, samplesPerEdge: max(samplesPerEdge, 1))
    }

    private func fittedRound(to bounds: BoundingBox, through window: shading_camera_lens, filling share: Double, samplesPerEdge: Int) -> Self {
        let steps = (0..<samplesPerEdge).lazy.map { step in Double(step) / Double(samplesPerEdge) - 0.5 }
        let midpoint = samplesPerEdge.isMultiple(of: 2) ? [] : [Double.zero]
        let border = chain(steps, midpoint).lazy.flatMap { step in [SIMD2(step, -0.5), SIMD2(0.5, step), SIMD2(-step, 0.5), SIMD2(-0.5, -step)] }
        let box = bounds.relative(to: bounds.center)
        let radius = pointwiseMax(-box.minimum, box.maximum).magnitude
        switch window.kind {
        case .orthographic:
            let center = SIMD2<Double>(shading_camera_unprojected(window, SIMD2(repeating: 0.5)))
            let x = box.span(along: right)
            let y = box.span(along: up)
            func extent(_ place: SIMD2<Double>) -> Double {
                let point = center.addingProduct(place + 0.5, SIMD2(x.most - x.least, y.most - y.least)) + SIMD2(x.least, y.least)
                let image = shading_camera_image_point(window, packed_float3(x: Float(point.x), y: Float(point.y), z: -1))
                return image.isFinite ? 2 * Double(simd_norm_inf(image - 0.5)) : .infinity
            }
            let width = border.map(extent).max() ?? 0
            let height = width > 0 ? Float(lens.height * width / share) : window.size.y
            let target = bounds.center - across(center)
            let depth = radius > 0 ? 2 * radius : distance
            return height.isFinite && height > 0 && target.isFinite && depth.isFinite ? with { pose in (pose.target, pose.lens.projection.size.y, pose.distance) = (target, height, depth) } : self
        default: break
        }
        func direction(_ place: SIMD2<Double>) -> SIMD3<Double>? {
            let seen = shading_camera_direction(window, SIMD2<Float>(0.5 + place * share))
            return SIMD3<Double>(SIMD3<Float>(seen)).direction
        }
        return direction(.zero).flatMap { axis in
            let edges = border.compactMap(direction).filter { simd_dot($0, axis) > 0 }
            let half = Double(window.sweep) / 2
            let limit = half > 0 && half < .pi ? sin(min(.pi / 2, max(0, half - atan2(hypot(axis.x, axis.y), -axis.z)))) : 1
            let sine = min(limit, edges.map { simd_length(simd_cross($0, axis)) }.min() ?? 1)
            let ahead = window.kind == .rectilinear ? -axis.z : 1
            let reach = radius > 0 ? radius / min(sine, ahead - Camera.nearFraction) : distance
            let middle = across(SIMD2(axis.x, axis.y)) - forward * axis.z
            let target = bounds.center.addingProduct(forward - middle, reach)
            return target.isFinite && reach.isFinite && reach > 0 ? with { pose in (pose.target, pose.distance) = (target, reach) } : nil
        } ?? self
    }

    private func fittedFlat(to bounds: BoundingBox, aspect: Double, filling share: Double) -> Self {
        let box = bounds.relative(to: bounds.center)
        let slope = lens.isParallel ? .zero : forward
        func fit(_ axis: SIMD3<Double>, center: Double, size: Double) -> (middle: Double, reach: Double) {
            let least = box.span(along: axis - slope * (center - size / 2)).least
            let most = box.span(along: axis - slope * (center + size / 2)).most
            return (least / 2 + most / 2, (most - least) / size)
        }
        let height = lens.height * share
        let x = fit(right, center: lens.center.x, size: height * aspect)
        let y = fit(up, center: lens.center.y, size: height)
        let front = box.span(along: -slope).most
        let reach = max(x.reach, y.reach, front / (1 - Camera.nearFraction))
        let scale = reach > 0 ? reach : (lens.isParallel ? 1 : distance)
        let offset = SIMD2(x.middle, y.middle).addingProduct(lens.center, -scale)
        let target = bounds.center + across(offset)
        let fitted = lens.isParallel ? lens.scaled(by: scale) : lens
        let depth = reach > 0 ? (lens.isParallel ? (bounds.maximum - bounds.minimum).magnitude : reach) : distance
        return target.isFinite && depth.isFinite && depth > 0 && reach >= 0 && shading_camera_exists(fitted.filling(aspect: aspect))
            ? with { pose in (pose.target, pose.lens, pose.distance) = (target, fitted, depth) } : self
    }

    private func across(_ image: SIMD2<Double>) -> SIMD3<Double> { right * image.x + up * image.y }
}

public struct Camera: Codable, Equatable, Sendable {
    fileprivate static let nearFraction = 0x1p-20
    private static let skew = 1e-3

    public let origin: SIMD3<Double>
    public let visibleHeight: Double?
    private let placement: shading_camera_pose
    private let depth: shading_camera_depth

    public init?(clipFromWorld: simd_double4x4, from origin: SIMD3<Double> = .zero, order: DepthOrder? = nil) {
        let (a, b, c, d) = clipFromWorld.columns
        let translation = d.addingProduct(a, origin.x).addingProduct(b, origin.y).addingProduct(c, origin.z)
        self.init(rows: simd_double4x4(a, b, c, translation).transpose, origin: origin, order: order)
    }

    public init?(clipFromScene: simd_float4x4, from origin: SIMD3<Double> = .zero, order: DepthOrder? = nil) {
        let (a, b, c, d) = clipFromScene.transpose.columns
        self.init(rows: simd_double4x4(simd_double(a), simd_double(b), simd_double(c), simd_double(d)), origin: origin, order: order)
    }

    public init?(_ pose: CameraPose, aspect: Double, from origin: SIMD3<Double> = .zero, holding boxes: [BoundingBox] = []) {
        let lens = pose.lens.filling(aspect: aspect)
        let (along, depth) =
            pose.lens.isParallel
            ? Self.parallelDepth(of: pose, through: lens, holding: boxes)
            : (-pose.distance, shading_camera_depth(scale: Float(1 / (Self.nearFraction * pose.distance)), offset: 0, empty: 0, reciprocal: 1))
        let forward = pose.forward
        let eye = (pose.target - origin).addingProduct(forward, along)
        self.init(origin: origin, right: pose.right, up: pose.up, forward: forward, eye: eye, lens: lens, depth: depth, visibleHeight: pose.visibleHeight)
    }

    private init?(rows: simd_double4x4, origin: SIMD3<Double>, order: DepthOrder?) {
        let (horizontal, vertical, depth, weight) = rows.columns
        let divisor = simd_make_double3(weight)
        let divides = divisor != .zero
        let scale = divides ? divisor.magnitude : weight.w
        let (x, y, z, w) = (horizontal / scale, vertical / scale, depth / scale, weight / scale)
        let stored = simd_make_double3(z)
        let axis = divides ? simd_make_double3(w) : stored
        let direction = axis / axis.magnitude
        func aligned(_ row: SIMD4<Double>) -> (axis: SIMD3<Double>, scale: Double, shift: Double) {
            let side = simd_make_double3(row)
            let shift = simd_dot(side, direction)
            let lateral = side.addingProduct(direction, -shift)
            let scale = lateral.magnitude
            return (lateral / scale, scale, shift)
        }
        let (right, top) = (aligned(x), aligned(y))
        let slant = SIMD2(right.shift / right.scale, top.shift / top.scale)
        let line = simd_dot(stored, direction)
        let basis = simd_double3x3(right.axis, top.axis, direction).transpose
        let start = divides ? z.w.addingProduct(-w.w, line) : basis.determinant
        let order: DepthOrder = order ?? (start > 0 ? .reversed : .forward)
        let near = 1 - Double(order.test.clear)
        let sign = divides ? 1 : 1 - 2 * near
        let along = divides ? -w.w : (near - z.w) / line
        let place = SIMD3((-x.w).addingProduct(-along, right.shift) / right.scale, (-y.w).addingProduct(-along, top.shift) / top.scale, along)
        let coding = divides ? SIMD2(1, -line) / start : SIMD2(1, -near) / (line * sign)
        let finite = origin.isFinite && scale.isFinite && x.isFinite && y.isFinite && z.isFinite && w.isFinite && start.isFinite && place.isFinite && coding.isFinite && slant.isFinite
        let isSquare = simd_almost_equal_elements(basis * basis.transpose, matrix_identity_double3x3, Self.skew) && stored.addingProduct(direction, -line).magnitude <= Self.skew * stored.magnitude
        switch basis {
        case let basis where finite && isSquare && (divides || simd_norm_inf(slant) < Self.skew):
            var lens = shading_camera_lens()
            (lens.kind, lens.width, lens.height) = (divides ? .rectilinear : .orthographic, 1, 1)
            lens.size = SIMD2<Float>(SIMD2(2 / right.scale, 2 / top.scale))
            lens.center = divides ? SIMD2<Float>(-slant) : .zero
            self.init(
                origin: origin, right: right.axis, up: top.axis, forward: direction * sign, eye: basis.inverse * place, lens: lens,
                depth: shading_camera_depth(scale: Float(coding.x), offset: Float(coding.y), empty: order.test.clear, reciprocal: divides ? 1 : 0), visibleHeight: divides ? nil : 2 / top.scale)
        default: return nil
        }
    }

    private init?(
        origin: SIMD3<Double>, right: SIMD3<Double>, up: SIMD3<Double>, forward: SIMD3<Double>, eye: SIMD3<Double>, lens: shading_camera_lens, depth: shading_camera_depth, visibleHeight: Double?
    ) {
        let (right, up, backward, eye) = (SIMD3<Float>(right), SIMD3<Float>(up), SIMD3<Float>(-forward), SIMD3<Float>(eye))
        let camera = Self(
            origin: origin, placement: shading_camera_pose(view_to_world: packed_float4x4(rows: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(backward, 0), SIMD4(eye, 1))), lens: lens), depth: depth,
            visibleHeight: visibleHeight)
        switch camera {
        case let valid where valid.isDrawable: self = valid
        default: return nil
        }
    }

    private init(origin: SIMD3<Double>, placement: shading_camera_pose, depth: shading_camera_depth, visibleHeight: Double?) {
        (self.origin, self.placement, self.depth, self.visibleHeight) = (origin, placement, depth, visibleHeight)
    }

    public var order: DepthOrder { depth.empty == DepthOrder.reversed.test.clear ? .reversed : .forward }
    package var matrix: simd_float4x4 { get throws(RenderingError) { try view(width: 1, height: 1).clipFromScene } }
    public var clipFromScene: simd_float4x4? { try? matrix }

    private var isDrawable: Bool {
        let (right, up, backward, eye) = placement.view_to_world.rows
        let axes = simd_float3x3(simd_make_float3(right), simd_make_float3(up), simd_make_float3(backward))
        let bend = placement.lens.distortion
        let radial = SIMD4(bend.k1, bend.k2, bend.k3, bend.k4)
        let visible = visibleHeight.map { $0.isFinite && $0 > 0 } ?? true
        return origin.isFinite && visible && eye.isFinite && eye.w == 1 && right.w == 0 && up.w == 0 && backward.w == 0
            && simd_almost_equal_elements(axes.transpose * axes, matrix_identity_float3x3, Float(Self.skew)) && shading_camera_codes_depth(depth) && depth.empty.isFinite
            && shading_camera_exists(placement.lens) && radial.isFinite && bend.p1.isFinite && bend.p2.isFinite && bend.fold.isFinite && bend.fold >= 0
    }

    public func view(width: Int, height: Int, jitter: SIMD2<Float> = .zero) throws(RenderingError) -> shading_camera_view {
        switch (UInt32(exactly: width), UInt32(exactly: height)) {
        case (let width?, let height?) where min(width, height) > 0 && jitter.isFinite && isDrawable:
            var seen = placement
            (seen.lens.width, seen.lens.height) = (width, height)
            return shading_camera_view(camera: seen, depth: depth, jitter: jitter)
        default: throw .unmet(.parameters)
        }
    }

    package func view(of target: any MTLTexture) throws(RenderingError) -> shading_camera_view { try view(width: target.width, height: target.height) }

    package func flatView(of target: any MTLTexture) throws(RenderingError) -> shading_camera_view {
        let seen = try view(of: target)
        _ = try seen.clipFromScene
        return seen
    }

    public func scene(_ place: SIMD3<Double>) -> SIMD3<Float> { SIMD3<Float>(place - origin) }

    public func measured(from origin: SIMD3<Double>) -> Self {
        var moved = placement
        let eye = SIMD3<Double>(simd_make_float3(placement.view_to_world.rows.3))
        moved.view_to_world.rows.3 = SIMD4(SIMD3<Float>((self.origin - origin) + eye), 1)
        return Self(origin: origin, placement: moved, depth: depth, visibleHeight: visibleHeight)
    }

    private static func parallelDepth(of pose: CameraPose, through lens: shading_camera_lens, holding boxes: [BoundingBox]) -> (Double, shading_camera_depth) {
        func meets(_ box: BoundingBox, _ axis: SIMD3<Double>, center: Float, size: Float) -> Bool {
            let span = box.span(along: axis)
            let half = Double(size) / 2
            return span.least <= Double(center) + half && span.most >= Double(center) - half
        }
        let (right, up, forward) = (pose.right, pose.up, pose.forward)
        let distorted = shading_camera_bends(lens.distortion)
        let depths = boxes.lazy.compactMap { bounds -> (least: Double, most: Double)? in
            let box = bounds.relative(to: pose.target)
            let inside = distorted || meets(box, right, center: lens.center.x, size: lens.size.x) && meets(box, up, center: lens.center.y, size: lens.size.y)
            return inside ? box.span(along: forward) : nil
        }.reduce((least: Double.infinity, most: -Double.infinity)) { span, next in (min(span.least, next.least), max(span.most, next.most)) }
        let nearest = (depths.least <= depths.most ? depths.least : 0) - pose.lens.height
        let farthest = (depths.least <= depths.most ? depths.most : 0) + pose.lens.height
        return (nearest, shading_camera_depth(scale: Float(farthest - nearest), offset: 0, empty: 1, reciprocal: 0))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension shading_camera_view {
    package var clipFromScene: simd_float4x4 {
        get throws(RenderingError) {
            let matrices = shading_camera_matrices_of(self)
            try RenderingError.require(matrices.exact != 0, .unsupported, at: "lens", stating: "This pass draws straight lines, and the lens bends them")
            let (x, y, z, w) = (simd_float4x4(columns: matrices.view_to_clip.rows) * simd_float4x4(columns: matrices.world_to_view.rows)).columns
            let shift = SIMD4(2 * jitter.x / Float(camera.lens.width), -2 * jitter.y / Float(camera.lens.height), 0, 0)
            func moved(_ column: SIMD4<Float>) -> SIMD4<Float> { column.addingProduct(shift, column.w) }
            let result = simd_float4x4(moved(x), moved(y), moved(z), moved(w))
            let columns = result.columns
            try RenderingError.require(matrices.stores_depth != 0 && columns.0.isFinite && columns.1.isFinite && columns.2.isFinite && columns.3.isFinite, .parameters)
            return result
        }
    }
}

extension SIMD where Scalar: FloatingPoint { package var isFinite: Bool { indices.allSatisfy { self[$0].isFinite } } }

extension SIMD3 where Scalar == Double {
    fileprivate var magnitude: Double { hypot(x, hypot(y, z)) }

    fileprivate var direction: Self? {
        let scale = simd_norm_inf(self)
        return scale > 0 && isFinite ? simd_normalize(self / scale) : nil
    }
}
