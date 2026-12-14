public import CoreGraphics
internal import EffectsLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct FlutedGlassEffect: DrawnEffect {
    public enum Profile: UInt8, Equatable, Sendable {
        case rounded
        case reeded
        case block

        fileprivate var code: RibProfile {
            switch self {
            case .rounded: .round
            case .reeded: .parabolic
            case .block: .flat
            }
        }
    }

    public var profile: Profile
    public var pitch: CGFloat
    public var angle: Angle
    public var depth: CGFloat
    public var blur: CGFloat
    public var highlight: Float
    public var refractiveIndex: Float
    public var preservesText: Float
    public var strength: Float

    public init(
        pitch: CGFloat, depth: CGFloat, profile: Profile = .rounded, angle: Angle = .zero, blur: CGFloat = 1.5, highlight: Float = 0.48, refractiveIndex: Float = 1.52, preservesText: Float = 0.7,
        strength: Float = 1
    ) {
        self.profile = profile
        self.pitch = pitch
        self.angle = angle
        self.depth = depth
        self.blur = blur
        self.highlight = highlight
        self.refractiveIndex = refractiveIndex
        self.preservesText = preservesText
        self.strength = strength
    }

    public var degradesOnReduceTransparency: Bool { true }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = FlutedGlassRecord(
            profile: profile.code, pitch: Float(max(pitch, 0.25)), depth: Float(max(depth, 0)), diffusion: Float(max(blur, 0)), bearing: Float(angle.radians), rim: min(max(highlight, 0), 1),
            index: max(refractiveIndex, 1.001), legibility: min(max(preservesText, 0), 1), opacity: min(max(strength, 0), 1))
        let reach = max(depth, 0) + max(blur, 0) + context.pixelLength
        return EffectDraw(GlassFunction.fluted, record, reach: CGSize(width: reach, height: reach))
    }
}
