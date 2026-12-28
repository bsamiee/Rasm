internal import Darwin
internal import Encoding
internal import Imaging
internal import Interface
internal import ParametersLayout
public import Rendering
public import SimulationLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

enum ParticleOrigin {
    case shape(simulation_particle_shape_source)
    case grid(simulation_particle_grid_source)
    case child(simulation_particle_child_source)

    var birth: simulation_particle_birth {
        switch self {
        case .shape(let given): given.birth
        case .grid(let given): given.birth
        case .child(let given): given.birth
        }
    }

    var emission: simulation_particle_emission? {
        switch self {
        case .shape(let given): given.emission
        case .grid, .child: nil
        }
    }

    var isGrid: Bool {
        switch self {
        case .grid: true
        case .shape, .child: false
        }
    }
}

public struct ParticleLook: Codable, Equatable, Sendable {
    private enum CodingKeys: CodingKey { case colors, covers, fadeStart, record }

    public var colors: [[EffectColor]]?
    public var covers: Bool
    public var fadeStart: Double

    private let record: AuthoredRecord

    public init(_ look: simulation_particle_look, colors: [[EffectColor]]? = nil, covers: Bool = false, fadeStart: Double = 1, _ members: FieldMember<simulation_particle_look>...) {
        (self.colors, self.covers, self.fadeStart, record) = (colors, covers, fadeStart, AuthoredRecord(look, members))
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        colors = try fields.decode(forKey: .colors)
        covers = try fields.decode(forKey: .covers)
        fadeStart = try fields.decode(forKey: .fadeStart)
        record = try DesignParts.of(decoder.userInfo).record(fields.decode(forKey: .record), as: simulation_particle_look.self)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(colors, forKey: .colors)
        try fields.encode(covers, forKey: .covers)
        try fields.encode(fadeStart, forKey: .fadeStart)
        try fields.encode(record, forKey: .record)
    }

    var drivers: EffectDriver { record.drivers }

    func drawn(in context: EffectContext, as space: PixelColorSpace) -> AuthoredRecord {
        colors.map { ramps in
            let strength = record.stated(as: simulation_particle_look.self).opacity
            let stated: [[EffectColor]] = ramps.isEmpty ? [[]] : ramps
            let inks = stated.map { ramp -> [SIMD4<Float>] in
                let drawn: [EffectColor] = ramp.isEmpty ? [.theme(\.primaryInk)] : ramp
                return drawn.map { color in context.light(color, in: space) * strength }
            }
            let paint = Self.fade(Self.families(of: inks.map(Self.ramp)), from: Float(fadeStart))
            let lit = record.adding(FieldMember.varying(\simulation_particle_look.light, following: Following(paint, lane: .each)))
            return covers ? lit.adding(FieldMember.varying(\simulation_particle_look.opacity, following: Following(paint, lane: .w))) : lit.setting(\simulation_particle_look.opacity, to: 0)
        } ?? record
    }

    private static func ramp(through inks: [SIMD4<Float>]) -> Field {
        let last = Float(max(1, inks.count - 1))
        return inks.count == 1 ? .value(inks[0]) : Following(.lived, at: inks.enumerated().map { index, ink in .init(Float(index) / last, ink) }, blend: .linear).answered
    }

    private static func families(of ramps: [Field]) -> Field {
        ramps.dropFirst().enumerated().reduce(ramps.first ?? .value(1)) { held, next in
            let first = Float(next.offset + 1) / Float(ramps.count)
            return held.combined(.over, with: next.element, within: Following(.particle(.kin), at: [.init(first, 0), .init(first, 1)], blend: .step).answered)
        }
    }

    private static func fade(_ paint: Field, from start: Float) -> Field {
        start < 1 ? paint.combined(.product, with: Following(.lived, at: [.init(max(0, start), 1), .init(1, 0)], blend: .linear).answered) : paint
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

extension SimulationRow where Row == simulation_particle_origin {
    var origin: ParticleOrigin {
        switch simulation_particle_origin(rawValue: type) {
        case .grid: .grid(record.stated())
        case .child: .child(record.stated())
        case .shape, .some(.none), nil: .shape(record.stated())
        }
    }

    func laid(over bounds: SIMD2<Float>) -> Self { laid(over: SIMD3(bounds, 2e-3), from: SIMD3(-bounds / 2, -1e-3)) }

    func cells(over bounds: SIMD2<Float>) -> Double {
        let grid = laid(over: bounds).record.stated(as: simulation_particle_grid_source.self)
        func cells(across half: Float) -> Double { max(1, Double(2 * half / grid.width).rounded()) }
        return cells(across: grid.shape.extent.x) * cells(across: grid.shape.extent.y)
    }

    func begun(after lead: Double, in context: EffectContext) -> Self {
        origin.emission.map { emission in setting { record in record.setting(\simulation_particle_shape_source.emission, to: emission.begun(after: lead, in: context)) } } ?? self
    }
}

extension SimulationRow where Row == simulation_particle_force {
    func pulling(toward place: SIMD2<Float>, by presence: Float) -> Self {
        let stated = type == simulation_particle_attraction.number ? record.stated(as: simulation_particle_attraction.self) : nil
        return stated.map { stated in
            var pull = stated
            (pull.center, pull.pull, pull.swirl) = (packed_float3(SIMD3(place, 0)), stated.pull * presence, stated.swirl * presence)
            return setting { record in record.setting(\simulation_particle_attraction.self, to: pull) }
        } ?? self
    }
}

// --- [KINDS]

extension simulation_particle_shape_source: ShapedRecord {
    public static let plain = Self()
    public static var kind: simulation_particle_origin { .shape }
}
extension simulation_particle_grid_source: ShapedRecord {
    public static let plain = Self.coarse_sand
    public static var kind: simulation_particle_origin { .grid }
}
extension simulation_particle_child_source: RowRecord { public static var kind: simulation_particle_origin { .child } }
extension simulation_particle_gravity: RowRecord { public static var kind: simulation_particle_force { .gravity } }
extension simulation_particle_water: RowRecord { public static var kind: simulation_particle_force { .water } }
extension simulation_particle_air: RowRecord { public static var kind: simulation_particle_force { .air } }
extension simulation_particle_turbulence: RowRecord { public static var kind: simulation_particle_force { .turbulence } }
extension simulation_particle_attraction: RowRecord { public static var kind: simulation_particle_force { .attraction } }
extension simulation_particle_flock: RowRecord { public static var kind: simulation_particle_force { .flock } }
extension simulation_particle_limit: RowRecord { public static var kind: simulation_particle_force { .limit } }
extension simulation_particle_burning: RowRecord { public static var kind: simulation_particle_force { .burning } }
extension simulation_particle_heat: RowRecord { public static var kind: simulation_particle_force { .heat } }
extension simulation_particle_move: RowRecord { public static var kind: simulation_particle_force { .move } }
extension simulation_particle_collision: RowRecord { public static var kind: simulation_particle_force { .collision } }
extension simulation_particle_end: RowRecord { public static var kind: simulation_particle_force { .end } }

// --- [READINGS]

extension simulation_particle_reading: FieldRecord {}

extension FieldTypes { static let particles = unsafe Self(count: 1) { unsafe simulation_particle_reading_type() } }

extension Field {
    public static let lived = Self.particle(.lived)

    public static func particle(_ quantity: simulation_particle_quantity, seed: UInt32 = 0) -> Self { Self(simulation_particle_reading(quantity: quantity, seed: seed)) }
}

// --- [BIRTHS]

extension simulation_particle_emission {
    public init(rate: Float = 0, burst: UInt32 = 0, start: Float = 0, length: Float = .infinity, on: Float = 0, off: Float = 0, most: UInt32 = 0) {
        self.init()
        (self.rate, self.burst, self.start, self.length) = (rate, burst, start, length)
        (self.on, self.off, self.most) = (on, off, most)
    }

    private var isPulsed: Bool { on > 0 && off > 0 }

    var isUnderway: Bool { start == 0 && length == .infinity && burst == 0 && most == 0 }

    var end: Double? {
        let given = Double(start) + Double(length)
        let counted = most > 0 && rate > 0 && !isPulsed ? Double(start) + Double(max(0, Int(most) - Int(burst))) / Double(rate) : .infinity
        let end = rate > 0 || isPulsed ? min(given, counted) : Double(start)
        return end.isFinite ? end : nil
    }

    func births(within span: Double) -> Double {
        let pulses = isPulsed ? (span / Double(on + off)).rounded(.up) + 1 : 1
        let given = Double(burst) * pulses + Double(rate) * min(span, Double(length), isPulsed ? Double(on) * pulses : .infinity)
        return most > 0 ? min(given, Double(most)) : given
    }

    func begun(after lead: Double, in context: EffectContext) -> Self {
        var again = self
        switch (context.loop, context.overlap) {
        case (_, _) where isUnderway: ()
        case (let seconds?, let overlap?):
            let first = lead + overlap + Double(start)
            let shortest = 1e-3
            switch (isPulsed, Double(start) < seconds) {
            case (true, true) where start == 0 && length == .infinity:
                let period = Double(on) + Double(off)
                let fitted = seconds / max(1, (seconds / period).rounded())
                (again.on, again.off) = (on * Float(fitted / period), off * Float(fitted / period))
                again.start = Float(first + seconds - fitted * ((overlap + seconds) / fitted).rounded(.down))
            case (true, _): again.start = Float(first + seconds)
            case (false, true):
                let lasting = min(max(min(end ?? .infinity, seconds) - Double(start), shortest), seconds - shortest)
                (again.start, again.length, again.on, again.off, again.most) = (Float(first), .infinity, Float(lasting), Float(seconds - lasting), 0)
            case (false, false): (again.rate, again.burst) = (0, 0)
            }
        case (nil, _), (_, nil): again.start = Float(Double(start) + lead)
        }
        return again
    }
}

extension simulation_particle_birth {
    public init(
        life: ClosedRange<Float>, radius: ClosedRange<Float>, speed: ClosedRange<Float> = 0...0, toward angle: Angle = .degrees(-90), within fan: Angle = .degrees(360), temperature: Float = 293,
        density: Float = 1000
    ) {
        self.init()
        (self.life, life_spread) = Self.median(of: life)
        (self.radius, radius_spread) = Self.median(of: radius)
        (self.speed, speed_spread) = Self.median(of: speed)
        (direction, cone) = (packed_float3(SIMD3(angle.direction, 0)), Float(fan.radians / 2))
        (self.temperature, self.density) = (temperature, density)
    }

    private static func median(of range: ClosedRange<Float>) -> (Float, Float) {
        let least = max(range.lowerBound, range.upperBound / 16)
        return range.upperBound > 0 ? ((least * range.upperBound).squareRoot(), log2(range.upperBound / least) / 4) : (0, 0)
    }

    var longest: Double { life.isFinite ? Double(life) * exp2(2 * Double(life_spread)) : 0 }
}
