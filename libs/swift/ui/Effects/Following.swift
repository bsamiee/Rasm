internal import Containers
public import CoreGraphics
internal import EffectsLayout
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct FieldPreview: Codable, DrawnEffect {
    public var shown: Varying

    public init(_ shown: Varying) { self.shown = shown }
    public init(_ mask: Following) { self.init(Varying(1, follows: mask)) }
    public init(_ field: Field) { self.init(Following(field, lane: .each)) }

    public var drivers: EffectDriver { shown.drivers }
    public var authoredColors: [EffectColor] { shown.authoredColors }

    public func draw(in _: EffectFrame) -> EffectDraw { EffectDraw(field_value(value: SIMD4(repeating: Float(shown.value)), least: 0, most: 1, unit: .one), members: shown.members(at: \.value)) }
}

struct PlacedOutline: Codable, FieldDesign {
    let center: SIMD2<Float>
    let half: SIMD2<Float>
    let corner: Float
    let isRound: Bool
    let isFitted: Bool

    func field(over extent: SIMD2<Float>) -> Field {
        let sides = extent / max(extent.min(), .leastNormalMagnitude)
        let origin = (center - 0.5) * sides
        let strip = SIMD2(abs(origin.x) + sides.x / 2 + half.y, half.y)
        let half = isFitted ? half * sides : half.x == 0 ? strip : half
        let rounding = isRound ? 2 : min(corner / max(half.min(), .leastNormalMagnitude), 1)
        let outline = field_instruction(operation: isRound ? .ellipse : .box, frame: .identity, first: SIMD4(half.x, half.y, rounding, isRound ? 0 : 1), second: .zero)
        return .shape([field_figure(shape: outline, carried: 0)], at: .init(.side, origin: origin))
    }
}

// --- [MASKS] ---------------------------------------------------------------------------

extension Following {
    public static let highlights = Self.light(0.8...1, softness: 0.2)
    public static let shadows = Self.light(0...0.2, softness: 0.2)

    private static let stream = "mask"

    var authoredColors: [EffectColor] { field.authoredColors }

    public static func linear(start: UnitPoint, end: UnitPoint, response: FieldResponse = .init()) -> Self {
        Self(.ramp(from: SIMD3(start.vector, 0), to: SIMD3(end.vector, 0)), lane: .y, response: response)
    }

    public static func focal(center: UnitPoint = .center, extent: CGFloat = 0.15, aspect: CGFloat = 1, feather: CGFloat = 0.25, power: CGFloat = 2, segments: Int? = nil) -> Self {
        let (radius, across) = (Float(max(extent, 0)), Float(max(aspect, 0)))
        let isRound = radius > 0 && across > 0
        let outline = PlacedOutline(center: center.vector, half: SIMD2(isRound ? radius / across : 0, radius), corner: 0, isRound: isRound, isFitted: false)
        let exponent = Float(max(1, power))
        return Self(Field(outline), at: .steps(to: Float(max(feather, 0)), segments: segments) { share in pow(share, exponent) })
    }

    public static func roundedRectangle(center: UnitPoint = .center, halfExtent: CGSize, radius: CGFloat = 0, feather: CGFloat = 0, segments: Int? = nil) -> Self {
        let half = pointwiseMax(halfExtent.extent, .zero)
        let outline = PlacedOutline(center: center.vector, half: half, corner: Float(max(radius, 0)), isRound: false, isFitted: true)
        return Self(Field(outline), at: .edge(feather: Float(max(feather, 0)), segments: segments))
    }

    public static func clouds(scale: CGFloat = 0.3, octaves: Octaves = .init(), drift: CGVector = .zero, seed: UInt32 = 0, levels: ClosedRange<Float> = -0.57...0.57, segments: Int? = nil) -> Self {
        let noise = octaves.perlin(SIMD2(repeating: max(Float(scale), .leastNormalMagnitude)), at: .init(.side), seed: .init(seed: seed, stream: Self.stream))
        let field = Field(noise.with { $0.drift = .init(x: Float(drift.dx), y: Float(drift.dy), z: 0) })
        return Self(field, at: .steps(from: levels.lowerBound, to: levels.upperBound, segments: segments, \.eased))
    }

    public static func clusters(
        spacing: CGFloat = 0.34, size: CGFloat = 0.075, share: CGFloat = 0.6, seed: UInt32 = 0, sizes: Scatter.Spread = .power(exponent: 2, within: 1...2), softness: Float = 1
    ) -> Self {
        let cell = max(Double(spacing), Double(Float.ulpOfOne))
        let largest = sizes.record.most
        let radius = largest.isFinite && largest > 0 ? min(Double(size), cell / Double(largest)) : Double(size)
        let spots = Scatter(spacing: cell, size: Varying(radius), density: Varying(Double(share)), seed: seed, sizes: sizes)
        return Self(spots.covered(at: .init(.side), softness: softness, stream: Self.stream))
    }

    public static func light(_ range: ClosedRange<Float>, softness: Float = 0.1, segments: Int? = nil) -> Self {
        let (low, high, fade) = (range.lowerBound, range.upperBound, max(softness, 0))
        let (rises, falls) = (low > 0, high < 1)
        let count = rises && falls ? segments.map { min($0, (Int(field_rows_limit) - 1) / 2) } : segments
        let rising: [FieldResponse.Knot] = rises ? .steps(from: low - fade, to: low, segments: count, placing: shading_srgb_decoded, \.eased) : []
        let falling: [FieldResponse.Knot] = falls ? .steps(from: high, to: high + fade, segments: count, placing: shading_srgb_decoded) { share in (1 - share).eased } : []
        let knots = rising + falling
        return Self(.picture(.content, sampling: .nearest), at: knots.isEmpty ? [.init(0, 1)] : knots, lane: .luminance)
    }

    public static func picture(_ picture: FieldPicture, fit: shading_picture_fit = .stretched, lane: field_lane? = nil) -> Self {
        let past: shading_texture_wrap = fit == .contained ? .transparent_black : .clamp
        return Self(.picture(picture, fit: fit, across: past, down: past), lane: lane ?? picture.covering)
    }

    public static func distances(_ picture: FieldPicture, feather: Float = 1, fit: shading_picture_fit = .stretched, lane: field_lane = .x, segments: Int? = nil) -> Self {
        Self(.picture(picture, fit: fit), at: .edge(feather: feather, segments: segments), lane: lane)
    }

    public static func image(_ image: Image, fit: shading_picture_fit = .stretched) -> Self { .picture(.image(image), fit: fit) }

    public static func drawing(id: some Hashable & Sendable, _ content: @escaping @Sendable (inout GraphicsContext, CGSize) -> Void) -> Self {
        .picture(.made(DrawnPicture.drawing(ComputeEffectSession.Identity(id), content)))
    }
}

extension Varying {
    var authoredColors: [EffectColor] { follows?.authoredColors ?? [] }
    var drivers: EffectDriver { value == 0 ? [] : follows?.field.drivers ?? [] }
}

extension field_placement { init(_ basis: field_basis, origin: SIMD2<Float> = .zero) { self.init(basis: basis, origin: .init(x: origin.x, y: origin.y, z: 0), turn: .init()) } }

extension [FieldResponse.Knot] {
    fileprivate static func edge(feather: Float, segments: Int?) -> Self {
        let half = feather / 2
        return .steps(from: -half, to: half, segments: segments) { share in 1 - share.eased }
    }
}

extension Float { var eased: Self { simd_smoothstep(0, 1, self) } }
