public import CoreGraphics
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal struct PlacedOutline: Codable, FieldDesign {
    let center: SIMD2<Float>
    let half: SIMD2<Float>
    let corner: Float
    let isRound: Bool
    let isFitted: Bool

    func field(over extent: SIMD2<Float>) -> Field {
        let sides = extent / max(extent.min(), .leastNormalMagnitude)
        let half = isFitted ? half * sides : half
        let rounding = isRound ? 2 : min(corner / max(half.min(), .leastNormalMagnitude), 1)
        let outline = metal_field_instruction_parameters(operation: isRound ? .ellipse : .box, frame: .identity, first: SIMD4(half.x, half.y, rounding, isRound ? 0 : 1), second: .zero)
        let origin = (center - 0.5) * sides
        return .shape([field_figure(shape: outline, carried: 0)], at: field_placement(basis: .side, origin: .init(x: origin.x, y: origin.y, z: 0), turn: .init()))
    }
}

public struct FieldPreview: Codable, DrawnEffect {
    public var shown: Varying

    public init(_ shown: Varying) { self.shown = shown }

    public init(_ mask: Following) { self.init(Varying(1, follows: mask)) }
    public init(_ field: Field) { self.init(Following(field, lane: .each)) }

    public var drivers: EffectDriver { shown.drivers }

    public func draw(in _: EffectFrame) -> EffectDraw {
        EffectDraw(field_value(value: SIMD4(repeating: Float(shown.value)), least: 0, most: 1, unit: parameter_unit_one), members: shown.members(at: \.value))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MASKS]

extension Following {
    private static let stream = "mask"

    public static let highlights = Self.light(0.8...1, softness: 0.2)
    public static let shadows = Self.light(0...0.2, softness: 0.2)

    public static func linear(start: UnitPoint, end: UnitPoint) -> Self { Self(.ramp(from: SIMD3(start.vector, 0), to: SIMD3(end.vector, 0)), lane: .y) }

    public static func focal(center: UnitPoint = .center, extent: CGFloat = 0.15, aspect: CGFloat = 1, feather: CGFloat = 0.25, power: CGFloat = 2) -> Self {
        let (radius, across, widest) = (Float(max(extent, 0)), Float(max(aspect, 0)), Float(1 << 10))
        let isRound = radius > 0 && across > 0
        let outline = PlacedOutline(center: center.vector, half: SIMD2(isRound ? radius / across : widest, radius), corner: 0, isRound: isRound, isFitted: false)
        return Self(Field(outline), at: .steps(from: 0, to: Float(max(feather, 0))) { share in pow(share, Float(max(1, power))) })
    }

    public static func roundedRectangle(center: UnitPoint = .center, halfExtent: CGSize, radius: CGFloat = 0, feather: CGFloat = 0) -> Self {
        let edge = 0.5 * Float(max(feather, 0))
        let half = SIMD2(Float(max(halfExtent.width, 0)), Float(max(halfExtent.height, 0)))
        let outline = PlacedOutline(center: center.vector, half: half, corner: Float(max(radius, 0)), isRound: false, isFitted: true)
        return Self(Field(outline), at: .steps(from: -edge, to: edge) { share in 1 - share.eased })
    }

    public static func clouds(scale: CGFloat = 0.3, octaves: Int = 3, drift: CGVector = .zero, seed: UInt32 = 0) -> Self {
        let wavelength = Float(max(scale, 0.01))
        var noise = field_noise()
        noise.place.basis = .side
        noise.wavelength = .init(x: wavelength, y: wavelength, z: 0)
        noise.drift = .init(x: Float(drift.dx), y: Float(drift.dy), z: 0)
        noise.seed = metal_seed_parameters(seed: seed, stream: Self.stream).hashed
        noise.basis = .perlin
        noise.octaves = metal_octaves_parameters(detail: Float(octaves - 1), roughness: 0.5, lacunarity: 2, damping: 0, advection: 0, turn: 0)
        return Self(Field(noise), at: .steps(from: -0.57, to: 0.57, \.eased))
    }

    public static func clusters(spacing: CGFloat = 0.34, size: CGFloat = 0.075, share: CGFloat = 0.6, seed: UInt32 = 0) -> Self {
        let cell = Double(max(spacing, 0.02))
        let spots = Scatter(spacing: cell, size: Varying(min(Double(size), 0.5 * cell)), density: Varying(Double(share)), seed: seed, sizes: .power(exponent: 2, within: 1...2))
        return Self(spots.covered(at: field_placement(basis: .side, origin: .init(), turn: .init()), softness: 1, stream: Self.stream))
    }

    public static func light(_ range: ClosedRange<Float>, softness: Float = 0.1) -> Self {
        let fade = max(softness, 1e-4)
        let (low, high) = (range.lowerBound > 0 ? range.lowerBound : -.infinity, range.upperBound < 1 ? range.upperBound : .infinity)
        let ends: [[FieldResponse.Knot]] = [.steps(from: low - fade, to: low, \.self), .steps(from: high, to: high + fade, \.self)]
        let levels = ends.joined().map(\.at).filter(\.isFinite).sorted()
        let knots = levels.map { level in
            let (risen, left): (Float, Float) = (1 + (level - low) / fade, 1 + (high - level) / fade)
            return FieldResponse.Knot(level.linearized, risen.eased * left.eased)
        }
        return Self(.picture(.content, sampling: .nearest), at: knots.isEmpty ? [.init(0, 1)] : knots, lane: .luminance)
    }

    public static func picture(_ picture: FieldPicture, fit: picture_fit = .stretched, lane: field_lane? = nil) -> Self {
        let past: metal_wrap_mode_code = fit == .contained ? .transparentBlack : .clamp
        return Self(.picture(picture, fit: fit, across: past, down: past), lane: lane ?? picture.covering)
    }

    public static func distances(_ picture: FieldPicture, feather: Float = 1, fit: picture_fit = .stretched, lane: field_lane = .x) -> Self {
        Self(.picture(picture, fit: fit), at: .steps(from: -0.5 * feather, to: 0.5 * feather) { share in 1 - share.eased }, lane: lane)
    }

    public static func image(_ image: Image, fit: picture_fit = .stretched) -> Self { .picture(.made(DrawnPicture(image)), fit: fit) }

    public static func drawing(id: some Hashable & Sendable, _ content: @escaping @Sendable (inout GraphicsContext, CGSize) -> Void) -> Self { .picture(.made(DrawnPicture(id: id, content))) }
}

extension Varying { internal var drivers: EffectDriver { value == 0 ? [] : follows?.field.drivers ?? [] } }

extension FieldPicture {
    fileprivate var covering: field_lane {
        switch source {
        case .texture(let texture): texture.pixelFormat.hasAlpha ? .w : .x
        case .image where holds == .data, .file where holds == .data: .x
        case .image(let image): [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) ? .luminance : .w
        case .file: .luminance
        case .content, .made: .w
        }
    }
}

// --- [KNOTS]

extension [FieldResponse.Knot] {
    internal static func steps(from start: Float, to end: Float, _ value: (Float) -> Float) -> Self {
        let steps = end > start ? 8 : 1
        return (0...steps).map { step in
            let share = Float(step) / Float(steps)
            return .init(start + (end - start) * share, value(share))
        }
    }
}

extension Float {
    internal var eased: Self {
        let share = Swift.min(Swift.max(self, 0), 1)
        return share * share * (3 - 2 * share)
    }

    fileprivate var linearized: Self { self <= 0.04045 ? self / 12.92 : pow((self + 0.055) / 1.055, 2.4) }
}

// --- [FORMATS]

extension MTLPixelFormat {
    internal var hasAlpha: Bool {
        switch self {
        case .r8Unorm, .r8Unorm_srgb, .r8Snorm, .r16Unorm, .r16Snorm, .r16Float, .r32Float, .rg8Unorm, .rg8Unorm_srgb, .rg8Snorm, .rg16Unorm, .rg16Snorm, .rg16Float, .rg32Float: false
        default: true
        }
    }

    internal var working: Self {
        switch self {
        case .r32Float, .rg32Float, .rgba32Float: .rgba32Float
        default: .rgba16Float
        }
    }
}
