public import CoreGraphics
internal import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Plasma: ColorEffect {
    public var frequency: CGFloat = 6
    public var speed: CGFloat = 1.4
    public var intensity: CGFloat = 0.65
    public var depth: UInt32 = 3
    public var distortion: Float = 1
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { .stated(primaryColor, secondaryColor) }

    public func drawing(in frame: EffectFrame) -> ColorDrawing {
        let colors = [frame.context.resolveColor(secondaryColor, fallback: \.selection), frame.context.resolveColor(primaryColor, fallback: \.accent)].map(EffectContext.color(inLinearDisplayP3:))
        let cell = 1 / max(1, frequency)
        return NoiseField(
            noise: .init(basis: .magic(depth: min(max(depth, 1), 10)), distortion: distortion, evolution: speed), cell: CGSize(width: cell, height: cell), opacity: intensity, colors: colors,
            matter: .init(absorption: 0)
        ).drawing(in: frame)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Plasma { public static var plasma: Self { Self() } }
