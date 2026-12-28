internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum FilmFunction: String, EffectFunction {
    case worn = "effect_worn_film"

    var name: String { "\(rawValue)_view" }
    var textureName: String? { rawValue }
    var usage: Shader.UsageType { .layerEffect }
}

@MemberwiseInit(.public) public struct WornFilm: DrawnEffect {
    public enum Advance: Equatable, Sendable {
        case every(Int32)
        case at(Int32)

        fileprivate func index(of index: Int32) -> Int32 {
            switch self {
            case .every(let frames) where frames > 1: index - (index % frames + frames) % frames
            case .every: index
            case .at(let held): held
            }
        }
    }

    @MemberwiseInit(.public) public struct Leak: Equatable, Sendable {
        public var light: Light_leak = .cameraBack
        public var tint: Color = .white
        public var advance: Advance = .every(1)
    }

    @MemberwiseInit(.public) public struct Marks: Equatable, Sendable {
        public var kinds: [Film_marks] = []
        public var events: [Film_event] = []
        public var points: [Film_point] = []
        public var strength: Float = 1
    }

    @MemberwiseInit(.public) public struct Strip: Equatable, Sendable {
        public var stock: film_stock_code = .vision3Tungsten500
        public var grain: SIMD3<Float> = SIMD3(repeating: 1)
        public var chroma: Float = 1
        public var wear: Film_damage = .print
        public var marks: Marks = .init()
        public var advance: Advance = .every(1)

        public static let negative = Self()
        public static let print = Self(stock: .vision_2383, grain: .zero, marks: [.dust, .lint, .scratches, .chips])
    }

    @MemberwiseInit(.public) public struct Gate: Equatable, Sendable {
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == WornFilm { public static var wornFilm: Self { Self() } }

extension WornFilm {
    public var drivers: EffectDriver { gauge.rate != 0 && isVisible ? .clock : [] }
    public var authoredColors: Set<Color> { Set(leaks.lazy.map(\.tint)) }

    public var withoutFlashes: Self {
        with { film in
            film.gate?.motion.flicker = 0
            film.leaks = leaks.filter { leak in leak.light.place == .gate }.map { leak in
                var steady = leak
                steady.light.flicker = 0
                return steady
            }
        }
    }

    private var isVisible: Bool { !leaks.isEmpty || camera != nil || print != nil || gate != nil }

    // --- [TIME]

    private var pace: (speed: Double, direction: Double) { (Double(abs(gauge.rate)), gauge.rate < 0 ? -1 : 1) }

    public func index(at time: Double) -> Int32 { gauge.index(at: time - (stop?.stood(at: time) ?? 0) + pace.direction * start) }

    public func time(of index: Int32) -> Double {
        let running = pace.direction * sceneTime(of: index)
        return running + (stop.map { stop in running > Double(stop.start) ? Double(stop.length) : 0 } ?? 0)
    }

    public func sceneTime(at time: Double) -> Double { sceneTime(of: index(at: time)) }

    private func sceneTime(of index: Int32) -> Double { pace.speed > 0 ? Double(index) / pace.speed - start : 0 }

    // --- [DRAWING]

    public func draws(in frame: EffectFrame) -> [EffectDraw] { isVisible ? [draw(in: frame)] : [] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let time = frame.context.time
        let placed = self.frame ?? CGRect(origin: .zero, size: frame.bounds.size)
        let size = SIMD2(max(Float(placed.width), .leastNormalMagnitude), max(Float(placed.height), .leastNormalMagnitude))
        let shown = Film_frame(
            gauge: gauge.covering(picture: SIMD2(gauge.picture.x, gauge.picture.x * size.y / size.x)), stage: .print, index: index(at: time), reel: reel, pixel: gauge.picture.x / size.x, origin: .init())
        let exposed = leaks.prefix(Int(Light_leak_limit.light_leak_limit_leaks.rawValue))
        let lists = [
            Data(elements: exposed.map { leak in leak.record(on: shown) }), camera?.marks.rows(at: .strip) ?? Data(), print?.marks.rows(at: .strip) ?? Data(), gate?.marks.rows(at: .gate) ?? Data()
        ]
        let starts = lists.reductions(0) { start, rows in start + rows.count }
        let still = Film_gate.projector.lying(on: shown)
        let record = effect_worn_film(
            camera: camera?.record(on: shown, stage: .camera, after: starts[1]) ?? .init(), print: print?.record(on: shown, stage: .print, after: starts[2]) ?? .init(),
            gate: gate.map { gate in gate.record(on: shown, stoppedBy: stop, at: time) } ?? still, corner: SIMD2(Float(-placed.minX), Float(-placed.minY)), gate_rows: UInt32(starts[3]),
            gated: gate == nil ? 0 : 1, leaks: UInt32(exposed.count))
        let reach = effect_worn_film_reach(record)
        let farthest = CGSize(width: min(CGFloat(reach.x), frame.bounds.width), height: min(CGFloat(reach.y), frame.bounds.height))
        return EffectDraw(
            FilmFunction.worn, record, payload: lists.reduce(Data(), +), colors: exposed.map { leak in frame.context.resolveRGBA(leak.tint) }, reach: farthest, spread: .zero)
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

    fileprivate func rows(at place: film_place_code) -> Data {
        let placed = held.map { kind in
            var mark = kind
            mark.place = place
            mark.first_point = min(kind.first_point, UInt32(points.count))
            mark.points = min(kind.points, UInt32(points.count) - mark.first_point)
            return mark
        }
        return Data(elements: placed) + Data(elements: Array(risen)) + Data(elements: points)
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
        (worn.stock, worn.marking) = (stock == .measured ? .none : stock, marks.lying(wear.marking, on: shown.showing(advance, on: stage)))
        return effect_film_strip(wear: worn, grain: .init(simd_max(grain, .zero)), chroma: min(max(chroma, 0), 1), marked: min(max(marks.strength, 0), 1), rows: UInt32(bytes))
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

extension Film_damage: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension Film_event: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension Film_gate: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension Film_gauge: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension Film_marks: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension Film_point: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension Light_leak: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension imaging_film_stop: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }
