internal import ChartsLayout
public import CoreGraphics
internal import Foundation
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ChartAxis: Equatable, Sendable {
    @Init(label: "from") public var lowest: Double
    @Init(label: "to") public var highest: Double
    public var transfer: value_transfer = .linear
    public var strength: Float = 1
    public var middle: Double? = nil
}

@MemberwiseInit(.public) public struct ChartFrame: Equatable, Sendable {
    public enum Layout: Equatable, Sendable {
        case rectangular
        case round(inner: Double, outer: Double, start: Angle, sweep: Angle)
    }

    public var across: ChartAxis
    public var up: ChartAxis
    public var layout: Layout = .rectangular
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartAxis {
    var origin: Double {
        let span = abs(highest - lowest)
        let step = exp2(log2(span).rounded(.up))
        let isFar = max(abs(lowest), abs(highest)) > 0x1p10 * span
        return transfer == .linear && span > 0 && isFar ? (min(lowest, highest) / step).rounded(.down) * step : 0
    }

    var scale: value_scale {
        var scale = value_scale(from: Float(lowest - origin), to: Float(highest - origin))
        (scale.transfer, scale.strength, scale.middle) = (transfer, strength, middle.map { middle in Float(middle - origin) } ?? scale.middle)
        return scale
    }
}

extension ChartFrame {
    public func place(of values: SIMD2<Double>, in area: CGRect) -> CGPoint {
        let point = record(in: area).place(across: Float(values.x - across.origin), up: Float(values.y - up.origin))
        return CGPoint(x: Double(point.x), y: Double(point.y))
    }

    public func values(at point: CGPoint, in area: CGRect) -> SIMD2<Double> {
        let values = record(in: area).values(right: Float(point.x), down: Float(point.y))
        return SIMD2(Double(values.x) + across.origin, Double(values.y) + up.origin)
    }

    func record(in area: CGRect) -> chart_frame { stated(in: area).held }

    private func stated(in area: CGRect) -> chart_frame {
        let radius = min(area.width, area.height) / 2
        return switch layout {
        case .rectangular:
            chart_frame(
                across: across.scale, up: up.scale, origin: SIMD2(Float(area.minX), Float(area.maxY)), extent: SIMD2(Float(area.width), -Float(area.height)), start: 0, sweep: 1, layout: .rectangular)
        case .round(let inner, let outer, let start, let sweep):
            chart_frame(
                across: across.scale, up: up.scale, origin: SIMD2(Float(area.midX), Float(area.midY)), extent: SIMD2(Float(inner * radius), Float(outer * radius)), start: Float(start.radians),
                sweep: Float(sweep.radians), layout: .round)
        }
    }
}

extension ChartFrame: Ranged {
    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { stated(in: frame.bounds).refusals }

    public func refusals(of layers: [any ChartLayer], in frame: EffectFrame) -> [RenderingError.Refusal] { refusals(in: frame) + layers.flatMap { layer in layer.refusals(in: frame) } }
}
