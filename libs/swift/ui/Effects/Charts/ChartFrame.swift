internal import AsyncAlgorithms
internal import ChartsLayout
internal import Concurrency
public import CoreGraphics
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ChartAxis: Equatable, Sendable {
    public let origin: Double
    public private(set) var lowest: Double
    public private(set) var highest: Double
    public var scale: shading_value_scale {
        didSet {
            lowest = scale.lowest.bitPattern == oldValue.lowest.bitPattern ? lowest : origin + Double(scale.lowest)
            highest = scale.highest.bitPattern == oldValue.highest.bitPattern ? highest : origin + Double(scale.highest)
        }
    }

    public init(from lowest: Double, to highest: Double, transfer: shading_value_transfer = .linear) {
        (self.lowest, self.highest) = (lowest, highest)
        let span = abs(highest - lowest)
        let step = span.significand == 1 ? span : span.binade * 2
        let isFar = span > 0 && max(abs(lowest), abs(highest)) > 0x1p10 * span
        let base = span == 0 ? lowest : isFar ? (min(lowest, highest) / step).rounded(.down) * step : 0
        let high = Double(Float(base))
        origin = transfer == .linear && high.isFinite ? high + Double(Float(base - high)) : 0
        let (low, end) = (Float(lowest - origin), Float(highest - origin))
        scale = shading_value_scale(from: low, to: lowest != highest && low == end ? .nan : end)
        scale.transfer = transfer
    }

    public init(_ scale: shading_value_scale) { (origin, lowest, highest, self.scale) = (0, Double(scale.lowest), Double(scale.highest), scale) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.lowest.bitPattern == rhs.lowest.bitPattern && lhs.highest.bitPattern == rhs.highest.bitPattern && lhs.origin == rhs.origin && lhs.scale == rhs.scale
    }

    var isProjectable: Bool { origin.isFinite && scale.period.isFinite && scale.strength.isNormal && scale.transfer != .ranked && scale.isProjectable }
    var projection: ComputeEffectSession.Identity { .init(scale.transfer.rawValue, scale.strength, scale.period, scale.lowest > scale.highest, shading_value_scale_axis(scale).z) }

    public func share(of value: Double) -> Double? {
        let share = chart_frame.share(on: scale, of: Float(value - origin))
        return isProjectable && share.isFinite ? Double(share) : nil
    }

    public func widened(by share: Double) -> Self {
        var wide = self
        wide.scale.lowest = scale.value(at: -Float(share))
        wide.scale.highest = scale.value(at: 1 + Float(share))
        wide.scale.middle = shading_value_scale_axis(scale).z == 0.5 ? wide.scale.lowest : scale.middle
        return share == 0 ? self : wide
    }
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

extension ChartFrame {
    var origin: SIMD2<Double> { SIMD2(across.origin, up.origin) }

    public func widened(by margin: CGFloat, around size: CGSize) -> Self {
        margin == 0 ? self : Self(across: across.widened(by: Double(margin / size.width)), up: up.widened(by: Double(margin / size.height)), layout: layout)
    }

    public func place(of values: SIMD2<Double>, in area: CGRect) -> CGPoint {
        let measured = SIMD2<Float>(values - origin)
        let point = record(in: area).place(across: measured.x, up: measured.y)
        return CGPoint(x: Double(point.x), y: Double(point.y))
    }

    public func values(at point: CGPoint, in area: CGRect) -> SIMD2<Double> {
        let frame = record(in: area)
        let shares = frame.shares(right: Float(point.x), down: Float(point.y))
        func value(at share: Float, of axis: ChartAxis, on scale: shading_value_scale) -> Double {
            switch share {
            case _ where !share.isFinite || !axis.isProjectable: .nan
            case 0: axis.lowest
            case 1: axis.highest
            default: axis.lowest == axis.highest ? axis.lowest : axis.origin + Double(scale.value(at: share))
            }
        }
        return SIMD2(value(at: shares.x, of: across, on: frame.across), value(at: shares.y, of: up, on: frame.up))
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

extension ChartFrame {
    public func encode(
        _ layers: [any ChartLayer], into target: any MTLTexture, size: CGSize, in context: EffectContext, session: ComputeEffectSession, load: MTLLoadAction = .clear, graph: inout PassGraph
    ) throws(RenderingError) {
        try requireDrawable(over: size)
        let page = ChartPage(self, size: size, into: target, in: context, session: session)
        let passes = try layers.enumerated().map { index, layer throws(RenderingError) in try layer.passes(on: page.instance(index), graph: &graph) }
        try graph.encode([Pass.render(into: target, load: load, label: "Chart.Ground")] + passes.flatMap(\.self), label: "Chart")
    }

    @concurrent public func hit(
        at place: CGPoint, of layers: [any ChartLayer], size: CGSize, reach: Double = 4, raster: SIMD2<Int>? = nil, in context: EffectContext = .idle, on renderer: Renderer? = nil
    ) async throws(RenderingError) -> ChartHit? {
        try RenderingError.checkCancellation()
        try requireDrawable(over: size)
        try RenderingError.require(place.x.isFinite && place.y.isFinite && reach.isFinite && raster.map { $0.min() > 0 } != false, .parameters)
        let renderer = try renderer.orShared()
        let drawing = EffectFrame(bounds: CGRect(origin: .zero, size: size), context: context, raster: raster)
        let pointer = ChartPointer(
            frame: self, area: drawing.bounds, place: place, reach: max(0, reach), renderer: renderer, context: context, pixelSize: drawing.pixelSize, ring: try renderer.offscreenRing())
        let result = await layers.indices.reversed().async.map { index in
            await Result { () async throws(RenderingError) -> ChartHit? in
                try RenderingError.checkCancellation()
                var hit = try await layers[index].hit(by: pointer)
                hit?.layer = index
                return hit
            }
        }.first { $0 != .success(nil) }
        let hit = try result?.get()
        try RenderingError.checkCancellation()
        return hit
    }
}

extension ChartFrame {
    private func requireDrawable(over size: CGSize) throws(RenderingError) {
        let isSized = [size.width, size.height].allSatisfy { length in length > 0 && length.isFinite }
        try RenderingError.require(isSized && size.width < CGFloat(Int.max) && size.height < CGFloat(Int.max) && across.isProjectable && up.isProjectable, .parameters)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension shading_value_scale {
    var isProjectable: Bool {
        let (low, high) = (coordinate(of: lowest), coordinate(of: highest))
        return (highest - lowest).isFinite && (high - low).isFinite && (lowest == highest || low != high) && middle.isFinite && strength > 0 && strength.isFinite
    }
}
