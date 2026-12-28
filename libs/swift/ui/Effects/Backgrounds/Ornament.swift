internal import Containers
internal import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
internal import MemberwiseInit
public import ShadingLayout
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct OrnamentDesign: Hashable, Sendable {
    public struct Tile: Hashable, Sendable {
        public let corners: [SIMD2<Float>]
        public let kind: UInt32
        public let skip: UInt32

        public init(_ corners: [SIMD2<Float>], kind: UInt32 = 0, skip: UInt32 = 0) { (self.corners, self.kind, self.skip) = (corners, kind, skip) }
    }

    public struct Join: Hashable, Sendable {
        public let sides: SIMD2<UInt32>
        public let choice: UInt32
        public let bulge: Float
        public let level: Float

        public init(_ from: UInt32, _ to: UInt32, choice: UInt32 = 0, bulge: Float = 0, level: Float = 0) { (sides, self.choice, self.bulge, self.level) = (SIMD2(from, to), choice, bulge, level) }
    }

    public struct Arc: Hashable, Sendable {
        public let from: SIMD2<Float>
        public let to: SIMD2<Float>
        public let bulge: Float
        public let widths: SIMD2<Float>

        public init(_ from: SIMD2<Float>, _ to: SIMD2<Float>, bulge: Float = 0, widths: SIMD2<Float> = .zero) { (self.from, self.to, self.bulge, self.widths) = (from, to, bulge, widths) }
    }

    public var form: shading_ornament_form
    public var tiles: [Tile] = []
    public var joins: [Join] = []
    public var arcs: [Arc] = []
    public var along: SIMD2<Float> = .zero
    public var up: SIMD2<Float> = .zero
    public var turns: UInt32 = 1
    public var mirror: Angle? = nil
    public var glide: SIMD2<Float> = .zero
    public var choosing: shading_ornament_choosing = .tile
    public var second: UInt32 = 0
    public var drawing: [[UInt32]] = []
    public var isSingle: Bool = false
    public var split: Float = 0
}

@MemberwiseInit(.public) public struct Ornament: BackgroundEffect, FiniteSurfaceEffect {
    @MemberwiseInit(.public) public struct Pulse: Equatable, Sendable {
        public var origin: SIMD2<Float>
        public var time: Double
        public var strength: Float = 1
    }

    public var design: OrnamentDesign = .girih()
    public var strap: shading_ornament_strap = .girih
    public var size: EffectLength = 64
    public var origin: UnitPoint = .topLeading
    public var turn: Angle = .zero
    public var ground: Color = .black
    public var active: Color = .cyan
    public var upper: Color = .orange.opacity(0.82)
    public var lower: Color = .teal.opacity(0.7)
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
        let moves = !pulses.isEmpty || (beadsPerSecond != 0 && strap.beads > 0)
        return EffectDriver(moves ? [.clock] : []).union(pointerStrength > 0 ? .hover : [])
    }
    public var authoredColors: Set<Color> { [ground, active, upper, lower] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let side = max(frame.points(size), 1)
        let extent = frame.bounds.size
        let strength = pointerStrength * Float(frame.context.interaction.presence)
        let place = frame.context.interaction.normalizedLocation
        let pointer = strength > 0 ? [Pulse(origin: SIMD2(Float(place.x), Float(place.y)), time: frame.context.time - Double(max(attack, 0)), strength: strength)] : []
        let live = pulses.filter { pulse in window(of: pulse, in: frame)?.contains(frame.context.time) == true }
        let waves = (pointer + live).suffix(Int(effect_background_most_waves)).map { pulse in
            effect_background_wave(
                origin: pulse.origin * SIMD2(Float(extent.width), Float(extent.height)), elapsed: Float(frame.context.time - pulse.time), strength: max(pulse.strength, 0))
        }
        var look = strap
        look.phase = strap.phase + Float(frame.context.cycle(beadsPerSecond))
        let record = effect_background_ornament(
            strap: look, origin: SIMD2(Float(origin.x * extent.width), Float(origin.y * extent.height)), size: Float(side), turn: Float(turn.radians), lip: lip.unit, lip_light: max(lipLight, 0),
            resting: resting.unit, attack: max(attack, 0), decay: decay.positive, speed: (tilesPerSecond * Float(side)).positive, facets: UInt32(min(max(facets, 0), 64)), waves: UInt32(waves.count))
        return EffectDraw(
            BackgroundFunction.ornament, record, payload: Data(elements: waves) + design.rows(for: strap), colors: [ground, active, upper, lower].map(frame.context.resolveRGBA))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DESIGNS]

extension OrnamentDesign {
    public enum Tiling: CaseIterable, Sendable { case square, hexagonal, triangular }

    private static let rise = Float(3).squareRoot() / 2

    private static func tiled(_ tiling: Tiling, as form: shading_ornament_form) -> Self {
        switch tiling {
        case .square: Self(form: form, tiles: [Tile([SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)])], along: SIMD2(1, 0), up: SIMD2(0, 1))
        case .hexagonal:
            Self(
                form: form, tiles: [Tile([SIMD2(1, 0), SIMD2(0.5, rise), SIMD2(-0.5, rise), SIMD2(-1, 0), SIMD2(-0.5, -rise), SIMD2(0.5, -rise)])], along: SIMD2(1.5, rise), up: SIMD2(0, 2 * rise))
        case .triangular:
            Self(
                form: form, tiles: [Tile([SIMD2(0, 0), SIMD2(1, 0), SIMD2(0.5, rise)]), Tile([SIMD2(1, 0), SIMD2(1.5, rise), SIMD2(0.5, rise)], kind: 1)], along: SIMD2(1, 0), up: SIMD2(0.5, rise))
        }
    }

    public static func girih(_ tiling: Tiling = .hexagonal) -> Self { tiled(tiling, as: .contact) }

    public static func cells(_ tiling: Tiling = .hexagonal) -> Self { tiled(tiling, as: .sides) }

    public static let truchet: Self = {
        let ways: [(across: (UInt32, UInt32), upright: (UInt32, UInt32))] = [((3, 1), (0, 2)), ((1, 3), (0, 2)), ((3, 1), (2, 0)), ((1, 3), (2, 0))]
        let quarter = Float(tan(Double.pi / 8))
        let bent = { (from: UInt32, to: UInt32, choice: Int) in Join(from, to, choice: UInt32(choice), bulge: (from + 3) % 4 == to ? quarter : -quarter) }
        let arcs = ways.enumerated().flatMap { choice, way in [bent(way.across.0, way.upright.1, choice), bent(way.upright.0, way.across.1, choice)] }
        let crossings = ways.enumerated().flatMap { choice, way in
            [Join(way.across.0, way.across.1, choice: UInt32(choice + ways.count)), Join(way.upright.0, way.upright.1, choice: UInt32(choice + ways.count))]
        }
        var design = tiled(.square, as: .joins)
        (design.joins, design.choosing, design.second) = (arcs + crossings, .courses, UInt32(ways.count))
        return design
    }()
}

extension shading_ornament_strap {
    public static let girih = Self(
        contact: .pi / 6, width: 0.085, swell: 0, inner: 0, outer: 0, gap: 0.045, weave: 0.8, dip: 0, crown: 2, rim: 0, inlay: 0, cords: 0, beads: 0, phase: 0, contrast: 0, wander: 0, wander_reach: 1,
        raggedness: 0, second: 0, seed: 0)
    public static let truchet = girih.with { strap in (strap.width, strap.gap, strap.weave, strap.beads, strap.contrast, strap.second) = (0.115, 0.03, 1, 3, 0.48, 0.2) }

    public func with(_ edit: (inout Self) -> Void) -> Self {
        var copy = self
        edit(&copy)
        return copy
    }

    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }
}

extension SurfaceEffect where Self == Ornament {
    public static var girih: Self { Self() }
    public static var truchet: Self { Self(design: .truchet, strap: .truchet, size: 44, upper: .orange, lower: .orange, lipLight: 0.15, beadsPerSecond: 0.48) }
    public static var hexPulse: Self { Self(design: .cells(), strap: .girih.with { strap in (strap.width, strap.gap, strap.weave) = (0.04, 0, 0) }, size: 26, active: .cyan, upper: .black, lower: .black, resting: 0.06, facets: 6) }
}

// --- [ROWS]

extension OrnamentDesign {
    private struct Key: Hashable {
        let design: OrnamentDesign
        let strap: Data
    }

    private static let made = Mutex(BoundedCache<Key, Data>(capacity: 64, costLimit: 16 << 20) { _, rows in (cost: rows.count, pinned: false) })

    internal func rows(for strap: shading_ornament_strap) -> Data {
        let still = strap.with { look in (look.phase, look.contrast) = (0, 0) }
        return Self.made.withLock { cache in cache.value(forKey: Key(design: self, strap: Data(elements: [still]))) { built(for: still) } }
    }

    private func built(for strap: shading_ornament_strap) -> Data {
        let corners = tiles.flatMap(\.corners).map { corner in shading_ornament_corner(place: corner) }
        let shapes = tiles.map { tile in shading_ornament_tile(corners: UInt32(tile.corners.count), kind: tile.kind, skip: tile.skip) }
        let bands = joins.map { join in shading_ornament_join(from: join.sides.x, to: join.sides.y, choice: join.choice, bulge: join.bulge, level: join.level) }
        let lines = arcs.map { arc in shading_ornament_arc(from: arc.from, to: arc.to, bulge: arc.bulge, widths: arc.widths) }
        let listed = drawing.flatMap { row in row.map { choice in shading_ornament_choice(choice: choice) } }
        let symmetry = shading_symmetry(turns: max(turns, 1), mirrored: mirror == nil ? 0 : 1, axis: Float(mirror?.radians ?? 0), glide: glide, reversing: 0)
        return corners.withUnsafeBufferPointer { corners in
            shapes.withUnsafeBufferPointer { shapes in
                bands.withUnsafeBufferPointer { bands in
                    lines.withUnsafeBufferPointer { lines in
                        listed.withUnsafeBufferPointer { listed in
                            unsafe Self.rows(
                                of: shading_ornament_design(
                                    corners: .init(first: corners.baseAddress, count: UInt32(corners.count), offset: 0), tiles: .init(first: shapes.baseAddress, count: UInt32(shapes.count), offset: 0),
                                    joins: .init(first: bands.baseAddress, count: UInt32(bands.count), offset: 0), arcs: .init(first: lines.baseAddress, count: UInt32(lines.count), offset: 0),
                                    choices: .init(first: listed.baseAddress, count: UInt32(listed.count), offset: 0), symmetry: symmetry, along: along, up: up, give: .zero, form: form,
                                    choosing: drawing.isEmpty ? choosing : .listed, columns: UInt32(drawing.first?.count ?? 0), second: second, single: isSingle ? 1 : 0, split: split), strap: strap)
                        }
                    }
                }
            }
        }
    }

    private static func rows(of design: shading_ornament_design, strap: shading_ornament_strap) -> Data {
        unsafe withUnsafePointer(to: design) { design in unsafe withUnsafePointer(to: strap) { strap in unsafe Data(ornament: { block in unsafe shading_ornament_build(design, strap, block) }) } }
    }
}

extension Data {
    internal init(ornament make: (UnsafeMutableRawPointer?) -> field_made) {
        let needed = unsafe make(nil)
        var rows = needed.reason == 0 ? Data(count: needed.bytes) : Data(elements: [shading_ornament_rows()])
        _ = needed.reason == 0 ? rows.withUnsafeMutableBytes { bytes in unsafe bytes.baseAddress.map { start in unsafe make(start) } } : nil
        self = rows
    }
}

// --- [PULSES]

extension Ornament {
    private func window(of pulse: Pulse, in frame: EffectFrame) -> Range<Double>? {
        let origin = SIMD2(Double(pulse.origin.x), Double(pulse.origin.y))
        let farthest = SIMD2(max(abs(origin.x), abs(1 - origin.x)) * Double(frame.bounds.width), max(abs(origin.y), abs(1 - origin.y)) * Double(frame.bounds.height))
        let tiles = (farthest * farthest).sum().squareRoot() / max(frame.points(size), 1) + 2
        let tail = Double(decay.positive) * log(max(1, Double(pulse.strength) * 256))
        let end = pulse.time + tiles / Double(tilesPerSecond.positive) + Double(max(0, attack)) + tail
        return origin.x.isFinite && origin.y.isFinite && pulse.strength.isFinite && pulse.strength > 0 && pulse.time.isFinite && end.isFinite && end > pulse.time ? pulse.time..<end : nil
    }

    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { beadsPerSecond != 0 && strap.beads > 0 ? nil : pulses.compactMap { pulse in window(of: pulse, in: frame) } }
}
