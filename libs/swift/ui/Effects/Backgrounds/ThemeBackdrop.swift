public import CoreGraphics
internal import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ThemeBackdrop: ColorEffect {
    public var speed: CGFloat = 0.35
    public var accentStrength: CGFloat = 0.45
    public var center: UnitPoint = UnitPoint(x: 0.5, y: 0.35)
    public var spread: CGFloat = 0.9
    public var cloudSize: CGFloat = 0.43
    public var opacity: CGFloat = 0.65
    public var seed: UInt32 = 1

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }

    public func drawing(in frame: EffectFrame) -> ColorDrawing {
        let canvas = frame.context.theme.canvas
        let glow = canvas + Float(accentStrength.unit) * (frame.context.theme.accent - canvas)
        let noise = WarpEffect.Noise(octaves: .init(detail: 2, roughness: 0.5, lacunarity: 2), evolution: speed)
        return NoiseField(
            noise: noise, cell: CGSize(width: cloudSize, height: cloudSize), opacity: opacity, colors: [canvas, glow].map(EffectContext.color(inLinearDisplayP3:)), center: center,
            envelope: CGSize(width: spread, height: spread), seed: seed
        ).drawing(in: frame)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ThemeBackdrop { public static var themeBackdrop: Self { Self() } }
