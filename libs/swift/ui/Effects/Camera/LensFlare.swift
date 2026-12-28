internal import Algorithms
public import Color
internal import CoreGraphics
internal import EffectsLayout
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
internal import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LensFlare: DrawnEffect {
    public struct Element: Equatable, Sendable {
        public var record: imaging_flare_element
        public var shimmerRate: Float
        public let colors: ColorGradient?
        fileprivate let tones: [SIMD4<Float>]

        public init(
            _ shape: imaging_flare_shape, size: Float, light: SIMD3<Float> = .one, colors: ColorGradient? = nil, shimmerRate: Float = 0, samples: Int = 65,
            _ edit: (inout imaging_flare_element) -> Void = { _ in }
        ) {
            var record = imaging_flare_element()
            (record.shape, record.copies, record.size, record.light) = (shape, 1, size, .init(light))
            (record.first, record.last, record.spacing) = (1, 1, 1)
            edit(&record)
            let last = (colors?.stops.count ?? 0) > 1 ? min(max(2, samples), 4097) - 1 : 0
            tones = colors.map { colors in
                (0...last).map { index in (colors.color(at: Double(index) / Double(max(last, 1))) ?? .clear).linearRGBA(.sRGB, premultiplied: true) }
            } ?? []
            (self.record, self.colors, self.shimmerRate) = (record, colors, shimmerRate)
        }

        public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.record, rhs.record) && (lhs.colors, lhs.shimmerRate, lhs.tones.count) == (rhs.colors, rhs.shimmerRate, rhs.tones.count) }

        fileprivate func row(_ index: Int, colorsFrom first: Int, scale: Float, at time: Double, seed: UInt32) -> imaging_flare_element {
            var row = record
            (row.size, row.width, row.softness, row.pitch) = (scale * row.size, scale * row.width, scale * row.softness, scale * row.pitch)
            row.offset = .init(x: scale * row.offset.x, y: scale * row.offset.y)
            row.shimmer += Float(time) * shimmerRate
            row.colors = imaging_flare_ramp(first: UInt32(first), count: UInt32(tones.count), offset: 0)
            row.seed = metal_seed_parameters(seed: Int32(bitPattern: seed), draw: UInt32(index), stream: LensFlare.self)
            return row
        }
    }

    public var position: LayerPosition = .pointer(resting: UnitPoint(x: 0.3, y: 0.4))
    public var intensity: Float = 1
    public var tint: Color = .white
    public var lampRadius: Float = 0.0533
    public var aperture: Aperture = Aperture(blades: 6, rotation: .degrees(60), roundness: 0, axialColor: 0.055)
    public var scale: EffectLength = .share(1)
    public var elements: [Element] = Element.classic
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { position.drivers.union(elements.contains { element in element.shimmerRate != 0 } ? .clock : []) }
    public var authoredColors: Set<Color> { [tint] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let size = frame.bounds.size
        let unit = Float(frame.points(scale)) / Float(max(1, min(size.width, size.height)))
        let color = frame.context.resolveLinearSRGB(tint)
        let starts = elements.map(\.tones.count).reductions(0, +)
        let rows = zip(elements, starts).enumerated().map { index, placed in
            placed.0.row(index, colorsFrom: placed.1, scale: unit, at: frame.context.time, seed: seed)
        }
        let lamp = imaging_lamp(
            at: position.point(in: size, following: frame.context.interaction), light: max(intensity, 0) * color.w * SIMD3(color.x, color.y, color.z), radius: max(unit * lampRadius, 0))
        var record = effect_flare(flare: imaging_flare(), lamp: lamp, colors: UInt32(starts.last ?? 0))
        record.flare.lens.pupil = aperture.pupil
        record.flare.dust = .field(octaves: 1)
        record.flare.elements = UInt32(rows.count)
        return EffectDraw(CameraFunction.flare, record, payload: Data(elements: elements.flatMap(\.tones)) + Data(elements: rows))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LensFlare {
    public static var lensFlare: Self { Self() }

    public static func pointGlare(radius: EffectLength = 120, arms: Int = 6) -> Self {
        let star = LensFlare.Element(.star, size: 1, light: SIMD3(repeating: 0.6)) { star in (star.spikes, star.sharpness, star.falloff) = (UInt32(max(arms, 1)), 18, 2) }
        return Self(
            position: .pointer(), intensity: 0.6, lampRadius: 1 / 24, aperture: Aperture(), scale: radius, elements: [LensFlare.Element(.glow, size: 1 / 6)] + (arms > 0 ? [star] : []))
    }
}

extension LensFlare.Element {
    public static let classic = [
        Self(.glow, size: 0.0533, light: SIMD3(repeating: exp2(1.4)), colors: tones(SIMD3(1, 0.96, 0.88), SIMD3(1, 0.72, 0.38))) { glow in glow.softness = 0.0178 },
        Self(.star, size: 0.5, light: SIMD3(repeating: exp2(0.3)), colors: tones(SIMD3(1, 0.94, 0.84), SIMD3(0.78, 0.88, 1))) { star in
            (star.falloff, star.rays, star.sharpness) = (2, 30, 3)
        },
        Self(.streak, size: 0.864, light: SIMD3(repeating: exp2(-0.3)), colors: tones(SIMD3(0.58, 0.86, 1), SIMD3(0.14, 0.42, 1))) { streak in (streak.width, streak.falloff) = (0.00711, 2) },
        Self(.ring, size: 0.476, light: SIMD3(repeating: exp2(-3.3)), colors: tones(SIMD3(0.82, 0.9, 1))) { ring in
            (ring.first, ring.last, ring.width, ring.softness) = (0, 0, 0.0356, 0.0089)
        },
        Self(.opening, size: 0.0533, light: SIMD3(repeating: exp2(-3.35)), colors: tones(SIMD3(0.26, 0.82, 0.78), SIMD3(0.74, 0.32, 0.92), SIMD3(1, 0.58, 0.22))) { ghosts in
            (ghosts.copies, ghosts.first, ghosts.last, ghosts.spacing) = (7, 0.6, -1.4, 1.45)
            (ghosts.variation, ghosts.softness) = (0.72, 0.0293)
        }
    ]

    private static func tones(_ colors: SIMD3<Double>...) -> ColorGradient {
        ColorGradient(colors: colors.map { color in PerceptualColor(gamut: .sRGB, linear: color) }, interpolation: .linear)
    }
}

extension imaging_lamp {
    internal init(at place: CGPoint, light: SIMD3<Float>, radius: Float) {
        self.init()
        anchor.position = .init(x: Float(place.x), y: Float(place.y))
        (self.light, self.radius) = (.init(light), radius)
    }
}
