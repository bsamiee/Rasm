internal import Containers
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Interface
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import Synchronization
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Ornament: BackgroundEffect, FiniteSurfaceEffect {
    @DefaultedCodable public struct Pattern: Hashable, Sendable {
        public let field: Field

        public init(_ look: field_ornament, _ members: FieldMember<field_ornament>...) { unsafe field = Field(AuthoredRecord(look, members)) }

        private init(_ field: Field) { self.field = field }

        public func setting<Value: BitwiseCopyable>(_ member: KeyPath<field_ornament, Value>, to value: Value) -> Self { unsafe Self(Field(field.record.setting(member, to: value))) }

        public var strap: shading_ornament_strap { unsafe field.record.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: field_ornament.self).strap } }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Pulse: Equatable, Sendable {
        public var origin: SIMD2<Float>
        public var time: Double
        public var strength: Float = 1
    }

    public var pattern: Pattern = unsafe Pattern(.fineStars)
    public var size: EffectLength = 64
    public var origin: UnitPoint = .topLeading
    public var transform: CGAffineTransform = .identity
    public var ground: EffectColor = .black
    public var active: EffectColor = .stated(.cyan)
    public var upper: EffectColor = .stated(.orange.opacity(0.82))
    public var lower: EffectColor = .stated(.teal.opacity(0.7))
    public var behind: Float = 0
    public var kinds: Float = 0
    public var spread: Float = 0
    public var softness: EffectLength = 0
    public var lip: Float = 0.22
    public var lipLight: Float = 0
    public var beadsPerSecond: Double = 0
    public var pulses: [Pulse] = []
    public var pointerStrength: Float = 0
    public var tilesPerSecond: Float = 12
    public var attack: Float = 0
    public var decay: Float = 0.45
    public var resting: Float = 0
    public var facets: Int = 0

    public var drivers: EffectDriver {
        let moves = !pulses.isEmpty || (beadsPerSecond != 0 && pattern.strap.beads > 0)
        return (moves ? EffectDriver.clock : []).union(pointerStrength > 0 ? .hover : [])
    }
    public var authoredColors: [EffectColor] { [ground, active, upper, lower] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let side = max(frame.points(size), 1)
        let extent = frame.bounds.size
        let rows = pattern.rows
        let laid = CGAffineTransform(scaleX: side, y: -side).concatenating(transform).concatenating(CGAffineTransform(translationX: origin.x * extent.width, y: origin.y * extent.height)).inverted()
        let (near, repeats) = unsafe rows.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: shading_ornament_rows.self) }.nearest(SIMD2(laid.tx, laid.ty))
        var strap = pattern.strap
        strap.phase += Float(frame.context.cycle(beadsPerSecond))
        let record = effect_background_ornament(
            strap: strap, frame: packed_float3x2(rows: (SIMD2(Float(laid.a), Float(laid.b)), SIMD2(Float(laid.c), Float(laid.d)), near)), repeats: repeats, behind: behind, kinds: kinds,
            spread: spread, edge: Float(frame.points(softness)), lip: lip, lip_light: lipLight, resting: resting)
        let isPulsing = drivers.contains(.hover) || !pulses.isEmpty
        let lit = isPulsing ? Varying(1, follows: rings(in: frame, sized: Float(side))) : Varying(1)
        return EffectDraw(
            record, members: lit.members(at: \.resting, reach: .element), payload: RecordRows(bytes: rows), colors: authoredColors.map { color in color.displayP3(in: frame.context) },
            refusals: unsafe isPulsing ? field_touches.refusals(of: decay, at: \.decay) : [])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Ornament {
    public static var truchet: Self { unsafe Self(pattern: .init(.truchet), size: 44, upper: .stated(.orange), lower: .stated(.orange), lipLight: 0.15, beadsPerSecond: 0.48) }
    public static var hexPulse: Self {
        unsafe Self(pattern: .init(.hexagon).setting(\.strap.width, to: 0.04), size: 26, active: .stated(.cyan), upper: .black, lower: .black, resting: 0.06, facets: 6)
    }
}

// --- [ROWS]

extension Ornament.Pattern {
    private static let made = Mutex(BoundedCache<Self, Data>(capacity: 64, costLimit: 16 << 20) { _, rows in (cost: rows.count, pinned: false) })

    fileprivate var rows: Data { Self.made.withLock { cache in cache.value(forKey: self) { unsafe field.made(by: field_ornament_made) ?? RecordRows([shading_ornament_rows()]).bytes } } }
}

extension shading_ornament_rows {
    fileprivate func nearest(_ place: SIMD2<Double>) -> (place: SIMD2<Float>, repeats: (Int32, Int32)) {
        let steps = simd_double2x2(SIMD2(along), SIMD2(up))
        let turns = simd_mul(steps.inverse, place).rounded(.down)
        let whole = SIMD2(open & 1 != 0 || !turns.x.isFinite ? 0 : turns.x, open & 2 != 0 || !turns.y.isFinite ? 0 : turns.y)
        return (SIMD2(place - simd_mul(steps, whole)), (Int32(clamping: Int(whole.x)), Int32(clamping: Int(whole.y))))
    }
}

// --- [PULSES]

extension Ornament {
    private var rise: Float { unsafe field_touches.held(attack, at: \.attack) }

    private var pulseDecay: Float {
        let seconds = unsafe field_touches.held(decay, at: \.decay)
        return seconds == 0 ? 0.0001 : seconds
    }

    func live(in frame: EffectFrame) -> [Pulse] {
        let strength = pointerStrength * Float(frame.context.interaction.presence)
        let pointed = frame.context.interaction.normalizedLocation
        let pointer = strength > 0 ? [Pulse(origin: SIMD2(Float(pointed.x), Float(pointed.y)), time: frame.context.time - Double(rise), strength: strength)] : []
        return pointer + pulses.filter { pulse in window(of: pulse, in: frame)?.contains(frame.context.time) == true }
    }

    private func rings(in frame: EffectFrame, sized side: Float) -> Following {
        let extent = SIMD2(Float(frame.bounds.width), Float(frame.bounds.height))
        let touches = live(in: frame).map { pulse in
            let place = pulse.origin * extent
            return field_touch(place: .init(x: place.x, y: place.y, z: 0), began: Float(pulse.time - frame.context.time), ended: .infinity, strength: pulse.strength)
        }
        let spreading = unsafe field_touches(
            touches: .init(), basis: .site, clock: 0, speed: tilesPerSecond * side, wavelength: 0, attack: attack, decay: pulseDecay, fading: 0, glow: 0, facets: UInt32(clamping: facets), reserved: 0)
        let rings = unsafe Field(spreading, .rows(touches, at: \.touches), .field(.value(0), at: \.clock))
        return Following(rings, at: [.init(0, resting), .init(1, 1 + resting)], blend: .linear)
    }

    private func window(of pulse: Pulse, in frame: EffectFrame) -> Range<Double>? {
        let origin = SIMD2(Double(pulse.origin.x), Double(pulse.origin.y))
        let farthest = SIMD2(max(abs(origin.x), abs(1 - origin.x)) * Double(frame.bounds.width), max(abs(origin.y), abs(1 - origin.y)) * Double(frame.bounds.height))
        let tiles = (farthest * farthest).sum().squareRoot() / max(frame.points(size), 1) + 2
        let tail = Double(pulseDecay) * log(max(1, Double(pulse.strength) * 256))
        let end = pulse.time + tiles / Double(max(tilesPerSecond, 0.0001)) + Double(rise) + tail
        return origin.x.isFinite && origin.y.isFinite && pulse.strength.isFinite && pulse.strength > 0 && pulse.time.isFinite && end.isFinite && end > pulse.time ? pulse.time..<end : nil
    }

    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { beadsPerSecond != 0 && pattern.strap.beads > 0 ? nil : pulses.compactMap { pulse in window(of: pulse, in: frame) } }
}
