internal import Algorithms
public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import Foundation
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
public import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct WornFilm: DrawnEffect, FieldFollower {
    @TaggedCodable(tag: "kind") public enum Advance: Equatable, Sendable {
        case every(_ frames: Int32)
        case at(_ frame: Int32)

        fileprivate func index(of index: Int32) -> Int32 {
            switch self {
            case .every(let frames) where frames > 1: index - (index % frames + frames) % frames
            case .every: index
            case .at(let held): held
            }
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Leak: Equatable, Sendable {
        public var light: Light_leak = .cameraBack
        public var tint: EffectColor = .white
        public var advance: Advance = .every(1)
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Marks: Equatable, Sendable {
        public var kinds: [Film_marks] = []
        public var events: [Film_event] = []
        public var points: [Film_point] = []
        public var strength: Float = 1
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Strip: Equatable, Sendable {
        public var film: Film_stage = .init(.vision3_500t)
        public var grain: SIMD3<Float> = SIMD3(repeating: 1)
        public var chroma: Float = 1
        public var wear: Film_damage = .print
        public var marks: Marks = .init()
        public var advance: Advance = .every(1)

        public static let negative = Self()
        public static let print = Self(film: .init(.vision_2383), grain: .zero, marks: [.dust, .lint, .scratches, .chips])
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Gate: Equatable, Sendable {
        public var motion: Film_gate = .projector
        public var marks: Marks = .init()
        public var advance: Advance = .every(1)

        public static let projector = Self()
    }

    public var gauge: Film_gauge = .super35
    public var reel: UInt32 = 0
    public var start: Double = 0
    public var stop: imaging_film_stop? = nil
    public var frame: CGRect? = nil
    public var leaks: [Leak] = []
    public var camera: Strip? = .negative
    public var print: Strip? = .print
    public var gate: Gate? = nil
    public var members: [FieldMember<effect_worn_film>] = []
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WornFilm {
    public var drivers: EffectDriver { gauge.rate != 0 && isVisible ? .clock : [] }
    public var authoredColors: [EffectColor] { leaks.map(\.tint) }

    public var withoutFlashes: Self {
        with { film in
            film.gate?.motion.flicker = 0
            film.members = members.filter { member in member.offset != Self.place(of: \.gate.flicker) }
            film.leaks = leaks.compactMap { leak in leak.light.steady.map { light in Leak(light: light, tint: leak.tint, advance: leak.advance) } }
        }
    }

    public func varying(_ member: KeyPath<effect_worn_film, some FieldNumber>, following: Following) -> Self {
        let reach: field_reach = Self.place(of: member) < Self.gateMembers.lowerBound ? .element : following.reach
        let control = FieldControl(member, following: Following(following.field, lane: following.lane, reach: reach, response: following.response))
        return with { film in film.members.append(.control(control)) }
    }

    private var isVisible: Bool { !leaks.isEmpty || camera != nil || print != nil || gate != nil }

    private static let gateMembers = place(of: \.gate)..<place(of: \.corner)

    private static func place(of member: PartialKeyPath<effect_worn_film>) -> Int { MemoryLayout<effect_worn_film>.offset(of: member) ?? 0 }

    // --- [TIME]

    private var pace: (speed: Double, direction: Double) { (Double(abs(gauge.rate)), gauge.rate < 0 ? -1 : 1) }

    public func index(at time: Double) -> Int32 { gauge.index(at: time - (stop?.stood(at: time) ?? 0) + pace.direction * start) }

    public func time(of index: Int32) -> Double {
        let running = pace.direction * sceneTime(of: index)
        return running + (stop.map { stop in running > Double(stop.start) ? Double(stop.length) : 0 } ?? 0)
    }

    public func sceneTime(at time: Double) -> Double { pace.speed > 0 ? sceneTime(of: index(at: time)) : time - (stop?.stood(at: time) ?? 0) }

    public func sourceTime(at time: Double) -> Double { pace.direction * sceneTime(at: time) }

    private func sceneTime(of index: Int32) -> Double { pace.speed > 0 ? Double(index) / pace.speed - start : 0 }

    // --- [DRAWING]

    public func draws(in frame: EffectFrame) -> [EffectDraw] { isVisible ? [draw(in: frame)] : [] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let time = frame.context.time
        let placed = self.frame ?? CGRect(origin: .zero, size: frame.bounds.size)
        let size = SIMD2(max(Float(placed.width), .leastNormalMagnitude), max(Float(placed.height), .leastNormalMagnitude))
        let shown = Film_frame(
            gauge: gauge.covering(picture: SIMD2(gauge.picture.x, gauge.picture.x * size.y / size.x)), stage: .print, index: index(at: time), reel: reel, pixel: gauge.picture.x / size.x,
            origin: .init(), motion: .init())
        let exposed = leaks.prefix(Int(light_leak_limit_leaks.rawValue))
        let lists = [RecordRows(exposed.map { leak in leak.record(on: shown) }), camera?.marks.rows(at: .strip), print?.marks.rows(at: .strip), gate?.marks.rows(at: .gate)]
        let starts = lists.reductions(0) { start, rows in start + (rows?.bytes.count ?? 0) }
        let still = Film_gate.projector.lying(on: shown)
        let record = effect_worn_film(
            camera: camera?.record(on: shown, stage: .camera, after: starts[1]) ?? .init(), print: print?.record(on: shown, stage: .print, after: starts[2]) ?? .init(), fogged: 1,
            gate: gate.map { gate in gate.record(on: shown, stoppedBy: stop, at: time) } ?? still, corner: SIMD2(Float(-placed.minX), Float(-placed.minY)), gate_rows: UInt32(starts[3]),
            gate_marked: gate?.marks.strength ?? 0, gated: gate == nil ? 0 : 1, leaks: UInt32(exposed.count))
        let reach = effect_worn_film_reach(record.held)
        let moves = members.contains { member in Self.gateMembers.contains(member.offset) }
        let farthest = moves ? frame.bounds.size : CGSize(width: min(CGFloat(reach.x), frame.bounds.width), height: min(CGFloat(reach.y), frame.bounds.height))
        return EffectDraw(
            record, members: members, payload: lists.compactMap(\.self).reduce(RecordRows(), +), colors: exposed.map { leak in leak.tint.displayP3(in: frame.context) },
            reach: gate == nil ? .zero : farthest, spread: .zero, time: sceneTime(at: time))
    }
}

// --- [PARTS]

extension WornFilm.Marks: ExpressibleByArrayLiteral {
    public init(arrayLiteral kinds: Film_marks...) { self.init(kinds: kinds) }

    private var held: ArraySlice<Film_marks> { kinds.prefix(Int(Film_damage_limit.film_damage_limit_populations.rawValue)) }
    private var risen: ArraySlice<Film_event> { events.prefix(Int(Film_damage_limit.film_damage_limit_events.rawValue)) }

    fileprivate func lying(_ marking: Film_marking, on frame: Film_frame) -> Film_marking {
        var counted = marking
        (counted.frame, counted.marks, counted.events) = (frame, UInt32(held.count), UInt32(risen.count))
        return counted
    }

    fileprivate func rows(at place: film_place_code) -> RecordRows {
        let placed = held.map { kind in
            var mark = kind
            mark.place = place
            mark.first_point = min(kind.first_point, UInt32(points.count))
            mark.points = min(kind.points, UInt32(points.count) - mark.first_point)
            return mark
        }
        return RecordRows(placed) + RecordRows(Array(risen)) + RecordRows(points)
    }
}

extension WornFilm.Leak {
    fileprivate func record(on shown: Film_frame) -> Light_leak {
        var lit = light
        lit.frame = shown.showing(advance, on: .camera)
        return lit
    }
}

extension WornFilm.Strip {
    fileprivate func record(on shown: Film_frame, stage: film_stage_code, after bytes: Int) -> effect_film_strip {
        var worn = wear
        (worn.depths, worn.pictured, worn.marking) = (film_dye_depths(film.stock), 1, marks.lying(wear.marking, on: shown.showing(advance, on: stage)))
        return effect_film_strip(wear: worn, crystals: film_crystals(film), grain: .init(grain), chroma: chroma, marked: marks.strength, rows: UInt32(bytes))
    }
}

extension WornFilm.Gate {
    fileprivate func record(on shown: Film_frame, stoppedBy stop: imaging_film_stop?, at time: Double) -> Film_gate {
        var held = stop.map { stop in motion.stopped(by: stop, rate: shown.gauge.rate, at: time) } ?? motion
        held.marking = marks.lying(motion.marking, on: shown.showing(advance, on: shown.stage))
        return held
    }
}

extension Film_gate {
    fileprivate func lying(on shown: Film_frame) -> Self {
        var still = self
        still.marking.frame = shown
        return still
    }
}

extension Film_frame {
    fileprivate func showing(_ advance: WornFilm.Advance, on stage: film_stage_code) -> Self {
        var frame = self
        (frame.index, frame.stage) = (advance.index(of: index), stage)
        return frame
    }
}

// --- [EQUALITY]
