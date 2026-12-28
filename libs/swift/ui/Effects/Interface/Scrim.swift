internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Scrim: DrawnEffect {
    public var text: Color
    public var ratio: CGFloat = 4.5
    public var limit: CGFloat = 1
    public var softness: CGFloat = 0.02
    public var spread: CGFloat = 3
    public var ownShare: CGFloat = 0.4
    public var luminance: Image? = nil
    public var historyShare: CGFloat = 0

    public var authoredColors: Set<Color> { [text] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let spread = !frame.context.reduceTransparency && luminance == nil && ownShare < 1 ? max(0, spread) : 0
        let ink = frame.context.resolveLinearSRGB(text)
        let flare: Float = 0.05
        let level = max(0, simd_dot(SIMD3(ink.x, ink.y, ink.z), Gamut.sRGB.luminanceWeights)) + flare
        let contrast = Float(max(1, ratio))
        let record = effect_scrim(
            dark: level / contrast - flare, light: level * contrast - flare, pole: level * level >= flare * (1 + flare) ? 0 : 1, limit: limit.unitShare, softness: softness.nonnegative,
            spread: Float(spread), own: ownShare.unitShare, history: historyShare.unitShare, measured: luminance == nil ? 0 : 1)
        return EffectDraw(InterfaceMark.scrim, record, images: [luminance], reach: CGSize(width: 3 * spread, height: 3 * spread))
    }
}
