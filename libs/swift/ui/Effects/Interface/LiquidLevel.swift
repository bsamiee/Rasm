public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LiquidLevel: DrawnEffect {
    public var level: CGFloat
    public var tilt: CGFloat = 0
    public var amplitude: CGFloat = 4
    public var phase: Double? = nil
    public var top: Color = .cyan
    public var bottom: Color = .blue
    public var rim: Color = .white.opacity(0.55)
    public var region: SurfaceRegion? = nil
    public var meniscus: CGFloat = 2
    public var waveCount: SIMD2<Float> = SIMD2(1.65, 2.8)
    public var waveRate: SIMD2<Double> = SIMD2(1, -0.7)
    public var noise: CGFloat = 0.16
    public var seed: UInt32 = 0
    public var backWaveRate: SIMD2<Double>? = nil
    public var backWave: SIMD2<Float> = SIMD2(0.85, 0.42)
    public var crest: CGFloat = 0.4

    public var drivers: EffectDriver { phase == nil && level > 0 && level < 1 && amplitude > 0 && (waveRate != .zero || (backWaveRate ?? .zero) != .zero) ? .clock : [] }
    public var authoredColors: Set<Color> { [top, bottom, rim] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let time = phase ?? context.time
        func turns(_ rate: SIMD2<Double>) -> SIMD2<Float> {
            let angle = rate * time
            return SIMD2(Float(angle.x.truncatingRemainder(dividingBy: 1)), Float(angle.y.truncatingRemainder(dividingBy: 1)))
        }
        var record = effect_level()
        record.region = (region ?? .whole(frame.bounds.size, in: context)).record(isRTL: context.isRTL)
        (record.top, record.bottom, record.rim) = (context.resolveLinearSRGB(top), context.resolveLinearSRGB(bottom), context.resolveLinearSRGB(rim))
        (record.waves, record.phase, record.back_phase, record.back) = (waveCount, turns(waveRate), turns(backWaveRate ?? -0.72 * waveRate), backWave)
        (record.value, record.tilt, record.amplitude) = (level.unitShare, Float(tilt), amplitude.nonnegative)
        (record.meniscus, record.noise, record.crest, record.seed) = (meniscus.nonnegative, noise.nonnegative, crest.unitShare, seed)
        return EffectDraw(InterfaceMark.level, record)
    }
}
