public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import Foundation
internal import MemberwiseInit
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct FrontMark: DrawnEffect {
    @TaggedCodable(tag: "kind") public enum Course: Equatable, Sendable {
        case point(_ center: LayerPosition)
        case line(_ angle: Angle)
        case turn(from: Angle = .degrees(-90), about: UnitPoint = .center)
        case wipe(_ wipe: effect_transition_wipe, seed: UInt32 = 0)
    }

    public enum Pace: String, Codable, Equatable, Sendable {
        case area
        case distance
    }

    public var progress: CGFloat
    public var course: Course
    public var pace: Pace = .area
    public var outline: LayerOutline = .bounds
    public var fill: EffectColor = .clear
    public var crest: EffectColor = .white
    public var width: EffectLength = 1.5
    public var feather: CGFloat = 0
    public var glow: EffectLength = 0
    public var glowShare: CGFloat = 0
    public var picture: FieldPicture? = nil
    public var base: CGFloat = 1
    public var tint: EffectColor = .clear
    public var trail: EffectLength = 0
    public var grid: EffectLength = 0
    public var gridOpacity: CGFloat = 0
    public var fade: CGFloat = 0

    public var drivers: EffectDriver {
        let center: EffectDriver =
            switch course {
            case .point(let position): position.drivers
            case .line, .turn, .wipe: []
            }
        return [outline.drivers, center, picture?.drivers ?? []]
    }
    public var authoredColors: [EffectColor] { [fill, crest, tint] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let share = min(max(Double(progress), 0), 1)
        return share > 0 && (share < 1 || fill != .clear) ? marked(share, in: frame) : .unchanged
    }

    private func marked(_ share: Double, in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let edge = outline.edge(in: frame)
        let path = WipePath(course, in: frame)
        let width = frame.points(width) / 2
        let margin = path.length > 0 ? effect_front.held(width, at: \.width) / path.length : 0
        let reached =
            switch (pace, path.isPlain) {
            case _ where share >= 1: 2.0
            case (.area, true): Capacity(of: edge.silhouette(over: frame.bounds.size)).reached(holding: share, by: path.arrival)
            case (.area, false), (.distance, _): share * (1 + 2 * margin) - margin
            }
        let leaving = min(max((1 - share) / max(Double(fade), .leastNormalMagnitude), 0), 1)
        var record = effect_front()
        (record.wipe, record.seed, record.progress) = (path.wipe, path.seed, Float(reached))
        (record.fill, record.crest, record.tint) = (fill.sRGB(in: context), crest.sRGB(in: context), tint.sRGB(in: context))
        (record.width, record.feather, record.base) = (Float(width), Float(feather), Float(base))
        record.glow = SIMD2(Float(frame.points(glow)), Float(glowShare))
        (record.wake, record.grid, record.guides) = (Float(frame.points(trail)), Float(frame.points(grid)), Float(gridOpacity))
        record.opacity = fade > 0 ? Float(leaving * leaving * (3 - 2 * leaving)) : 1
        record.pictured = picture == nil ? 0 : 1
        record.shape = edge.shape
        let shown = [edge.picture, picture].shared
        return EffectDraw(record, payload: edge.rows(), picture: shown.picture, refusal: shown.refusal)
    }
}

private struct WipePath {
    let wipe: effect_transition_wipe
    let seed: UInt32
    let origin: SIMD2<Double>
    let range: ClosedRange<Double>
    let isPlain: Bool

    var length: Double { wipe.winding != 0 || !isPlain ? 0 : range.upperBound - range.lowerBound }
}

extension WipePath {
    init(_ course: FrontMark.Course, in frame: EffectFrame) {
        let size = frame.bounds.size
        let extent = SIMD2(Double(size.width), Double(size.height))
        var wipe = effect_transition_wipe()
        func placed(_ center: UnitPoint) -> SIMD2<Double> {
            wipe.center = SIMD2(Float(center.x), Float(center.y))
            return SIMD2(Double(center.x), Double(center.y)) * extent
        }
        let square: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(0, 1), SIMD2(1, 1)]
        let corners = square.map { corner in corner * extent }
        switch course {
        case .point(let position):
            let point = position.point(in: size, following: frame.context.interaction)
            let origin = placed(UnitPoint(x: point.x / max(size.width, 1), y: point.y / max(size.height, 1)))
            let farthest = corners.map { corner in (corner - origin).length }.max() ?? 0
            self.init(wipe: wipe, seed: 0, origin: origin, range: 0...farthest, isPlain: true)
        case .line(let angle):
            let origin = placed(.center)
            (wipe.corners, wipe.angle) = (1, Float(angle.radians))
            let along = corners.map { corner in ((corner - origin) * SIMD2(cos(angle.radians), sin(angle.radians))).sum() }
            self.init(wipe: wipe, seed: 0, origin: origin, range: (along.min() ?? 0)...(along.max() ?? 0), isPlain: true)
        case .turn(let angle, let center):
            let origin = placed(center)
            (wipe.winding, wipe.angle) = (1, Float(angle.radians))
            self.init(wipe: wipe, seed: 0, origin: origin, range: 0...1, isPlain: true)
        case .wipe(let stated, let seed): self.init(wipe: stated, seed: seed, origin: .zero, range: 0...1, isPlain: false)
        }
    }

    func arrival(at point: SIMD2<Double>) -> Double {
        let from = point - origin
        let angle = Double(wipe.angle)
        let turned = (atan2(from.y, from.x) - angle) / (2 * .pi)
        let along = wipe.corners == 1 ? (from * SIMD2(cos(angle), sin(angle))).sum() : from.length
        return wipe.winding != 0 ? turned - turned.rounded(.down) : (along - range.lowerBound) / max(range.upperBound - range.lowerBound, .leastNormalMagnitude)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == FrontMark {
    public static func holdFill(_ progress: CGFloat, from press: LayerPosition = .pointer(), outline: LayerOutline = .bounds, fill: EffectColor = .stated(.accentColor)) -> Self {
        Self(progress: progress, course: .point(press), outline: outline, fill: fill, glow: 7.5, glowShare: 0.28)
    }

    public static func scanReveal(_ progress: CGFloat, over picture: FieldPicture, angle: Angle = .zero, color: EffectColor = .stated(.cyan)) -> Self {
        Self(
            progress: progress, course: .line(angle), pace: .distance, crest: color, width: 36, feather: 0.75, picture: picture, base: 0.2, tint: color.opacity(0.35), trail: 80, grid: 16,
            gridOpacity: 0.3, fade: 0.08)
    }
}

extension SIMD2<Double> { fileprivate var length: Double { hypot(x, y) } }
