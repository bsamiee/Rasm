internal import Color
internal import Darwin
internal import Encoding
internal import Imaging
internal import ParametersLayout
public import Rendering
public import SimulationLayout
public import SwiftUI

// --- [VALUES] --------------------------------------------------------------------------

private let lives: [UInt32: [Int?]] = [
    simulation_particle_shape_source.number: [MemoryLayout<simulation_particle_shape_source>.place(of: \.birth.life), MemoryLayout<simulation_particle_shape_source>.place(of: \.birth.life_spread)],
    simulation_particle_grid_source.number: [MemoryLayout<simulation_particle_grid_source>.place(of: \.birth.life), MemoryLayout<simulation_particle_grid_source>.place(of: \.birth.life_spread)],
    simulation_particle_child_source.number: [MemoryLayout<simulation_particle_child_source>.place(of: \.birth.life), MemoryLayout<simulation_particle_child_source>.place(of: \.birth.life_spread)]
]

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable public struct ParticleLook: Codable, Equatable, Sendable, EffectInput {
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
        record = try fields.record(.record, as: simulation_particle_look.self)
    }

    var drivers: EffectDriver { record.drivers }
    var authoredColors: [EffectColor] { record.authoredColors + (colors?.flatMap(\.self) ?? []) }

    func drawn(in context: EffectContext, as space: PixelColorSpace) -> AuthoredRecord {
        colors.map { ramps in
            let strength = record.stated(as: simulation_particle_look.self).opacity
            let stated: [[EffectColor]] = ramps.isEmpty ? [[]] : ramps
            let paints = stated.map { ramp in
                let drawn: [EffectColor] = ramp.isEmpty ? [.theme(.primary)] : ramp
                let last = Float(max(1, drawn.count - 1))
                let stops = drawn.enumerated().map { index, color in FieldResponse.Knot(Float(index) / last, context.light(color, in: space) * strength) }
                return stops.count == 1 ? Field.value(stops[0].value) : Following(.lived, at: stops, blend: .linear).answered
            }
            let paint = Self.fade(Self.families(of: paints), from: Float(fadeStart))
            let lit = record.adding(FieldMember.varying(\simulation_particle_look.light, following: Following(paint, lane: .each)))
            return covers ? lit.adding(FieldMember.varying(\simulation_particle_look.opacity, following: Following(paint, lane: .w))) : lit.setting(\simulation_particle_look.opacity, to: 0)
        } ?? record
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
    var child: simulation_particle_child_source? { stated(as: simulation_particle_child_source.self) }
    var emission: simulation_particle_emission? { shape?.emission }
    var birth: simulation_particle_birth? { shape?.birth ?? grid?.birth ?? child?.birth }
    var followsLife: Bool { record.members.contains { member in lives[type]?.contains(member.offset) == true } }

    private var shape: simulation_particle_shape_source? { stated(as: simulation_particle_shape_source.self) }
    private var grid: simulation_particle_grid_source? { stated(as: simulation_particle_grid_source.self) }

    func fault(among count: Int) -> RenderingError.Refusal? {
        switch (shape, grid, child) {
        case (let shape?, _, _) where !(shape.emission.rate >= 0 && shape.emission.rate.isFinite):
            .init(Double(shape.emission.rate), outside: 0...Double(Float.greatestFiniteMagnitude), at: "emission.rate", titled: "The rate of births")
        case (_, let grid?, _) where !(grid.width > 0 && grid.width.isFinite): .init(.unfit, at: "width", value: Double(grid.width), stating: "Cells of a grid are wider than 0")
        case (_, _, let child?) where child.parents == 0 || child.parents >> UInt32(count) != 0:
            .init(.unfit, at: "parents", stating: "Children name one or more of the \(count) sources as their parents")
        case (_, _, _): nil
        }
    }

    func births(over bounds: SIMD2<Float>, stepping seconds: Double, in context: EffectContext) -> Double? {
        func cells(across half: Float, by width: Float) -> Double { max(1, (2 * Double(half) / Double(width)).rounded()) }
        let laid = grid == nil ? nil : self.laid(over: bounds).grid
        return shape.map { shape in shape.emission.begun(after: 0, in: context).births(within: shape.birth.longest + seconds) }
            ?? laid.map { grid in cells(across: grid.shape.extent.x, by: grid.width) * cells(across: grid.shape.extent.y, by: grid.width) }
    }

    func laid(over bounds: SIMD2<Float>) -> Self { laid(over: SIMD3(bounds, 2e-3), from: SIMD3(-bounds / 2, -1e-3)) }

    func begun(after lead: Double, in context: EffectContext) -> Self {
        emission.map { emission in setting { record in record.setting(\simulation_particle_shape_source.emission, to: emission.begun(after: lead, in: context)) } } ?? self
    }

    private func stated<Record: RowRecord & BitwiseCopyable>(as kind: Record.Type) -> Record? where Record.Row == Row { type == kind.number ? record.stated(as: kind) : nil }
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

    private var pulse: (period: Double, count: Double)? {
        let streamed = max(0, (Double(rate) * Double(on) - 0.5).rounded(.up))
        return on > 0 && off > 0 ? (Double(on) + Double(off), Double(burst) + streamed) : nil
    }

    private var end: Double {
        let opens = Double(start)
        let last: Double =
            switch (pulse, most) {
            case (nil, _) where rate <= 0: opens
            case (_, 0): .infinity
            case (let pulse?, _): opens + pulse.period * ((Double(most) / max(pulse.count, 1)).rounded(.up) - 1) + (rate > 0 ? Double(on) : 0)
            case (nil, _): opens + max(0, Double(most) - Double(burst)) / Double(rate)
            }
        return min(opens + Double(length), last)
    }

    func window(living life: Double) -> Range<Double>? {
        let (opens, closes) = (Double(start), end)
        return opens.isFinite && closes.isFinite && life.isFinite ? opens..<(life > 0 ? max(opens, closes) + life : opens) : nil
    }

    func births(within span: Double) -> Double {
        let given: Double =
            switch pulse {
            case let pulse? where pulse.count > 0: pulse.count * min((span / pulse.period).rounded(.up) + 1, (Double(length) / pulse.period).rounded(.up))
            case .some: 0
            case nil: Double(burst) + (rate > 0 ? (Double(rate) * min(span, Double(length))).rounded(.up) : 0)
            }
        return most > 0 ? min(given, Double(most)) : given
    }

    func begun(after lead: Double, in context: EffectContext) -> Self {
        var again = self
        switch (context.loop, context.overlap) {
        case (_, _) where start == 0 && length == .infinity && burst == 0 && most == 0: return self
        case (let seconds?, let overlap?):
            let first = lead + overlap + Double(start)
            let shortest = 1e-3
            switch pulse {
            case let pulse? where start == 0 && length == .infinity && seconds > 0:
                let fitted = seconds / max(1, (seconds / pulse.period).rounded())
                (again.on, again.off) = (on * Float(fitted / pulse.period), off * Float(fitted / pulse.period))
                again.start = Float(first + seconds - fitted * ((overlap + seconds) / fitted).rounded(.down))
            case .some: again.start = Float(first + seconds)
            case nil where Double(start) < seconds:
                let lasting = min(max(min(end, seconds) - Double(start), shortest), seconds - shortest)
                (again.start, again.length, again.on, again.off, again.most) = (Float(first), .infinity, Float(lasting), Float(seconds - lasting), 0)
            case nil: (again.rate, again.burst) = (0, 0)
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

    var longest: Double { Double(life) * exp2(2 * Double(life_spread)) }
    var expiry: Double { life_spread == 0 ? Double(life) : (Double(life) * exp2(6 * Double(life_spread))).nextUp }

    private static func median(of range: ClosedRange<Float>) -> (Float, Float) {
        let least = max(range.lowerBound, range.upperBound / 16)
        return range.upperBound > 0 ? ((least * range.upperBound).squareRoot(), log2(range.upperBound / least) / 4) : (0, 0)
    }
}

extension simulation_particle_child_source {
    func births(over life: Double, most: Double) -> Double {
        let times: Double = occasion == .death ? 1 : every > 0 ? min((life / Double(every)).rounded(.up), most) : 0
        return Double(count) * times
    }
}
