internal import EffectsLayout
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Glare: RenderedEffect {
    public enum Cause: Equatable, Sendable {
        case halo(share: SIMD3<Float> = SIMD3(repeating: 0.12), reach: EffectLength = .share(0.5), core: EffectLength = .share(0.001), falloff: Float = 0.25, channels: SIMD3<Float> = .one)
        case soft(share: SIMD3<Float>, deviation: EffectLength, channels: SIMD3<Float> = .one)
        case film(share: SIMD3<Float>, base: EffectLength, index: Float = 1.5)
        case eye(years: Float = 35, radian: EffectLength)
        case air(extinction: SIMD3<Float>, meters: Float, asymmetry: Float = 0.9, radian: EffectLength)
    }

    public var cause: Cause = .halo()
    public var threshold: Float = 0
    public var knee: Float = 0
    public var tint: Color = .white
    public var restraint: Int = 1
    public var from: Coverage = .whole

    public var drivers: EffectDriver { from.drivers }
    public var authoredColors: Set<Color> { [tint] }

    private func record(in frame: EffectFrame, stored encoding: shading_color_encoding = .init()) -> (glare: imaging_glare, reach: Double) {
        let light = frame.context.resolveLinearSRGB(tint)
        let (spread, air, reach) = cause.spread(in: frame)
        let glare = imaging_glare(
            spread, through: air, above: max(threshold, 0), knee: max(knee, 0), tint: light.w * SIMD3(light.x, light.y, light.z), restraint: UInt32(clamping: restraint), from: encoding, to: encoding)
        let longest = Double(max(frame.bounds.width, frame.bounds.height))
        return (glare, min(reach ?? longest, longest))
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let (glare, reach) = record(in: frame)
        let (share, members) = from.each(\effect_glare.from, in: frame)
        return EffectDraw(CameraFunction.glare, effect_glare(glare: glare, from: share, meters: -1), members: members, reach: .square(Float(reach)))
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let share = try textures.share(of: Varying(1, follows: from), in: frame, into: &graph)
        let glare = record(in: frame, stored: frame.context.destination.stored(in: source.pixelFormat).linear.displayEncoding).glare
        switch share.value {
        case 1:
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in [.plan(glare.plan(of: input, from: share.picture, into: output))]
            }
        case let mix: try Limited(base: with { whole in whole.from = .whole }, limit: EffectLimit(mix: mix, space: .sceneLinear())).encode(textures, in: frame, into: &graph)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Glare {
    public static var bloom: Self { Self() }
    public static var halation: Self {
        Self(cause: .soft(share: SIMD3(0.24, 0.084, 0), deviation: .share(12.8 / 3240), channels: SIMD3(1, 0.35, 0.35)), threshold: 0.65, knee: 0.15)
    }
    public static func glare(_ cause: Glare.Cause) -> Self { Self(cause: cause) }
}

extension Glare.Cause {
    fileprivate func spread(in frame: EffectFrame) -> (spread: imaging_glare_spread, air: imaging_glare_air, reach: Double?) {
        let pixel = frame.context.pixelLength
        let scale = Float(1 / pixel)
        let least = Float(pixel) / 1024
        let points = { (length: EffectLength) in max(Float(frame.points(length)), least) }
        let sizes = { (length: EffectLength, channels: SIMD3<Float>) in packed_float3(pointwiseMax(points(length) * channels, SIMD3(repeating: least))) }
        let shares = { (share: SIMD3<Float>) in packed_float3(share.clamped(lowerBound: .zero, upperBound: .one)) }
        return switch self {
        case .halo(let share, let reach, let core, let falloff, let channels):
            (imaging_glare_halo(shares(share), sizes(reach, channels), points(core), min(max(falloff, -2), 62), scale), .clear, frame.points(reach) * Double(channels.max()))
        case .soft(let share, let deviation, let channels):
            (imaging_glare_soft_halo(shares(share), sizes(deviation, channels), scale), .clear, 4 * frame.points(deviation) * Double(channels.max()))
        case .film(let share, let base, let index): (imaging_glare_behind_film(shares(share), points(base), max(index, 1.01), scale), .clear, nil)
        case .eye(let years, let radian): (imaging_glare_in_eye(min(max(years, 0), 120), points(radian) * scale), .clear, nil)
        case .air(let extinction, let meters, let asymmetry, let radian):
            (
                .init(),
                imaging_glare_air(
                    extinction: .init(pointwiseMax(extinction, SIMD3(repeating: .leastNormalMagnitude))), distance: max(meters, 0), asymmetry: min(max(asymmetry, 0.05), 0.999), scale: points(radian) * scale),
                nil
            )
        }
    }
}

extension Coverage {
    internal func each<Record: BitwiseCopyable>(
        _ member: KeyPath<Record, Float>, in frame: EffectFrame, drawn: EffectAmount? = nil
    ) -> (value: Float, members: [FieldMember<Record>]) {
        let (value, following) = amount(in: frame, drawn: drawn).control
        let members = following.map { following in
            var each = following
            each.reach = .element
            return FieldMember.varying(member, following: each)
        }
        return (Float(value), [members].compactMap(\.self))
    }
}
