internal import ChartsLayout
public import CoreGraphics
internal import Foundation
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ChartAxis: Equatable, Sendable {
    public let origin: Double
    public var scale: shading_value_scale

    public init(from lowest: Double, to highest: Double, transfer: shading_value_transfer = .linear) {
        let span = abs(highest - lowest)
        let step = exp2(log2(span).rounded(.up))
        let isFar = max(abs(lowest), abs(highest)) > 0x1p10 * span
        origin = transfer == .linear && span > 0 && isFar ? (min(lowest, highest) / step).rounded(.down) * step : 0
        scale = shading_value_scale(from: Float(lowest - origin), to: Float(highest - origin))
        scale.transfer = transfer
    }

    public init(_ scale: shading_value_scale) { (origin, self.scale) = (0, scale) }

    public var lowest: Double { origin + Double(scale.lowest) }
    public var highest: Double { origin + Double(scale.highest) }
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

extension ChartFrame {
    var origin: SIMD2<Double> { SIMD2(across.origin, up.origin) }

    public func place(of values: SIMD2<Double>, in area: CGRect) -> CGPoint {
        let measured = SIMD2<Float>(values - origin)
        let point = record(in: area).place(across: measured.x, up: measured.y)
        return CGPoint(x: Double(point.x), y: Double(point.y))
    }

    public func values(at point: CGPoint, in area: CGRect) -> SIMD2<Double> {
        let values = record(in: area).values(right: Float(point.x), down: Float(point.y))
        return SIMD2(Double(values.x), Double(values.y)) + origin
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
