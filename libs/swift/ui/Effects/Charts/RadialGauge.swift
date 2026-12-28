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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RadialGauge: Ranged {
    public func refusals(in place: EffectFrame) -> [RenderingError.Refusal] { frame.refusals(of: layers, in: place) }

    var share: Double {
        let whole = range.upperBound - range.lowerBound
        return whole > 0 ? max(0, (value - range.lowerBound) / whole) : value > range.upperBound ? 1 : 0
    }

    public var frame: ChartFrame {
        ChartFrame(across: ChartAxis(from: 0, to: Double(max(1, ticks?.count ?? 1))), up: ChartAxis(from: 0, to: 1), layout: .round(inner: 0, outer: 1, start: start, sweep: sweep))
    }

    public var layers: [any ChartLayer] {
        let (done, parts) = (share, Double(max(1, ticks?.count ?? 1)))
        let rim = 1 - margin - (ticks?.length ?? 0)
        let laps = max(1, Int(done.rounded(.up)))
        let (band, gap) = (min(width, rim / Double(laps)), min(width, rim / Double(laps)) / 8)
        let round = chart_edge(corners: SIMD4(repeating: 0x1p16), gap: .zero, least: .zero)
        func ring(_ lap: Int, to share: Double, _ color: ChartChannel, follow: chart_follow = .row) -> BarLayer {
            let outer = rim - Double(lap) * (band + gap)
            let rows = BarLayer.Rows(across: (low: .number(0), high: .number(share * parts)), up: (low: .number(outer - band), high: .number(outer)), color: color)
            return BarLayer(rows, follow: follow, edge: share < 1 ? round : chart_edge())
        }
        let drawn = (0..<(done > 0 ? laps : 0)).map { lap in
            var bar = ring(lap, to: min(max(done - Double(lap), 0), 1), colored(lap, of: done, over: parts), follow: .across)
            bar.glow = glow.map { glow in chart_glow(radius: glow.radius, strength: glow.strength, falloff: glow.falloff) } ?? chart_glow()
            return bar
        }
        let marks = ticks.map { ticks in
            let half = ticks.width * parts / 2
            return BarLayer(
                BarLayer.Rows(
                    across: (low: ChartColumn.rows.shifted(by: -half), high: ChartColumn.rows.shifted(by: half)), up: (low: .number(rim), high: .number(rim + ticks.length)), color: .color(ticks.color),
                    count: ticks.count))
        }
        let bars: [BarLayer] = [ring(0, to: 1, .color(track))] + [marks].compactMap(\.self) + drawn
        return bars
    }

    private func colored(_ lap: Int, of done: Double, over parts: Double) -> ChartChannel {
        let whole = max(done, 1)
        let last = Float(max(ramp.count - 1, 1))
        let stops = (ramp.isEmpty ? [.light(.zero)] : ramp).enumerated().map { index, color in ColorScale.Stop(share: Float(index) / last, color: color) }
        return ChartChannel(.number(0), scale: value_scale(from: Float(-Double(lap) * parts), to: Float((whole - Double(lap)) * parts)), stops: stops)
    }
}
