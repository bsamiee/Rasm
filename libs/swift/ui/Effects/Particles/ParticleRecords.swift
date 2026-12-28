public import CoreGraphics
internal import Darwin
internal import Imaging
internal import Interface
public import Rendering
public import ShadingLayout
public import SimulationLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ParticleRecord: NativeRecord {
    associatedtype Kind: RawRepresentable<UInt32>

    static var kind: Kind { get }
}

public struct ParticleRow<Kind: RawRepresentable<UInt32>>: Equatable, Sendable {
    internal let type: UInt32
    internal var record: AuthoredRecord

    public init<Record: ParticleRecord & BitwiseCopyable>(_ record: Record, _ members: FieldMember<Record>...) where Record.Kind == Kind { self.init(record, members) }

    internal init<Record: ParticleRecord & BitwiseCopyable>(_ record: Record, _ members: [FieldMember<Record>]) where Record.Kind == Kind {
        (type, self.record) = (Record.kind.rawValue, AuthoredRecord(record, members))
    }

    internal func stated<Record: ParticleRecord & BitwiseCopyable>(as _: Record.Type) -> Record? {
        unsafe type == Record.kind.rawValue ? record.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) } : nil
    }
}

public protocol ShapedParticleSource: ParticleRecord where Kind == simulation_particle_origin { var shape: simulation_shape { get } }

public struct ParticleSource: Equatable, Sendable {
    public enum Outline: Equatable, CaseIterable, Sendable {
        case box
        case ellipse
        case ring
    }

    internal var row: ParticleRow<simulation_particle_origin>
    private var place: (outline: Outline, region: CGRect)?

    public init<Record: ParticleRecord & BitwiseCopyable>(_ source: Record, _ members: FieldMember<Record>...) where Record.Kind == simulation_particle_origin { row = ParticleRow(source, members) }

    public init<Record: ShapedParticleSource & BitwiseCopyable>(from outline: Outline, in region: CGRect, _ source: Record, _ members: FieldMember<Record>...) {
        self.init(from: outline, in: region, source, members)
    }

    internal init<Record: ShapedParticleSource & BitwiseCopyable>(from outline: Outline, in region: CGRect, _ source: Record, _ members: [FieldMember<Record>]) {
        (row, place) = (ParticleRow(source, members), (outline, region))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.row == rhs.row && lhs.place?.outline == rhs.place?.outline && lhs.place?.region == rhs.place?.region }

    internal var emission: simulation_particle_emission? { row.stated(as: simulation_particle_shape_source.self)?.emission }
    internal var isGrid: Bool { row.type == simulation_particle_origin.grid.rawValue }
    internal var birth: simulation_particle_birth {
        row.stated(as: simulation_particle_shape_source.self)?.birth ?? row.stated(as: simulation_particle_grid_source.self)?.birth ?? row.stated(as: simulation_particle_child_source.self)?.birth
            ?? .init()
    }

    internal func cells(over bounds: SIMD2<Float>) -> Double? {
        var laid = row
        laid.record = placed(over: bounds, after: 0, in: .idle).record
        return laid.stated(as: simulation_particle_grid_source.self).map { grid in
            let extent = grid.shape.extent
            return [extent.x, extent.y].map { half in max(1, Double(2 * half / grid.width).rounded()) }.reduce(1, *)
        }
    }

    internal func placed(over bounds: SIMD2<Float>, after lead: Double, in context: EffectContext) -> (type: UInt32, record: AuthoredRecord) {
        let begun = emission.map { emission in row.record.setting(\simulation_particle_shape_source.emission, to: emission.begun(after: lead, in: context)) }
        let record = begun ?? row.record
        return (row.type, place.map { place in Self.record(record, from: place.outline, in: place.region.standardized, over: bounds) } ?? record)
    }

    private static func record(_ record: AuthoredRecord, from outline: Outline, in region: CGRect, over bounds: SIMD2<Float>) -> AuthoredRecord {
        let thickness: Float = 1e-3
        let ring: Float = 0.02
        let center = (SIMD2(Float(region.midX), Float(region.midY)) - 0.5) * bounds
        let half = pointwiseMax(SIMD2(Float(region.width), Float(region.height)) * bounds / 2, SIMD2(repeating: thickness))
        let placed = record.setting(\simulation_shape.center, to: packed_float3(SIMD3(center, 0))).setting(\simulation_shape.extent, to: packed_float3(SIMD3(half, thickness)))
        func cut(_ operation: metal_distance_field_code, _ last: Float) -> AuthoredRecord {
            let figure = metal_field_instruction_parameters(operation: operation, frame: .identity, first: SIMD4(half, 2, last), second: .zero)
            let shape = Field.shape([field_figure(shape: figure, carried: 0)], at: field_placement(basis: .site, origin: packed_float3(SIMD3(center, 0)), turn: .init()))
            return placed.setting(\simulation_shape.measure, to: .distance).holding(shape, at: \simulation_shape.field)
        }
        return switch outline {
        case .box: placed
        case .ellipse: cut(.ellipse, 0)
        case .ring: cut(.ring, ring)
        }
    }
}

public struct ParticleLook: Equatable, Sendable {
    public var colors: [[EffectColor]]?
    public var covers: Bool
    public var fadeStart: Double

    private let strength: Float
    private let record: AuthoredRecord

    public init(_ look: simulation_particle_look, colors: [[EffectColor]]? = nil, covers: Bool = false, fadeStart: Double = 1, _ members: FieldMember<simulation_particle_look>...) {
        (self.colors, self.covers, self.fadeStart, strength) = (colors, covers, fadeStart, look.opacity)
        record = AuthoredRecord(look, members)
    }

    internal var drivers: EffectDriver { record.drivers }

    internal func drawn(in context: EffectContext, as space: PixelColorSpace) -> AuthoredRecord {
        colors.map { ramps in
            let inks = (ramps.isEmpty ? [[]] : ramps).map { ramp in
                (ramp.isEmpty ? [.theme(\.primaryInk)] : ramp).map { color in
                    let light = context.straight(color, in: space)
                    return light * SIMD4(light.w, light.w, light.w, 1) * strength
                }
            }
            let paint = Self.fade(Self.families(of: inks.map(Self.ramp)), from: Float(fadeStart))
            let lit = record.driven(by: FieldControl(\simulation_particle_look.light, following: Following(paint, lane: .each)))
            return covers ? lit.driven(by: FieldControl(\simulation_particle_look.opacity, following: Following(paint, lane: .w))) : lit.setting(\simulation_particle_look.opacity, to: 0)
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

// --- [KINDS]

extension simulation_particle_shape_source: ShapedParticleSource { public static var kind: simulation_particle_origin { .shape } }
extension simulation_particle_grid_source: ShapedParticleSource { public static var kind: simulation_particle_origin { .grid } }
extension simulation_particle_child_source: ParticleRecord { public static var kind: simulation_particle_origin { .child } }
extension simulation_particle_gravity: ParticleRecord { public static var kind: simulation_particle_force { .gravity } }
extension simulation_particle_air: ParticleRecord { public static var kind: simulation_particle_force { .air } }
extension simulation_particle_turbulence: ParticleRecord { public static var kind: simulation_particle_force { .turbulence } }
extension simulation_particle_attraction: ParticleRecord { public static var kind: simulation_particle_force { .attraction } }
extension simulation_particle_flock: ParticleRecord { public static var kind: simulation_particle_force { .flock } }
extension simulation_particle_limit: ParticleRecord { public static var kind: simulation_particle_force { .limit } }
extension simulation_particle_burning: ParticleRecord { public static var kind: simulation_particle_force { .burning } }
extension simulation_particle_heat: ParticleRecord { public static var kind: simulation_particle_force { .heat } }
extension simulation_particle_move: ParticleRecord { public static var kind: simulation_particle_force { .move } }
extension simulation_particle_collision: ParticleRecord { public static var kind: simulation_particle_force { .collision } }
extension simulation_particle_end: ParticleRecord { public static var kind: simulation_particle_force { .end } }

// --- [READINGS]

extension simulation_particle_reading: FieldRecord {}

extension FieldTypes { internal static let particles = unsafe Self(count: 1) { unsafe simulation_particle_reading_type() } }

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

    internal var isUnderway: Bool { start == 0 && length == .infinity && burst == 0 && most == 0 }

    internal var end: Double? {
        let given = Double(start) + Double(length)
        let counted = most > 0 && rate > 0 && !isPulsed ? Double(start) + Double(max(0, Int(most) - Int(burst))) / Double(rate) : .infinity
        let end = rate > 0 || isPulsed ? min(given, counted) : Double(start)
        return end.isFinite ? end : nil
    }

    internal func births(within span: Double) -> Double {
        let pulses = isPulsed ? (span / Double(on + off)).rounded(.up) + 1 : 1
        let given = Double(burst) * pulses + Double(rate) * min(span, Double(length), isPulsed ? Double(on) * pulses : .infinity)
        return most > 0 ? min(given, Double(most)) : given
    }

    internal func begun(after lead: Double, in context: EffectContext) -> Self {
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

    internal var longest: Double { life.isFinite ? Double(life) * exp2(2 * Double(life_spread)) : 0 }
}
