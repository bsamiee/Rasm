internal import Algorithms
public import Containers
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Interface
internal import MemberwiseInit
internal import ParametersLayout
internal import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable(tag: "kind") public enum LayerPosition: Hashable, Sendable {
    case fixed(_ place: UnitPoint)
    case at(_ point: CGPoint)
    case pointer(resting: UnitPoint = .center)
    case drag(resting: UnitPoint = .center)

    var drivers: EffectDriver {
        switch self {
        case .fixed, .at: []
        case .pointer: .hover
        case .drag: .drag
        }
    }

    func point(in size: CGSize, following interaction: SurfaceInteraction) -> CGPoint {
        let placed = { (share: UnitPoint) in CGPoint(x: share.x * size.width, y: share.y * size.height) }
        return switch self {
        case .fixed(let share): placed(share)
        case .at(let point): point
        case .pointer(let resting): placed(interaction.location(resting: resting))
        case .drag(let resting): placed(interaction.location(resting: resting, whilePressed: true))
        }
    }

    func share(in frame: EffectFrame) -> SIMD2<Float> {
        let (size, place) = (frame.bounds.size, point(in: frame.bounds.size, following: frame.context.decorativeInteraction))
        return SIMD2(size.width > 0 ? Float(place.x / size.width) : 0.5, size.height > 0 ? Float(place.y / size.height) : 0.5)
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerLamp: Editable, Hashable, Sendable {
    @TaggedCodable(tag: "kind") public enum Shape: Hashable, Sendable {
        case sphere(radius: EffectLength)
        case disc(radius: EffectLength)
        case panel(width: EffectLength, height: EffectLength)
        case tube(length: EffectLength, radius: EffectLength)

        fileprivate func extent(in frame: EffectFrame, seenFrom distance: Float) -> (shape: shading_light_shape, half: SIMD2<Float>, covered: Float) {
            let square = distance * distance
            let measured = { (length: EffectLength) in Float(frame.points(length)) }
            switch self {
            case .sphere(let radius):
                let half = measured(radius)
                return (shading_light_shape.sphere, SIMD2(repeating: half), .pi * min(half * half / square, 1))
            case .disc(let radius):
                let half = measured(radius)
                return (shading_light_shape.ellipse, SIMD2(repeating: half), .pi * half * half / (square + half * half))
            case .panel(let width, let height):
                let half = SIMD2(measured(width), measured(height)) / 2
                let turned = half / distance
                let reach = (SIMD2<Float>(repeating: 1) + turned * turned).squareRoot()
                let (across, down): (Float, Float) = (atan(turned.y / reach.x), atan(turned.x / reach.y))
                return (shading_light_shape.rectangle, half, 2 * (turned.x / reach.x * across + turned.y / reach.y * down))
            case .tube(let length, let radius):
                let half = SIMD2(measured(length) / 2, measured(radius))
                let turned: Float = atan(half.x / distance)
                return (shading_light_shape.tube, half, 2 * half.y * (half.x / (square + half.x * half.x) + turned / distance))
            }
        }
    }

    @TaggedCodable(tag: "kind") public enum Placement: Hashable, Sendable {
        case distant(toward: SIMD3<Float>, radius: Angle = .radians(0.28))
        case near(_ shape: LayerLamp.Shape, at: LayerPosition, height: EffectLength, facing: SIMD3<Float> = SIMD3(0, 0, -1), turn: Angle = .zero)

        public static func sun(toward direction: SIMD3<Float>) -> Self { .distant(toward: direction, radius: .radians(0.00465)) }
    }

    public static let key = Self(placement: .distant(toward: SIMD3(-0.42, -0.41, 0.81)), intensity: 2.4)
    public static let fill = Self(placement: .distant(toward: SIMD3(0.52, 0.22, 0.82), radius: .radians(0.56)), intensity: 0.7)

    public var placement: Placement
    public var intensity: Float
    public var color: EffectColor = .white
    public var focus: Float = 0

    var drivers: EffectDriver { intensity > 0 ? position?.drivers ?? [] : [] }

    fileprivate var position: LayerPosition? {
        switch placement {
        case .distant: nil
        case .near(_, let position, _, _, _): position
        }
    }

    fileprivate func record(in frame: EffectFrame) -> (lamp: shading_light, light: SIMD4<Float>) {
        let (light, gain) = (color.sRGB(in: frame.context), max(intensity, 0))
        var lamp = shading_light()
        switch placement {
        case .distant(let toward, let radius): lamp = shading_light_facing(shading_light_shape.distant, packed_float3(Self.upright(toward)), Float(radius.radians), light.shone(by: gain))
        case .near(let shape, let position, let height, let facing, let turn):
            let (place, axis) = (position.point(in: frame.bounds.size, following: frame.context.decorativeInteraction), Self.upright(facing))
            let distance = max(Float(frame.points(height)), Float(frame.pixelSpan))
            let (form, half, covered) = shape.extent(in: frame, seenFrom: distance)
            let hint: SIMD3<Float> = abs(axis.x) < 0.99 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)
            let level = simd.normalize(hint - simd.dot(hint, axis) * axis)
            let direction = turn.direction
            let across = direction.x * level + direction.y * simd.cross(axis, level)
            (lamp.shape, lamp.center) = (form, packed_float3(x: Float(place.x), y: -Float(place.y), z: distance))
            (lamp.across, lamp.up) = (packed_float3(across * half.x), packed_float3(simd.cross(axis, across) * half.y))
            lamp.radiance = light.shone(by: covered > 0 ? gain / covered : 0)
        }
        lamp.focus = focus
        return (lamp, light)
    }

    func seen(from size: CGSize, in context: EffectContext) -> (direction: SIMD4<Float>, color: SIMD4<Float>) {
        let (lamp, light) = record(in: EffectFrame(size: size, context: context))
        let isDistant = lamp.shape == shading_light_shape.distant
        let middle: SIMD3<Float> = isDistant ? .zero : SIMD3(Float(size.width) / 2, -Float(size.height) / 2, 0)
        let offset: SIMD3<Float> = SIMD3<Float>(lamp.center) - middle
        let distance = max(simd.length(offset), .leastNormalMagnitude)
        let radius = isDistant ? lamp.angular_radius : atan(max(simd.length(SIMD3<Float>(lamp.across)), simd.length(SIMD3<Float>(lamp.up))) / distance)
        let (toward, gain): (SIMD3<Float>, Float) = (offset * SIMD3(1, -1, 1) / distance, max(intensity, 0) * light.w)
        return (SIMD4(toward, radius), gain * SIMD4(light.x, light.y, light.z, 0))
    }

    fileprivate consuming func moved(_ transform: (LayerPosition) -> LayerPosition) -> Self {
        placement =
            switch placement {
            case .distant: placement
            case .near(let shape, let place, let height, let facing, let turn): .near(shape, at: transform(place), height: height, facing: facing, turn: turn)
            }
        return self
    }

    fileprivate static func upright(_ direction: SIMD3<Float>) -> SIMD3<Float> {
        let length = simd.length(direction)
        return length.isFinite && length > 0 ? SIMD3(direction.x, -direction.y, direction.z) / length : SIMD3(0, 0, 1)
    }
}

extension LayerLamp: SharedPart {
    package static var section: String { "lamps" }

    package var stem: String { self == .key ? "key" : self == .fill ? "fill" : "lamp" }
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerRoom: Equatable, Sendable {
    public var sky: EffectColor = .light(shading_light_studio.photographic.sky)
    public var horizon: EffectColor = .light(shading_light_studio.photographic.horizon)
    public var strip: EffectColor = .light(shading_light_studio.photographic.softbox)
    public var ground: Float = shading_light_studio.photographic.ground
    public var intensity: Float = 0.36
    public var surroundings: Float = 0
    public var reach: EffectLength = 24

    fileprivate func record(in context: EffectContext) -> shading_light_studio {
        let radiance = { (color: EffectColor) in color.sRGB(in: context).shone(by: max(intensity, 0)) }
        return shading_light_studio.photographic.with { studio in (studio.sky, studio.horizon, studio.softbox, studio.ground) = (radiance(sky), radiance(horizon), radiance(strip), ground) }
    }
}

@MemberwiseInit(.public) public struct LayerLighting: Editable, Equatable, Sendable {
    public static let afternoonSun = falling(SIMD3(0.835, 0.755, 0.604), from: .sun(toward: SIMD3(-0.689, -0.578, 0.438)), room: SIMD3(0.165, 0.245, 0.396))
    public static let highSun = falling(SIMD3(0.901, 0.855, 0.764), from: .sun(toward: SIMD3(-0.250, -0.360, 0.899)), room: SIMD3(0.099, 0.145, 0.236))
    public static let softRoom = falling(SIMD3(repeating: 2 / 3), from: .distant(toward: SIMD3(-0.60, -0.22, 0.77), radius: .radians(0.35)), room: SIMD3(repeating: 1 / 3))
    public static let hardSpot = falling(SIMD3(repeating: 7 / 8), from: .distant(toward: SIMD3(-0.35, -0.35, 0.87), radius: .radians(0.02)), room: SIMD3(repeating: 1 / 8))

    public var lamps: [LayerLamp] = [.key, .fill]
    public var room: LayerRoom = LayerRoom()
    public var white: Float = 100

    var drivers: EffectDriver { EffectDriver(lamps.lazy.map(\.drivers)) }
    var colors: [EffectColor] { lamps.map(\.color) + [room.sky, room.horizon, room.strip] }

    public var azimuth: Angle? {
        lamps.firstNonNil { lamp in
            switch lamp.placement {
            case .distant(let toward, _) where toward.isFinite && SIMD2(toward.x, toward.y) != .zero: .radians(atan2(Double(toward.y), Double(toward.x)))
            case .distant, .near: nil
            }
        }
    }

    public consuming func adjusted(azimuth target: Angle? = nil, intensityScale: Float = 1) -> Self {
        let delta: Angle? = target.flatMap { target in azimuth.flatMap { source in target != source && target.radians.isFinite ? target - source : nil } }
        let rotation = delta.map { angle in
            let axis = angle.direction
            return simd_float2x2(axis, SIMD2(-axis.y, axis.x))
        }
        lamps =
            rotation == nil && intensityScale == 1
            ? lamps
            : lamps.map { source in
                source.with { lamp in
                    lamp.intensity *= intensityScale
                    lamp.placement =
                        switch (rotation, source.placement) {
                        case (let turn?, .distant(let toward, let radius)): .distant(toward: SIMD3(turn * SIMD2(toward.x, toward.y), toward.z), radius: radius)
                        case (nil, _), (_, .near): source.placement
                        }
                }
            }
        room.intensity *= intensityScale
        return self
    }

    public static func falling(_ light: SIMD3<Float>, from placement: LayerLamp.Placement, room: SIMD3<Float> = .zero) -> Self {
        let ground = shading_light_studio.photographic.ground
        let facing: Float =
            switch placement {
            case .distant(let toward, _): LayerLamp.upright(toward).z
            case .near: 1
            }
        return Self(
            lamps: [LayerLamp(placement: placement, intensity: facing > 0 ? .pi / facing : 0, color: .light(SIMD4(light, 1)))],
            room: LayerRoom(sky: .light(SIMD4(room, 1)), horizon: .black, strip: .black, ground: ground, intensity: 2 / (1 + ground)))
    }

    func records(in frame: EffectFrame, over stage: CGSize? = nil, from origin: CGPoint) -> (light: effect_layer_light, lamps: [shading_light], excess: RenderingError.Refusal?) {
        let scene = EffectFrame(size: stage ?? frame.bounds.size, context: frame.context)
        let active = lamps.lazy.filter { lamp in lamp.intensity > 0 }
        let limit = Int(effect_layer_most_lamps)
        let excess = lamps.count > limit ? RenderingError.Refusal.count(active.count, within: 0...limit, at: "lighting.lamps") : nil
        let lit: [shading_light] = excess == nil ? active.map { lamp in lamp.record(in: scene).lamp } : []
        let light = effect_layer_light(
            room: room.record(in: frame.context), surroundings: SIMD2(room.surroundings.unitClamped, Float(scene.points(room.reach))), origin: SIMD2(Float(origin.x), Float(origin.y)), white: white,
            lamps: 0)
        return (light, lit, excess)
    }

    fileprivate func lamp(nearest point: CGPoint, within reach: CGFloat, in size: CGSize) -> Int? {
        let away = lamps.enumerated().lazy.compactMap { index, lamp -> (index: Int, distance: CGFloat)? in
            (lamp.position?.point(in: size, following: .idle)).map { place in (index, hypot(place.x - point.x, place.y - point.y)) }
        }
        return away.filter { lamp in lamp.distance <= reach }.min { left, right in left.distance < right.distance }?.index
    }
}

extension LayerLighting: Codable {
    private enum CodingKeys: CodingKey { case lamps, room, white }

    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try decoder.container(keyedBy: CodingKeys.self), DesignParts.of(decoder.userInfo))
        let listed: [JSONValue]? = try stated.decodeIfPresent([JSONValue].self, forKey: .lamps)
        self.init()
        let path = DesignParts.path(for: decoder.codingPath + [CodingKeys.lamps])
        lamps = try listed?.enumerated().map { index, lamp throws(RenderingError) -> LayerLamp in try parts.part(lamp, at: "\(path)[\(index)]") } ?? lamps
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

private struct SurfaceLighting: ViewModifier {
    private struct Grab { let lamp: (index: Int, last: LayerLamp)? }

    @Binding var lighting: LayerLighting

    let reach: CGFloat?
    let interaction: SurfaceInteraction

    @Environment(\.accessibilityReduceHighlightingEffects) private var reducesHighlights

    @State private var space = UUID()
    @State private var size = CGSize.zero
    @State private var grab: Grab?

    func body(content: Content) -> some View {
        let scene = lighting
        let pointer = reducesHighlights ? .idle : interaction
        let placed = scene.with { $0.lamps = scene.lamps.map { lamp in lamp.moved { .at($0.point(in: size, following: pointer)) } } }
        func nearest(_ point: CGPoint) -> Int? { reach.flatMap { distance in placed.lamp(nearest: point, within: distance, in: size) } }
        return content.onGeometryChange(for: CGSize.self, of: \.size) { next in size = next }.coordinateSpace(.named(space)).environment(
            \.sceneLighting, SceneLighting(lighting: placed, size: size, space: space)
        ).pointerDrag(
            .init(minimumDistance: 0, allowsSimultaneousRecognition: true), isEnabled: reach != nil && size.width > 0 && size.height > 0, shouldBegin: { nearest($0.start) != nil },
            onTransition: { transition in
                let next = transition.sample.flatMap { drag in
                    let started = grab ?? Grab(lamp: nearest(drag.startLocation).map { index in (index, scene.lamps[index]) })
                    let place = LayerPosition.fixed(UnitPoint(x: drag.location.x / size.width, y: drag.location.y / size.height))
                    return started.lamp.flatMap { index, last in lighting.lamps.indices.contains(index) && lighting.lamps[index] == last ? (index: index, last: last.moved { _ in place }) : nil }
                }
                grab = transition.phase == .active ? Grab(lamp: next) : nil
                switch next {
                case (let index, let lamp)?: lighting.lamps[index] = lamp
                case nil: break
                }
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func surfaceLighting(_ lighting: Binding<LayerLighting>, grabbedWithin reach: CGFloat = 32) -> some View {
        followingPointer { interaction in SurfaceLighting(lighting: lighting, reach: reach, interaction: interaction) }
    }

    public func surfaceLighting(_ lighting: LayerLighting) -> some View { followingPointer { interaction in SurfaceLighting(lighting: .constant(lighting), reach: nil, interaction: interaction) } }
}
