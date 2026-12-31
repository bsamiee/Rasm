internal import Algorithms
internal import Containers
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

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct WornFilm: DrawnEffect, FieldFollower {
    @TaggedCodable(tag: "kind") public enum Advance: Equatable, Sendable {
        case every(_ frames: Int32)
        case at(_ frame: Int32)

        fileprivate func frame(_ shown: imaging_film_frame, on stage: imaging_film_stage_kind) -> imaging_film_frame {
            var frame = shown
            frame.stage = stage
            frame.index =
                switch self {
                case .every(let frames) where frames > 1: Int32(clamping: Int(shown.index) - (Int(shown.index % frames) + Int(frames)) % Int(frames))
                case .every: shown.index
                case .at(let held): held
                }
            return frame
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Leak: Equatable, Sendable {
        public var light: imaging_light_leak = .cameraBack
        public var tint: EffectColor = .white
        public var advance: Advance = .every(1)
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Marks: Equatable, Sendable {
        public var kinds: [imaging_film_marks] = []
        public var events: [imaging_film_event] = []
        public var points: [imaging_film_point] = []
        public var strength: Float = 1
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Strip: Equatable, Sendable {
        public static let negative = Self()
        public static let print = Self(film: .init(.vision_2383), grain: .zero, marks: [.dust, .lint, .scratches, .chips])

        public var film: imaging_film_stage = .init(.vision3_500t)
        public var grain: SIMD3<Float> = SIMD3(repeating: 1)
        public var chroma: Float = 1
        public var wear: imaging_film_damage = .print
        public var marks: Marks = []
        public var advance: Advance = .every(1)
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Gate: Equatable, Sendable {
        public static let projector = Self()

        public var motion: imaging_film_gate = .projector
        public var marks: Marks = []
        public var advance: Advance = .every(1)
    }

    private static let gateMembers = MemoryLayout<effect_worn_film>.place(of: \.gate).map { start in start..<(start + MemoryLayout<imaging_film_gate>.size) }

    public var gauge: imaging_film_gauge = .super35
    public var reel: UInt32 = 0
    public var start: Double = 0
    public var stop: imaging_film_stop? = nil
    public var frame: CGRect? = nil
    public var leaks: [Leak] = []
    public var camera: Strip? = .negative
    public var print: Strip? = .print
    public var gate: Gate? = nil
    public var members: [FieldMember<effect_worn_film>] = []

    public var drivers: EffectDriver { isVisible ? members.lazy.map(\.part).drivers.union(gauge.rate == 0 && stop == nil ? [] : .clock) : [] }
    public var authoredColors: [EffectColor] { leaks.map(\.tint) + members.lazy.map(\.part).authoredColors }

    public var withoutFlashes: Self {
        with { film in
            film.gate?.motion.flicker = 0
            film.members = members.filter { member in member.part.offset != MemoryLayout<effect_worn_film>.place(of: \.gate.flicker) }
            film.leaks = leaks.compactMap { leak in leak.light.steady.map { light in Leak(light: light, tint: leak.tint, advance: leak.advance) } }
        }
    }

    private var isVisible: Bool { !leaks.isEmpty || camera != nil || print != nil || gate != nil }

    private var excess: RenderingError? {
        let crowded = RenderingError.Refusal.count(leaks.count, within: 0...Int(imaging_light_leak_limit.leaks.rawValue), at: "leaks")
        let marked = [("camera", camera?.marks), ("print", print?.marks), ("gate", gate?.marks)].compactMap { name, marks in marks?.excess?.within("\(name).marks") }
        let bytes = [camera?.marks, print?.marks, gate?.marks].compactMap(\.self).reduce(leaks.count * MemoryLayout<imaging_light_leak>.stride) { bytes, marks in
            bytes + marks.kinds.count * MemoryLayout<imaging_film_marks>.stride + marks.events.count * MemoryLayout<imaging_film_event>.stride + marks.points.count
                * MemoryLayout<imaging_film_point>.stride
        }
        return (crowded ?? marked.first ?? .count(bytes, within: 0...Int(UInt32.max), at: "marks", of: "bytes in the film")).map(RenderingError.refused)
    }

    public func varying(_ member: KeyPath<effect_worn_film, some FieldNumber>, following: Following) -> Self {
        let isBefore = MemoryLayout<effect_worn_film>.place(of: member).flatMap { place in Self.gateMembers.map { members in place < members.lowerBound } } ?? false
        let reach: field_reach = isBefore ? .element : following.reach
        return with { film in film.members.append(.varying(member, following: following.with { each in each.reach = reach })) }
    }

    // --- [TIME]

    private var pace: (speed: Double, direction: Double) { (Double(abs(gauge.rate)), gauge.rate < 0 ? -1 : 1) }

    public func index(at time: Double) -> Int32 { gauge.index(at: time - (stop?.stood(at: time) ?? 0) + pace.direction * start) }
    public func sceneTime(at time: Double) -> Double { pace.speed > 0 ? sceneTime(of: index(at: time)) : time - (stop?.stood(at: time) ?? 0) }
    public func sourceTime(at time: Double) -> Double { pace.direction * sceneTime(at: time) }

    public func time(of index: Int32) -> Double {
        let running = pace.direction * sceneTime(of: index)
        return running + (stop.map { stop in running > Double(stop.start) ? Double(stop.length) : 0 } ?? 0)
    }

    private func sceneTime(of index: Int32) -> Double { pace.speed > 0 ? Double(index) / pace.speed - start : 0 }

    // --- [DRAWING]

    public func draws(in frame: EffectFrame) -> [EffectDraw] { isVisible ? [draw(in: frame)] : [] }

    public func draw(in frame: EffectFrame) -> EffectDraw { excess.map { error in EffectDraw.unchanged.refused(by: error) } ?? picture(in: frame) }

    private func picture(in frame: EffectFrame) -> EffectDraw {
        let time = frame.context.time
        let placed = self.frame ?? CGRect(origin: .zero, size: frame.bounds.size)
        let size = SIMD2(max(Float(placed.width), .leastNormalMagnitude), max(Float(placed.height), .leastNormalMagnitude))
        let shown = imaging_film_frame(
            gauge: gauge.covering(picture: SIMD2(gauge.picture.x, gauge.picture.x * size.y / size.x)), stage: .print, index: index(at: time), reel: reel, pixel: gauge.picture.x / size.x,
            origin: .init(), motion: .init())
        let lists = [RecordRows(leaks.map { leak in leak.record(on: shown) }), camera?.marks.rows(at: .strip), print?.marks.rows(at: .strip), gate?.marks.rows(at: .gate)]
        let starts = lists.reductions(0) { start, rows in start + (rows?.bytes.count ?? 0) }
        var still = imaging_film_gate.projector
        still.marking.frame = shown
        let record = effect_worn_film(
            camera: camera?.record(on: shown, stage: .camera, after: starts[1]) ?? .init(), print: print?.record(on: shown, stage: .print, after: starts[2]) ?? .init(), fogged: 1,
            gate: gate.map { gate in gate.record(on: shown, stoppedBy: stop, at: time) } ?? still, corner: SIMD2(Float(-placed.minX), Float(-placed.minY)), gate_rows: UInt32(starts[3]),
            gate_marked: gate?.marks.strength ?? 0, gated: gate == nil ? 0 : 1, leaks: UInt32(leaks.count))
        let reach = effect_worn_film_reach(record.held)
        let splice = shown.spliceShift(misalignment: (camera?.marks.misalignment ?? 0) + (print?.marks.misalignment ?? 0))
        let moves = members.contains { member in Self.gateMembers?.contains(member.part.offset) == true }
        let farthest = moves ? frame.bounds.size : CGSize(width: min(CGFloat(reach.x + abs(splice.x)), frame.bounds.width), height: min(CGFloat(reach.y + abs(splice.y)), frame.bounds.height))
        return EffectDraw(
            record, members: members, payload: lists.compactMap(\.self).reduce(RecordRows(), +), palette: leaks.map { leak in leak.tint.resolved(in: frame.context) }, reach: farthest, spread: .zero,
            time: sceneTime(at: time))
    }
}

extension WornFilm.Leak {
    fileprivate func record(on shown: imaging_film_frame) -> imaging_light_leak {
        var lit = light
        lit.frame = advance.frame(shown, on: .camera)
        return lit
    }
}

extension WornFilm.Marks: ExpressibleByArrayLiteral {
    public init(arrayLiteral kinds: imaging_film_marks...) { self.init(kinds: kinds) }

    fileprivate var misalignment: Float { kinds.reduce(0) { total, mark in total + abs(mark.misalignment) } }

    fileprivate var excess: RenderingError.Refusal? {
        let longest = UInt64(imaging_film_damage_limit.points.rawValue)
        let crowded: RenderingError.Refusal? =
            .count(kinds.count, within: 0...Int(imaging_film_damage_limit.populations.rawValue), at: "kinds")
            ?? .count(events.count, within: 0...Int(imaging_film_damage_limit.events.rawValue), at: "events")
        let astray = kinds.firstIndex { kind in UInt64(kind.points) > longest || UInt64(kind.first_point) + UInt64(kind.points) > UInt64(points.count) }.map { index in
            RenderingError.Refusal(.unfit, at: "kinds[\(index)].points", stating: "A path takes up to \(longest) of the \(points.count) points beside the marks")
        }
        return crowded ?? astray
    }

    fileprivate func lying(_ marking: imaging_film_marking, on frame: imaging_film_frame) -> imaging_film_marking {
        var counted = marking
        (counted.frame, counted.marks, counted.events) = (frame, UInt32(kinds.count), UInt32(events.count))
        return counted
    }

    fileprivate func rows(at place: imaging_film_place) -> RecordRows {
        let placed = kinds.map { kind in
            var mark = kind
            mark.place = place
            return mark
        }
        return RecordRows(placed) + RecordRows(events) + RecordRows(points)
    }
}

extension WornFilm.Strip {
    fileprivate func record(on shown: imaging_film_frame, stage: imaging_film_stage_kind, after bytes: Int) -> effect_film_strip {
        var worn = wear
        (worn.depths, worn.pictured, worn.marking) = (imaging_film_dye_depths(film.stock), 1, marks.lying(wear.marking, on: advance.frame(shown, on: stage)))
        return effect_film_strip(wear: worn, crystals: imaging_film_crystals_of(film), grain: .init(grain), chroma: chroma, marked: marks.strength, rows: UInt32(bytes))
    }
}

extension WornFilm.Gate {
    fileprivate func record(on shown: imaging_film_frame, stoppedBy stop: imaging_film_stop?, at time: Double) -> imaging_film_gate {
        var held = stop.map { stop in motion.stopped(by: stop, rate: shown.gauge.rate, at: time) } ?? motion
        held.marking = marks.lying(motion.marking, on: advance.frame(shown, on: shown.stage))
        return held
    }
}
