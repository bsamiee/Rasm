internal import ChartsLayout
internal import MemberwiseInit
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RadialGauge: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Ticks: Equatable, Sendable {
        public var count: Int
        public var length: Double
        public var width: Double = 0.01
        public var color: EffectColor
    }

    @MemberwiseInit(.public) public struct Glow: Equatable, Sendable {
        public var radius: Float
        public var strength: Float
        public var falloff: Float = 3
    }

    @Init(label: "_") public var value: Double
    public var range: ClosedRange<Double> = 0...1
    public var width: Double
    public var ramp: [EffectColor]
    public var start: Angle = .degrees(-90)
    public var sweep: Angle = .degrees(360)
    public var track: EffectColor = .light(.zero)
    public var ticks: Ticks? = nil
    public var glow: Glow? = nil
    public var margin: Double = 0
    public var lapSpacing: Double = 0.125
    public var cornerRadius: Float? = nil
    public var passLimit: Int = FrameRing.Configuration.standard.passLimit
}

extension RadialGauge: Ranged {
    private var mostLaps: Double { Double(max(0, passLimit) - (ticks == nil ? 2 : 3)) }
    private var rim: Double { 1 - margin - (ticks?.length ?? 0) }
    private var hasRoom: Bool { width.isFinite && width > 0 && margin >= 0 && rim > 0 && lapSpacing >= 0 && lapSpacing.isFinite }
    private var hasTicks: Bool { ticks.map { ticks in ticks.count > 0 && UInt32(exactly: ticks.count) != nil && ticks.width.isFinite && ticks.width > 0 && ticks.length >= 0 } ?? true }

    public var frame: ChartFrame {
        ChartFrame(across: ChartAxis(from: 0, to: Double(max(1, ticks?.count ?? 1))), up: ChartAxis(from: 0, to: 1), layout: .round(inner: 0, outer: 1, start: start, sweep: sweep))
    }

    public var layers: [any ChartLayer] { hasRoom && hasTicks && share.isFinite && share <= mostLaps && share < Double(Int.max) ? rings : [] }

    private var rings: [any ChartLayer] {
        let (done, parts) = (share, Double(ticks?.count ?? 1))
        let laps = max(1, Int(done.rounded(.up)))
        let band = min(width, rim / (Double(laps) + Double(laps - 1) * lapSpacing))
        let gap = band * lapSpacing
        let round = chart_edge(corners: SIMD4(repeating: cornerRadius ?? 0x1p16), gap: .zero, least: .zero)
        func ring(_ lap: Int, to share: Double, _ color: ChartChannel, follow: chart_follow = .row) -> BarLayer {
            let outer = rim - Double(lap) * (band + gap)
            let rows = ChartRows(across: .number(0), up: .number(outer - band), acrossEnd: .number(share * parts), upEnd: .number(outer), color: color)
            return BarLayer(rows, follow: follow, edge: share < 1 ? round : chart_edge(), reach: 0)
        }
        let drawn = (0..<(done > 0 ? laps : 0)).map { lap in
            var bar = ring(lap, to: min(max(done - Double(lap), 0), 1), colored(lap, of: done, over: parts), follow: .across)
            bar.glow = glow.map { glow in chart_glow(radius: glow.radius, strength: glow.strength, falloff: glow.falloff) } ?? chart_glow()
            return bar
        }
        let marks = ticks.map { ticks in
            let half = ticks.width * parts / 2
            return BarLayer(
                ChartRows(
                    across: .rows.shifted(by: -half), up: .number(rim), acrossEnd: ChartColumn.rows.shifted(by: half), upEnd: .number(rim + ticks.length), color: .color(ticks.color),
                    count: ticks.count), reach: 0)
        }
        let bars: [BarLayer] = [ring(0, to: 1, .color(track))] + [marks].compactMap(\.self) + drawn
        return bars
    }

    var share: Double {
        let whole = range.upperBound - range.lowerBound
        return whole > 0 ? max(0, (value - range.lowerBound) / whole) : value > range.upperBound ? 1 : 0
    }

    public func refusals(in place: EffectFrame) -> [RenderingError.Refusal] {
        let isFinite = [value, range.lowerBound, range.upperBound].allSatisfy(\.isFinite)
        let lost: [RenderingError.Refusal] = isFinite ? [] : [.init(.invalid, value: value, stating: "A gauge shows a finite value within finite ends")]
        let crowded: [RenderingError.Refusal] = share <= mostLaps ? [] : [.init(.outside(0...max(0, mostLaps)), value: share, stating: "The gauge turns more laps than one frame draws")]
        let closed: [RenderingError.Refusal] = hasRoom && hasTicks ? [] : [.init(.invalid, value: width, stating: "The margin and ticks leave the band no room")]
        return lost + crowded + closed + frame.refusals(of: layers, in: place)
    }

    private func colored(_ lap: Int, of done: Double, over parts: Double) -> ChartChannel {
        let start = -Double(lap) * parts
        return ChartChannel(.number(0), on: ColorScale(Float(start)...Float(start + max(done, 1) * parts), colors: ramp.isEmpty ? [.light(.zero)] : ramp, blend: .linear))
    }
}
