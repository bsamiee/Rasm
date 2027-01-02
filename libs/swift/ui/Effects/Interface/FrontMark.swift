public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
public import Rendering
public import SwiftUI
internal import simd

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

    public var authoredColors: [EffectColor] { [fill, crest, tint] + outline.authoredColors + (picture?.authoredColors ?? []) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let share = Double(progress).unitClamped
        return share > 0 && (share < 1 || fill != .clear) ? marked(share, in: frame) : .unchanged
    }

    private func marked(_ share: Double, in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let capacity = Capacity(outline, in: frame)
        let path = course.path(in: frame)
        let width = frame.points(width) / 2
        let margin = path.length > 0 ? effect_front.held(width, at: \.width) / path.length : 0
        let measured = Result { () throws(RenderingError) in
            switch (pace, path.arrival) {
            case _ where share >= 1: 2.0
            case (.area, let arrival?): try capacity.reached(share, along: path.place, by: arrival)
            case (.area, nil), (.distance, _): share * (1 + 2 * margin) - margin
            }
        }
        var record = effect_front()
        (record.wipe, record.seed, record.progress) = (path.wipe, path.seed, Float(measured.success ?? 0))
        (record.fill, record.crest, record.tint) = (fill.sRGB(in: context), crest.sRGB(in: context), tint.sRGB(in: context))
        (record.width, record.feather, record.base) = (Float(width), Float(feather), Float(base))
        record.glow = SIMD2(Float(frame.points(glow)), Float(glowShare))
        (record.wake, record.grid, record.guides) = (Float(frame.points(trail)), Float(frame.points(grid)), Float(gridOpacity))
        record.opacity = fade > 0 ? Float(simd_smoothstep(0, Double(fade), 1 - share)) : 1
        record.pictured = picture == nil ? 0 : 1
        record.shape = capacity.edge.shape
        let shown = [capacity.edge.picture, picture?.holding(.data)].shared
        return EffectDraw(record, payload: capacity.rows, picture: shown.picture, refusal: capacity.edge.refusal ?? measured.failure ?? shown.refusal)
    }
}

extension FrontMark.Course {
    fileprivate func path(in frame: EffectFrame) -> (wipe: effect_transition_wipe, seed: UInt32, length: Double, place: SIMD4<Double>, arrival: ((SIMD2<Double>) -> Double)?) {
        let size = frame.bounds.size
        let extent = SIMD2(Double(size.width), Double(size.height))
        var wipe = effect_transition_wipe()
        func placed(_ center: UnitPoint) -> SIMD2<Double> {
            wipe.center = SIMD2(Float(center.x), Float(center.y))
            return SIMD2(Double(center.x), Double(center.y)) * extent
        }
        switch self {
        case .point(let position):
            let point = position.point(in: size, following: frame.context.interaction)
            let origin = placed(UnitPoint(x: point.x / max(size.width, 1), y: point.y / max(size.height, 1)))
            let length = simd.length(pointwiseMax(abs(origin), abs(extent - origin)))
            return (wipe, 0, length, SIMD4(origin.x, origin.y, 0, 0), { point in simd.length(point - origin) / max(length, .leastNormalMagnitude) })
        case .line(let angle):
            let origin = placed(.center)
            (wipe.corners, wipe.angle) = (1, Float(angle.radians))
            let direction = SIMD2(cos(Double(wipe.angle)), sin(Double(wipe.angle)))
            let length = simd.dot(extent, abs(direction))
            return (wipe, 0, length, SIMD4(direction.x, direction.y, 1, 0), { point in (simd.dot(point - origin, direction) + length / 2) / max(length, .leastNormalMagnitude) })
        case .turn(let angle, let center):
            let origin = placed(center)
            (wipe.winding, wipe.angle) = (1, Float(angle.radians))
            let start = Double(wipe.angle)
            return (wipe, 0, 0, SIMD4(origin.x, origin.y, 2, start), { point in simd_fract((atan2(point.y - origin.y, point.x - origin.x) - start) / (2 * .pi)) })
        case .wipe(let stated, let seed): return (stated, seed, 0, .zero, nil)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == FrontMark {
    public static func holdFill(
        _ progress: CGFloat, from press: LayerPosition = .pointer(), outline: LayerOutline = .bounds, fill: EffectColor = .stated(.accentColor), glow: EffectLength = 7.5, glowShare: CGFloat = 0.28
    ) -> Self { Self(progress: progress, course: .point(press), outline: outline, fill: fill, glow: glow, glowShare: glowShare) }

    public static func scanReveal(
        _ progress: CGFloat, over picture: FieldPicture, angle: Angle = .zero, color: EffectColor = .stated(.cyan), width: EffectLength = 36, feather: CGFloat = 0.75, base: CGFloat = 0.2,
        tint: EffectColor? = nil, trail: EffectLength = 80, grid: EffectLength = 16, gridOpacity: CGFloat = 0.3, fade: CGFloat = 0.08
    ) -> Self {
        Self(
            progress: progress, course: .line(angle), pace: .distance, crest: color, width: width, feather: feather, picture: picture, base: base, tint: tint ?? color.opacity(0.35), trail: trail,
            grid: grid, gridOpacity: gridOpacity, fade: fade)
    }
}
