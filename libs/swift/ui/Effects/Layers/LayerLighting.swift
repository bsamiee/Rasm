public import CoreGraphics
internal import Encoding
internal import EffectsLayout
internal import Foundation
internal import Interface
internal import MemberwiseInit
public import Rendering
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

@DefaultedCodable @MemberwiseInit(.public) public struct LayerLamp: Editable, Hashable, Sendable {
    @TaggedCodable(tag: "kind") public enum Shape: Hashable, Sendable {
        case sphere(radius: EffectLength)
        case disc(radius: EffectLength)
        case panel(width: EffectLength, height: EffectLength)
        case tube(length: EffectLength, radius: EffectLength)
    }

    @TaggedCodable(tag: "kind") public enum Placement: Hashable, Sendable {
        case distant(toward: SIMD3<Float>, radius: Angle)
        case near(_ shape: Shape, at: LayerPosition, height: EffectLength, facing: SIMD3<Float> = SIMD3(0, 0, -1), turn: Angle = .zero)

        public static func sun(toward direction: SIMD3<Float>) -> Self { .distant(toward: direction, radius: .radians(0.00465)) }
    }

    public static let key = Self(placement: .distant(toward: SIMD3(-0.42, -0.41, 0.81), radius: .radians(0.28)), intensity: 2.4)
    public static let fill = Self(placement: .distant(toward: SIMD3(0.52, 0.22, 0.82), radius: .radians(0.56)), intensity: 0.7)

    public var placement: Placement
    public var intensity: Float
    public var color: EffectColor = .white
    public var focus: Float = 0
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerRoom: Equatable, Sendable {
    public var sky: EffectColor = .light(metal_studio.photographic.sky)
    public var horizon: EffectColor = .light(metal_studio.photographic.horizon)
    public var strip: EffectColor = .light(metal_studio.photographic.softbox)
    public var ground: Float = metal_studio.photographic.ground
    public var intensity: Float = 0.36
    public var surroundings: Float = 0
    public var reach: EffectLength = 24
}

@MemberwiseInit(.public) public struct LayerLighting: Editable, Equatable, Sendable {
    public var lamps: [LayerLamp] = [.key, .fill]
    public var room: LayerRoom = LayerRoom()
    public var white: Float = 100
    @Init(.ignore) private var stage: CGSize? = nil
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension LayerLamp: SharedPart {
    package static var section: String { "lamps" }

    package var stem: String { self == .key ? "key" : self == .fill ? "fill" : "lamp" }
}

extension LayerLighting: Codable {
    private enum CodingKeys: CodingKey { case lamps, room, white }

    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try decoder.container(keyedBy: CodingKeys.self), DesignParts.of(decoder.userInfo))
        let listed: [JSONValue]? = try stated.decodeIfPresent([JSONValue].self, forKey: .lamps)
        self.init()
        lamps = try listed?.map { lamp throws(RenderingError) -> LayerLamp in try parts.part(lamp) } ?? lamps
        room = try stated.decode(forKey: .room, default: room)
        white = try stated.decode(forKey: .white, default: white)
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
        let facing: Float =
            switch placement {
            case .distant(let toward, _): LayerLamp.upright(toward).z
            case .near: 1
            }
        return Self(
            lamps: [LayerLamp(placement: placement, intensity: facing > 0 ? .pi / facing : 0, color: .light(SIMD4(light, 1)))],
            room: LayerRoom(sky: .light(SIMD4(room, 1)), horizon: .black, strip: .black, ground: ground, intensity: 2 / (1 + ground)))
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
    fileprivate var position: LayerPosition? {
        get {
            switch placement {
            case .distant: nil
            case .near(_, let position, _, _, _): position
            }
        }
        set {
            switch (placement, newValue) {
            case (.near(let shape, _, let height, let facing, let turn), let position?): placement = .near(shape, at: position, height: height, facing: facing, turn: turn)
            case (.near, nil), (.distant, _): ()
            }
        }
    }
}

extension LayerLighting {
    internal var drivers: EffectDriver { EffectDriver(lamps.compactMap(\.position?.drivers)) }

    internal var colors: [EffectColor] { lamps.map(\.color) + [room.sky, room.horizon, room.strip] }

    fileprivate func placed(in size: CGSize, following interaction: SurfaceInteraction) -> Self {
        with { scene in
            scene.stage = size
            scene.lamps = lamps.map { lamp in lamp.with { lamp in lamp.position = lamp.position.map { position in .at(position.point(in: size, following: interaction)) } } }
        }
    }

    fileprivate func lamp(nearest point: CGPoint, within reach: CGFloat, in size: CGSize) -> Int? {
        let away = lamps.enumerated().compactMap { index, lamp -> (index: Int, distance: CGFloat)? in
            lamp.position.map { position in position.point(in: size, following: .idle) }.map { place in (index, hypot(place.x - point.x, place.y - point.y)) }
        }
        return away.filter { lamp in lamp.distance <= reach }.min { left, right in left.distance < right.distance }?.index
    }
}

// --- [RECORDS]

extension LayerLighting {
    internal func records(in frame: EffectFrame, from origin: CGPoint) -> (light: effect_layer_light, lamps: [metal_light]) {
        let scene = EffectFrame(size: stage ?? frame.bounds.size, context: frame.context)
        let lit = lamps.lazy.filter { lamp in lamp.intensity > 0 }.prefix(Int(effect_layer_most_lamps)).map { lamp in lamp.record(in: scene) }
        let light = effect_layer_light(
            room: room.record(in: frame.context), surroundings: SIMD2(room.surroundings.unit, Float(max(scene.points(room.reach), 0))), origin: SIMD2(Float(origin.x), Float(origin.y)), white: white,
            lamps: 0)
        return (light, Array(lit))
    }
}

extension LayerRoom {
    fileprivate func record(in context: EffectContext) -> metal_studio {
        let radiance = { (color: EffectColor) in color.sRGB(in: context).shone(by: max(intensity, 0)) }
        return metal_studio.photographic.with { studio in (studio.sky, studio.horizon, studio.softbox, studio.ground) = (radiance(sky), radiance(horizon), radiance(strip), ground) }
    }
}

extension LayerLamp {
    internal func record(in frame: EffectFrame) -> metal_light {
        let light = color.sRGB(in: frame.context)
        let arriving = max(intensity, 0) * light.w * SIMD3(light.x, light.y, light.z)
        var (lamp, covered) = (metal_light(), Float.zero)
        switch placement {
        case .distant(let toward, let radius):
            let half = min(max(Float(radius.radians), 0x1p-10), 1.5)
            (lamp.shape, lamp.angular_radius, lamp.center) = (metal_light_shape_distant, half, packed_float3(Self.upright(toward)))
            (lamp.across, lamp.up) = (packed_float3(x: 1, y: 0, z: 0), packed_float3(x: 0, y: 1, z: 0))
            covered = .pi * sin(half) * sin(half)
        case .near(let shape, let position, let height, let facing, let turn):
            let (place, axis) = (position.point(in: frame.bounds.size, following: frame.context.interaction), Self.upright(facing))
            let distance = max(Float(frame.points(height)), Float(frame.context.pixelLength))
            let (form, half, share) = shape.extent(in: frame, seenFrom: distance)
            let hint: SIMD3<Float> = abs(axis.x) < 0.99 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)
            let level = simd_normalize(hint - simd_dot(hint, axis) * axis)
            let across = turn.direction.x * level + turn.direction.y * simd_cross(axis, level)
            (lamp.shape, lamp.center) = (form, packed_float3(x: Float(place.x), y: -Float(place.y), z: distance))
            (lamp.across, lamp.up) = (packed_float3(across * half.x), packed_float3(simd_cross(axis, across) * half.y))
            covered = share
        }
        (lamp.focus, lamp.radiance) = (focus, packed_float3(covered > 0 ? arriving / covered : .zero))
        return lamp
    }

    internal func seen(from size: CGSize, in context: EffectContext) -> (direction: SIMD4<Float>, color: SIMD4<Float>) {
        let (lamp, light) = (record(in: EffectFrame(size: size, context: context)), color.sRGB(in: context))
        let measured = { (vector: packed_float3) in SIMD3(vector.x, vector.y, vector.z) }
        let isDistant = lamp.shape == metal_light_shape_distant
        let offset = measured(lamp.center) - (isDistant ? .zero : SIMD3(Float(size.width) / 2, -Float(size.height) / 2, 0))
        let distance = max(simd_length(offset), .leastNormalMagnitude)
        let radius = isDistant ? lamp.angular_radius : atan(max(simd_length(measured(lamp.across)), simd_length(measured(lamp.up))) / distance)
        return (SIMD4(offset * SIMD3(1, -1, 1) / distance, radius), SIMD4(SIMD3(light.x, light.y, light.z), 0) * (max(intensity, 0) * light.w))
    }

    fileprivate static func upright(_ direction: SIMD3<Float>) -> SIMD3<Float> {
        let length = simd_length(direction)
        return length.isFinite && length > 0 ? SIMD3(direction.x, -direction.y, direction.z) / length : SIMD3(0, 0, 1)
    }
}

extension LayerLamp.Shape {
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
            let turned = half / distance
            let reach = (SIMD2<Float>(repeating: 1) + turned * turned).squareRoot()
            return (metal_light_shape_rectangle, half, 2 * (turned.x / reach.x * atan(turned.y / reach.x) + turned.y / reach.y * atan(turned.x / reach.y)))
        case .tube(let length, let radius):
            let half = SIMD2(measured(length) / 2, measured(radius))
            return (metal_light_shape_tube, half, 2 * half.y * (half.x / (square + half.x * half.x) + atan(half.x / distance) / distance))
        }
    }
}

// --- [SCENES]

private struct LampHandles: ViewModifier {
    @Binding var lighting: LayerLighting
    let reach: CGFloat

    @State private var size = CGSize.zero
    @State private var grab: (start: CGPoint, lamp: Int?)?

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGSize.self, of: \.size) { next in size = next }.surfaceLighting(lighting).simultaneousGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local).onChanged { value in
                let held = grab.flatMap { grab in grab.start == value.startLocation ? grab : nil } ?? (value.startLocation, lighting.lamp(nearest: value.startLocation, within: reach, in: size))
                grab = held
                switch held.lamp {
                case let index?: lighting.lamps[index].position = .fixed(UnitPoint(x: value.location.x / max(size.width, 1), y: value.location.y / max(size.height, 1)))
                case nil: ()
                }
            })
    }
}

private struct SurfaceLighting: ViewModifier {
    let lighting: LayerLighting
    let interaction: SurfaceInteraction

    @State private var space = UUID()
    @State private var size = CGSize.zero

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGSize.self, of: \.size) { next in size = next }.coordinateSpace(.named(space)).environment(
            \.sceneLighting, SceneLighting(lighting: lighting.placed(in: size, following: interaction), space: space))
    }
}

extension View {
    public func surfaceLighting(_ lighting: Binding<LayerLighting>, grabbedWithin reach: CGFloat = 32) -> some View { modifier(LampHandles(lighting: lighting, reach: reach)) }

    public func surfaceLighting(_ lighting: LayerLighting) -> some View { followingPointer { interaction in SurfaceLighting(lighting: lighting, interaction: interaction) } }
}
