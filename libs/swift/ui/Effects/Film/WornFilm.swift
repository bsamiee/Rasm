public import CoreGraphics
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum FilmFunction: String, EffectFunction {
    case leak = "effect_light_leak"
    case grain = "effect_picture_grain"
    case damage = "effect_film_damage"
    case gate = "effect_film_gate"

    var name: String { "\(rawValue)_view" }
    var textureName: String? { rawValue }
    var usage: Shader.UsageType { self == .gate ? .layerEffect : .colorEffect }
    var moves: Bool { self == .gate }
}

@MemberwiseInit(.public) public struct WornFilm: SurfaceEffect, ComputeEffect {
    public struct Window: Equatable, Sendable {
        public let extent: SIMD2<Int>
        public let origin: SIMD2<Int>

        public init(extent: SIMD2<Int>, origin: SIMD2<Int> = .zero) throws(RenderingError) {
            try RenderingError.require((0..<2).allSatisfy { extent[$0] > 0 && origin[$0] >= 0 && origin[$0] < extent[$0] }, .region)
            self.extent = extent
            self.origin = origin
        }
    }

    @MemberwiseInit(.public) public struct Leak: Equatable, Sendable {
        public var light: Light_leak = .cameraBack
        public var tint: Color = .white

        public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.light, rhs.light) && lhs.tint == rhs.tint }
    }

    @MemberwiseInit(.public) public struct Grain: Equatable, Sendable {
        public var stock: film_stock_code = .vision3Tungsten500
        public var amount: SIMD3<Float> = SIMD3(repeating: 1.3)
        public var chroma: Float = 1
    }

    public var gauge: Film_gauge = .super35
    public var stage: film_stage_code = .print
    public var reel: UInt32 = 0
    public var window: Window? = nil
    public var leaks: [Leak] = []
    public var grain: Grain? = Grain()
    public var damage: Film_damage? = .print
    public var gate: Film_gate? = nil
    public var marks: [Film_marks] = [.dust, .lint, .scratches, .chips]
    public var events: [Film_event] = []
    public var points: [Film_point] = []
}

private struct FilmStep: DrawnEffect {
    let film: WornFilm
    let function: FilmFunction
    let leak: WornFilm.Leak?

    var authoredColors: Set<Color> { .stated(leak?.tint) }

    func draw(in frame: EffectFrame) -> EffectDraw {
        let shown = film.shown(in: frame)
        switch function {
        case .leak:
            let leak = leak ?? WornFilm.Leak()
            var record = leak.light
            record.frame = shown
            return EffectDraw(function, record, colors: [frame.context.resolveRGBA(leak.tint)])
        case .grain:
            let grain = film.grain ?? WornFilm.Grain()
            let record = Picture_grain(scan: .init(), grain: Film_grain(frame: shown, amount: .init(simd_max(grain.amount, .zero))), stock: grain.stock.drawable, chroma: min(max(grain.chroma, 0), 1))
            return EffectDraw(function, record)
        case .damage:
            var record = film.damage ?? .print
            (record.marking, record.stock) = (film.marking(record.marking, on: shown), record.stock.drawable)
            return EffectDraw(function, record, payload: film.rows)
        case .gate:
            var record = film.gate ?? .scanner
            record.marking = film.marking(record.marking, on: shown)
            return EffectDraw(function, record, payload: film.rows, reach: frame.bounds.size, spread: .zero)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == WornFilm { public static var wornFilm: Self { Self() } }

extension film_stock_code { fileprivate var drawable: Self { self == .measured ? .none : self } }

extension WornFilm {
    private var steps: [FilmStep] {
        let exposed = leaks.map { leak in FilmStep(film: self, function: .leak, leak: leak) }
        let kept: [FilmFunction?] = [grain.map { _ in .grain }, damage.map { _ in .damage }, gate.map { _ in .gate }]
        return exposed + kept.compactMap(\.self).map { function in FilmStep(film: self, function: function, leak: nil) }
    }

    public var drivers: EffectDriver { gauge.rate != 0 && !steps.isEmpty ? .clock : [] }
    public var authoredColors: Set<Color> { Set(leaks.lazy.map(\.tint)) }

    public var withoutFlashes: Self {
        with { film in
            film.gate?.flicker = 0
            film.leaks = leaks.filter { leak in leak.light.place == .gate }.map { leak in
                var steady = leak
                steady.light.flicker = 0
                return steady
            }
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        identical(lhs.gauge, rhs.gauge) && (lhs.stage, lhs.reel, lhs.window, lhs.grain) == (rhs.stage, rhs.reel, rhs.window, rhs.grain) && lhs.leaks == rhs.leaks && lhs.rows == rhs.rows
            && (lhs.marks.count, lhs.events.count) == (rhs.marks.count, rhs.events.count) && Data(elements: [lhs.damage].compactMap(\.self)) == Data(elements: [rhs.damage].compactMap(\.self))
            && Data(elements: [lhs.gate].compactMap(\.self)) == Data(elements: [rhs.gate].compactMap(\.self))
    }

    fileprivate func shown(in frame: EffectFrame) -> Film_frame {
        let pixels = SIMD2(Double(frame.bounds.width), Double(frame.bounds.height)) / Double(frame.context.pixelLength)
        let whole = window?.extent ?? SIMD2(Int(pixels.x.rounded()), Int(pixels.y.rounded()))
        var shown = gauge.frame(width: UInt32(max(1, whole.x)), height: UInt32(max(1, whole.y)), at: frame.context.time)
        (shown.stage, shown.reel) = (stage, reel)
        shown.origin = window.map { window in metal_grid_origin(x: UInt32(window.origin.x), y: UInt32(window.origin.y)) } ?? shown.origin
        return shown
    }

    // --- [MARKS]

    private var kinds: ArraySlice<Film_marks> { marks.prefix(Int(Film_damage_limit.film_damage_limit_populations.rawValue)) }
    private var bursts: ArraySlice<Film_event> { events.prefix(Int(Film_damage_limit.film_damage_limit_events.rawValue)) }

    fileprivate var rows: Data { Data(elements: Array(kinds)) + Data(elements: Array(bursts)) + Data(elements: points) }

    fileprivate func marking(_ stated: Film_marking, on shown: Film_frame) -> Film_marking {
        var marking = stated
        (marking.frame, marking.marks, marking.events) = (shown, UInt32(kinds.count), UInt32(bursts.count))
        return marking
    }

    // --- [DRAWING]

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { steps.flatMap { step in step.passes(context: context, budget: budget) } }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try ImageEffectChain(steps).encode(textures, in: frame, into: &graph) }
}
