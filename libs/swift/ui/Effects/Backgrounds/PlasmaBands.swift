public import CoreGraphics
internal import Interface
internal import MemberwiseInit
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PlasmaBands: ColorEffect {
    public var frequency: CGFloat = 5.5
    public var kind: metal_wave_type_code = .bands
    public var profile: metal_wave_profile_code = .sine
    public var distortion: CGFloat = 4.14
    public var angle: Angle = .degrees(45)
    public var phase: Float = 0
    public var drift: CGFloat = 0.4
    public var threshold: CGFloat = 0.521
    public var softness: CGFloat = 0.15
    public var opacity: CGFloat = 0.75
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil
    public var seed: UInt32 = 15

    public var drivers: EffectDriver { drift != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { .stated(primaryColor, secondaryColor) }

    public func drawing(in frame: EffectFrame) -> ColorDrawing {
        let colors = [frame.context.resolveColor(secondaryColor, fallback: \.canvas), frame.context.resolveColor(primaryColor, fallback: \.accent)].map(EffectContext.color(inLinearDisplayP3:))
        let cell = 1 / max(.ulpOfOne, frequency)
        let turn = frame.context.time * drift / (2 * .pi)
        return NoiseField(
            noise: .init(basis: .wave(kind: kind, profile: profile, phase: phase + Float(turn - turn.rounded(.down)) * 2 * .pi), distortion: Float(max(0, distortion))),
            cell: CGSize(width: cell, height: cell), opacity: opacity, colors: colors, contrast: 0.5 / max(softness, .ulpOfOne), threshold: threshold, angle: angle, seed: seed
        ).drawing(in: frame)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == PlasmaBands { public static var plasmaBands: Self { Self() } }
