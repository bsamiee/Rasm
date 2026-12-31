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

extension RadialGauge: Ranged {
    private static let mostLaps = Double(FrameRing.Configuration.standard.passLimit - 3)

    public func refusals(in place: EffectFrame) -> [RenderingError.Refusal] {
        let isFinite = [value, range.lowerBound, range.upperBound].allSatisfy(\.isFinite)
        let lost: [RenderingError.Refusal] = isFinite ? [] : [.init(.invalid, value: value, stating: "A gauge shows a finite value within finite ends")]
        let crowded: [RenderingError.Refusal] = share <= Self.mostLaps ? [] : [.init(.outside(0...Self.mostLaps), value: share, stating: "The gauge turns more laps than one frame draws")]
        let closed: [RenderingError.Refusal] = min(width, 1 - margin - (ticks?.length ?? 0)) > 0 ? [] : [.init(.invalid, value: width, stating: "The margin and ticks leave the band no room")]
        return lost + crowded + closed + frame.refusals(of: layers, in: place)
    }

    var share: Double {
        let whole = range.upperBound - range.lowerBound
        return whole > 0 ? max(0, (value - range.lowerBound) / whole) : value > range.upperBound ? 1 : 0
    }

    public var frame: ChartFrame {
        ChartFrame(across: ChartAxis(from: 0, to: Double(max(1, ticks?.count ?? 1))), up: ChartAxis(from: 0, to: 1), layout: .round(inner: 0, outer: 1, start: start, sweep: sweep))
    }

    public var layers: [any ChartLayer] {
        let (done, parts) = (min(share, Self.mostLaps), Double(max(1, ticks?.count ?? 1)))
        let rim = 1 - margin - (ticks?.length ?? 0)
        let laps = max(1, Int(done.rounded(.up)))
        let band = min(width, rim / (Double(laps) + Double(laps - 1) / 8))
        let gap = band / 8
        let round = chart_edge(corners: SIMD4(repeating: 0x1p16), gap: .zero, least: .zero)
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

    private func colored(_ lap: Int, of done: Double, over parts: Double) -> ChartChannel {
        let start = -Double(lap) * parts
        return ChartChannel(.number(0), on: ColorScale(Float(start)...Float(start + max(done, 1) * parts), colors: ramp.isEmpty ? [.light(.zero)] : ramp, blend: .linear))
    }
}
