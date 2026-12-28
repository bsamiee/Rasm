public import CoreGraphics
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Mist: ColorEffect {
    public var density: CGFloat = 0.68
    public var cloudSize: CGFloat = 0.6 * 16 / 9
    public var speed: CGFloat = 0.12
    public var tint: Color = Color(.sRGBLinear, red: 0.88, green: 0.92, blue: 0.97)
    public var height: Float = 0.62
    public var octaves: Double = 5
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [tint] }

    public func drawing(in frame: EffectFrame) -> ColorDrawing {
        let width = max(cloudSize, .leastNormalMagnitude)
        let drift = speed == 0 ? CGSize.zero : CGSize(width: width / 24, height: 0)
        let noise = WarpEffect.Noise(octaves: .init(detail: Float(octaves - 1), roughness: 0.52, lacunarity: 2.05), distortion: 0.15, drift: drift, evolution: speed)
        return NoiseField(
            noise: noise, cell: CGSize(width: width, height: width * 19 / 60), opacity: density > 0 ? 1 : 0, colors: [tint.opacity(0), tint], contrast: 1.2, center: UnitPoint(x: 0.5, y: 1),
            bend: .init(noise: .init(evolution: speed), reach: 0.05), matter: .init(extinction: SIMD3(repeating: Float(max(density, 0))), shadow: 0.32, bank: max(0, height)), seed: seed
        ).drawing(in: frame)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Mist { public static var mist: Self { Self() } }
