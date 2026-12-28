public import CoreGraphics
internal import Encoding
internal import Interface
internal import MemberwiseInit
package import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable(tag: "kind") public enum LayerPosition: Hashable, Sendable {
    case fixed(_ place: UnitPoint)
    case at(_ point: CGPoint)
    case pointer(resting: UnitPoint = .center)
    case drag(resting: UnitPoint = .center)
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerLamp: Hashable, Sendable {
    @TaggedCodable(tag: "kind") public enum Shape: Hashable, Sendable {
        case sphere(radius: EffectLength)
        case disc(radius: EffectLength)
        case panel(width: EffectLength, height: EffectLength)
        case tube(length: EffectLength, radius: EffectLength)
    }

    @TaggedCodable(tag: "kind") public enum Placement: Hashable, Sendable {
        case distant(toward: SIMD3<Float>, radius: Angle)
        case near(_ shape: Shape, at: LayerPosition, height: EffectLength, facing: SIMD3<Float> = SIMD3(0, 0, -1), turn: Angle = .zero)
    }

    public static let key = Self(placement: .distant(toward: SIMD3(-0.42, -0.41, 0.81), radius: .radians(0.28)), intensity: 2.4)
    public static let fill = Self(placement: .distant(toward: SIMD3(0.52, 0.22, 0.82), radius: .radians(0.56)), intensity: 0.7)

    public var placement: Placement
    public var intensity: Float
    public var color: EffectColor = .white
    public var focus: Float = 0
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerRoom: Equatable, Sendable {
    public static let photographic = Self()

    public var sky: EffectColor = .light(metal_studio.photographic.sky)
    public var horizon: EffectColor = .light(metal_studio.photographic.horizon)
    public var strip: EffectColor = .light(metal_studio.photographic.softbox)
    public var ground: Float = metal_studio.photographic.ground
    public var intensity: Float = 0.36
    public var surroundings: Float = 0
    public var reach: EffectLength = 24
}

@MemberwiseInit(.public) public struct LayerLighting: Equatable, Sendable {
    public var lamps: [LayerLamp] = [.key, .fill]
    public var room: LayerRoom = .photographic
    public var white: Float = 100
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension LayerLamp: SharedPart {
    package static var section: String { "lamps" }

    package var stem: String { self == .key ? "key" : self == .fill ? "fill" : "lamp" }
}

extension LayerLighting: Codable {
    private enum CodingKeys: CodingKey { case lamps, room, white }

    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts, plain) = (try decoder.container(keyedBy: CodingKeys.self), DesignParts.of(decoder.userInfo), Self())
        let lamps: [JSONValue]? = try stated.decode(forKey: .lamps)
        self.init(
            lamps: try lamps?.map { lamp throws(RenderingError) -> LayerLamp in try parts.part(lamp) } ?? plain.lamps, room: try stated.decode(forKey: .room, default: plain.room),
            white: try stated.decode(forKey: .white, default: plain.white))
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.of(encoder.userInfo)
        var stated = encoder.container(keyedBy: CodingKeys.self)
        try stated.encode(lamps.map { lamp throws(RenderingError) in try parts.stated(lamp) }, forKey: .lamps)
        try stated.encode(room, forKey: .room)
        try stated.encode(white, forKey: .white)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKS]

extension LayerLighting {
    public static let afternoonSun = falling(SIMD3(0.835, 0.755, 0.604), from: .sun(toward: SIMD3(-0.689, -0.578, 0.438)), room: SIMD3(0.165, 0.245, 0.396))
    public static let highSun = falling(SIMD3(0.901, 0.855, 0.764), from: .sun(toward: SIMD3(-0.250, -0.360, 0.899)), room: SIMD3(0.099, 0.145, 0.236))
    public static let softRoom = falling(SIMD3(repeating: 2 / 3), from: .distant(toward: SIMD3(-0.60, -0.22, 0.77), radius: .radians(0.35)), room: SIMD3(repeating: 1 / 3))
    public static let hardSpot = falling(SIMD3(repeating: 7 / 8), from: .distant(toward: SIMD3(-0.35, -0.35, 0.87), radius: .radians(0.02)), room: SIMD3(repeating: 1 / 8))

    public static func falling(_ light: SIMD3<Float>, from placement: LayerLamp.Placement, room: SIMD3<Float> = .zero) -> Self {
        let ground = metal_studio.photographic.ground
        return Self(
            lamps: [LayerLamp(placement: placement, intensity: placement.facing > 0 ? .pi / placement.facing : 0, color: .light(SIMD4(light, 1)))],
            room: LayerRoom(sky: .light(SIMD4(room, 1)), horizon: .black, strip: .black, ground: ground, intensity: 2 / (1 + ground)))
    }
}

extension LayerLamp.Placement {
    public static func sun(toward direction: SIMD3<Float>) -> Self { .distant(toward: direction, radius: .radians(0.00465)) }

    fileprivate var facing: Float {
        switch self {
        case .distant(let toward, _): LayerLamp.upright(toward).z
        case .near: 1
        }
    }
}

// --- [PLACES]

extension LayerPosition {
    internal var drivers: EffectDriver {
        switch self {
        case .fixed, .at: []
        case .pointer: .hover
        case .drag: .drag
        }
    }

    internal func point(in size: CGSize, following interaction: SurfaceInteraction) -> CGPoint {
        let placed = { (share: UnitPoint) in CGPoint(x: share.x * size.width, y: share.y * size.height) }
        return switch self {
        case .fixed(let share): placed(share)
        case .at(let point): point
        case .pointer(let resting): placed(interaction.location(resting: resting))
        case .drag(let resting): placed(interaction.location(resting: resting, whilePressed: true))
        }
    }
}

extension LayerLamp {
    internal var drivers: EffectDriver {
        switch placement {
        case .distant: []
        case .near(_, let position, _, _, _): position.drivers
        }
    }

    internal func placed(in size: CGSize, following interaction: SurfaceInteraction) -> Self {
        switch placement {
        case .distant: self
        case .near(let shape, let position, let height, let facing, let turn):
            Self(
                placement: .near(
                    shape.fixed(in: EffectFrame(size: size)), at: .at(position.point(in: size, following: interaction)), height: .points(EffectFrame(size: size).points(height)), facing: facing,
                    turn: turn), intensity: intensity, color: color, focus: focus)
        }
    }

    internal func record(in size: CGSize, context: EffectContext) -> metal_light {
        let color = color.sRGB(in: context)
        let arriving = SIMD3(color.x, color.y, color.z) * (max(intensity, 0) * color.w)
        let source = source(in: size, context: context)
        let packed = { (value: SIMD3<Float>) in packed_float3(x: value.x, y: value.y, z: value.z) }
        let none = metal_filtered_texture(handle: 0)
        return metal_light(
            picture: none, profile: none, masks: 0, shape: source.shape, focus: focus, center: packed(source.center), angular_radius: source.radius, across: packed(source.across), mask_count: 0,
            up: packed(source.up), edge: 0, radiance: packed(source.covered > 0 ? arriving / source.covered : .zero), emitter: 0, fade: 0, reserved: 0)
    }

    private func source(in size: CGSize, context: EffectContext) -> Source {
        switch placement {
        case .distant(let toward, let radius): return .distant(toward: Self.upright(toward), radius: min(max(Float(radius.radians), 0x1p-10), 1.5))
        case .near(let shape, let position, let height, let facing, let turn):
            let frame = EffectFrame(size: size)
            let distance = max(Float(frame.points(height)), Float(context.pixelLength))
            return .near(shape.extent(in: frame, seenFrom: distance), above: position.point(in: size, following: context.interaction), distance: distance, axis: Self.upright(facing), turn: turn)
        }
    }

    fileprivate static func upright(_ direction: SIMD3<Float>) -> SIMD3<Float> {
        let length = simd_length(direction)
        return length.isFinite && length > 0 ? SIMD3(direction.x, -direction.y, direction.z) / length : SIMD3(0, 0, 1)
    }
}

extension LayerLamp {
    internal func seen(from size: CGSize, in context: EffectContext) -> (direction: SIMD4<Float>, color: SIMD4<Float>) {
        let source = source(in: size, context: context)
        let isDistant = source.radius > 0
        let offset = source.center - (isDistant ? .zero : SIMD3(Float(size.width) / 2, -Float(size.height) / 2, 0))
        let distance = max(simd_length(offset), .leastNormalMagnitude)
        let radius = isDistant ? source.radius : atan(max(simd_length(source.across), simd_length(source.up)) / distance)
        let light = color.sRGB(in: context)
        let gain = max(intensity, 0) * light.w
        return (SIMD4(offset * SIMD3(1, -1, 1) / distance, radius), SIMD4(light.x, light.y, light.z, 0) * gain)
    }

    fileprivate struct Source {
        let shape: metal_light_shape
        let center: SIMD3<Float>
        let across: SIMD3<Float>
        let up: SIMD3<Float>
        let radius: Float
        let covered: Float

        static func distant(toward: SIMD3<Float>, radius: Float) -> Self {
            Self(shape: metal_light_shape_distant, center: toward, across: SIMD3(1, 0, 0), up: SIMD3(0, 1, 0), radius: radius, covered: .pi * sin(radius) * sin(radius))
        }

        static func near(_ extent: (shape: metal_light_shape, half: SIMD2<Float>, covered: Float), above point: CGPoint, distance: Float, axis: SIMD3<Float>, turn: Angle) -> Self {
            let hint: SIMD3<Float> = abs(axis.x) < 0.99 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)
            let level = simd_normalize(hint - simd_dot(hint, axis) * axis)
            let across = turn.direction.x * level + turn.direction.y * simd_cross(axis, level)
            return Self(
                shape: extent.shape, center: SIMD3(Float(point.x), -Float(point.y), distance), across: across * extent.half.x, up: simd_cross(axis, across) * extent.half.y, radius: 0,
                covered: extent.covered)
        }
    }
}

extension LayerLamp.Shape {
    fileprivate func fixed(in frame: EffectFrame) -> Self {
        let fixed = { (length: EffectLength) in EffectLength.points(frame.points(length)) }
        return switch self {
        case .sphere(let radius): .sphere(radius: fixed(radius))
        case .disc(let radius): .disc(radius: fixed(radius))
        case .panel(let width, let height): .panel(width: fixed(width), height: fixed(height))
        case .tube(let length, let radius): .tube(length: fixed(length), radius: fixed(radius))
        }
    }

    fileprivate func extent(in frame: EffectFrame, seenFrom distance: Float) -> (shape: metal_light_shape, half: SIMD2<Float>, covered: Float) {
        let square = distance * distance
        let measured = { (length: EffectLength) in Float(frame.points(length)) }
        switch self {
        case .sphere(let radius):
            let half = measured(radius)
            return (metal_light_shape_sphere, SIMD2(repeating: half), .pi * min(half * half / square, 1))
        case .disc(let radius):
            let half = measured(radius)
            return (metal_light_shape_ellipse, SIMD2(repeating: half), .pi * half * half / (square + half * half))
        case .panel(let width, let height):
            let half = SIMD2(measured(width), measured(height)) / 2
            return (metal_light_shape_rectangle, half, Self.panel(half / distance))
        case .tube(let length, let radius):
            let half = SIMD2(measured(length) / 2, measured(radius))
            return (metal_light_shape_tube, half, Self.tube(half.x, radius: half.y, seenFrom: distance))
        }
    }

    private static func tube(_ half: Float, radius: Float, seenFrom distance: Float) -> Float { 2 * radius * (half / (distance * distance + half * half) + atan(half / distance) / distance) }

    private static func panel(_ half: SIMD2<Float>) -> Float {
        let reach = (SIMD2<Float>(repeating: 1) + half * half).squareRoot()
        return 2 * (half.x / reach.x * atan(half.y / reach.x) + half.y / reach.y * atan(half.x / reach.y))
    }
}

extension LayerRoom {
    internal func record(in context: EffectContext) -> metal_studio {
        let radiance = { (color: EffectColor) in
            let light = color.sRGB(in: context)
            let gain = light.w * max(intensity, 0)
            return packed_float3(x: light.x * gain, y: light.y * gain, z: light.z * gain)
        }
        var studio = metal_studio.photographic
        (studio.sky, studio.horizon, studio.softbox, studio.ground) = (radiance(sky), radiance(horizon), radiance(strip), ground)
        return studio
    }
}

extension LayerLighting {
    fileprivate func places(in size: CGSize) -> [(index: Int, place: CGPoint)] {
        lamps.indices.compactMap { index -> (index: Int, place: CGPoint)? in
            switch lamps[index].placement {
            case .distant: nil
            case .near(_, let position, _, _, _): (index, position.point(in: size, following: .idle))
            }
        }
    }

    internal func lamp(nearest point: CGPoint, within reach: CGFloat, in size: CGSize) -> Int? {
        let away = places(in: size).map { lamp in (index: lamp.index, distance: hypot(lamp.place.x - point.x, lamp.place.y - point.y)) }
        return away.filter { lamp in lamp.distance <= reach }.min { left, right in left.distance < right.distance }?.index
    }

    internal func moving(_ index: Int, to point: CGPoint, in size: CGSize) -> Self {
        let share = UnitPoint(x: size.width > 0 ? point.x / size.width : 0.5, y: size.height > 0 ? point.y / size.height : 0.5)
        var moved = self
        switch lamps[index].placement {
        case .distant: ()
        case .near(let shape, _, let height, let facing, let turn): moved.lamps[index].placement = .near(shape, at: .fixed(share), height: height, facing: facing, turn: turn)
        }
        return moved
    }

    internal var drivers: EffectDriver { lamps.reduce([]) { held, lamp in held.union(lamp.drivers) } }

    internal var colors: [EffectColor] { lamps.map(\.color) + [room.sky, room.horizon, room.strip] }

    internal func placed(in size: CGSize, following interaction: SurfaceInteraction) -> Self {
        var placed = self
        placed.lamps = lamps.map { lamp in lamp.placed(in: size, following: interaction) }
        placed.room.reach = .points(EffectFrame(size: size).points(room.reach))
        return placed
    }
}
