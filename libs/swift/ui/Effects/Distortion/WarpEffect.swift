public import CoreGraphics
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum WarpEffect: InlineSurfaceEffect {
    public struct RippleWave: Equatable, Hashable, Sendable {
        public let origin: CGPoint
        public let startTime: TimeInterval
        public let amplitude: CGFloat
        public let frequency: CGFloat
        public let speed: CGFloat
        public let decay: CGFloat

        public init(
            origin: CGPoint = .zero,
            startTime: TimeInterval = 0,
            amplitude: CGFloat = 8,
            frequency: CGFloat = 0.08,
            speed: CGFloat = 240,
            decay: CGFloat = 0.015,
        ) {
            self.origin = origin
            self.startTime = startTime
            self.amplitude = amplitude
            self.frequency = max(0.001, frequency)
            self.speed = max(1, speed)
            self.decay = max(0, decay)
        }
    }

    public enum SortAxis: UInt32, Hashable, CaseIterable, Sendable {
        case horizontal = 0
        case vertical = 1
    }

    case ripple(waves: [RippleWave] = [RippleWave()])
    case heatVibration(amplitude: CGFloat = 4, frequency: CGFloat = 12, speed: CGFloat = 1.6, seed: UInt32 = 1)
    case parametricDisplacement(strength: CGFloat = 14)
    case lensWarp(k1: CGFloat = -0.18, k2: CGFloat = 0.04, p1: CGFloat = 0, p2: CGFloat = 0, k3: CGFloat = 0, zoom: CGFloat = 1.0)
    case projectionReproject(tiltX: CGFloat = 0, tiltY: CGFloat = 0.15, zoom: CGFloat = 1.0)
    case curvedEdgeScroll(edgeBand: CGFloat = 0.18, curlPixels: CGFloat = 18)
    case embossRelief(strength: CGFloat = 1.25, angle: Angle = .degrees(-45), grayMix: CGFloat = 0.4)
    case pixelSort(lowThreshold: CGFloat = 0.2, highThreshold: CGFloat = 0.85, spanLength: CGFloat = 16, axis: SortAxis = .horizontal)

    public var requiresClock: Bool {
        switch self {
            case .ripple(let waves): !waves.isEmpty
            case .heatVibration(_, _, let speed, _): speed != 0
            case .parametricDisplacement, .lensWarp, .projectionReproject, .curvedEdgeScroll, .embossRelief, .pixelSort: false
        }
    }

    internal func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = Float(budget.sampleScale)
        return switch self {
            case .ripple(let waves):
                {
                    let clampedWaves = waves.prefix(MemoryLayout.size(ofValue: rasm_ripple_uniforms().waves) / MemoryLayout<rasm_ripple_wave>.stride)
                    let packed = clampedWaves.map { wave in
                        rasm_ripple_wave(
                            origin_time: SIMD4(Float(wave.origin.x), Float(wave.origin.y), Float(wave.startTime), 0),
                            amp_freq_speed_decay: SIMD4(Float(wave.amplitude) * scale, Float(wave.frequency), Float(wave.speed), Float(wave.decay)),
                        )
                    }
                    let peakOffset = clampedWaves.lazy.map { wave in Float(abs(wave.amplitude)) }.reduce(0, +) * scale
                    var uniforms = rasm_ripple_uniforms(
                        waves: rasm_ripple_uniforms().waves,
                        count: UInt32(packed.count),
                        time: Float(context.time),
                        peak_offset: peakOffset,
                        reserved: 0,
                    )
                    withUnsafeMutableBytes(of: &uniforms.waves) { destination in
                        packed.withUnsafeBytes { source in
                            unsafe destination.copyBytes(from: source)
                        }
                    }
                    return .layer(EffectShaderID.multiWaveRipple.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(peakOffset), height: CGFloat(peakOffset)))
                }()
            case .heatVibration(let amplitude, let frequency, let speed, let seed):
                EffectShaderID.heatVibrationWarp.scaledPass(
                    scale: max(0, amplitude),
                    budget: budget,
                    p1: max(1, frequency),
                    p2: speed,
                    seed: seed,
                    time: context.time,
                )
            case .parametricDisplacement(let strength):
                {
                    let eff = Float(strength) * scale
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(eff, 0, 0, 0))
                    let pad = abs(CGFloat(eff))
                    return .layer(EffectShaderID.parametricDisplacement.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
                }()
            case .lensWarp(let k1, let k2, let p1, let p2, let k3, let zoom):
                {
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(Float(k1), Float(k2), Float(p1), Float(p2)),
                        params1: SIMD4(Float(k3), Float(max(0.25, zoom)), 0, 0),
                    )
                    let extent = max(size.width, size.height) * min(1.0, abs(k1) + abs(k2) + abs(p1) + abs(p2) + 0.1)
                    return .distortion(EffectShaderID.brownConradyLensWarp.shader(uniforms), maxSampleOffset: CGSize(width: extent, height: extent))
                }()
            case .projectionReproject(let tiltX, let tiltY, let zoom):
                {
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(Float(tiltX), Float(tiltY), Float(max(0.25, zoom)), 0))
                    return .distortion(EffectShaderID.projectionReproject.shader(uniforms), maxSampleOffset: CGSize(width: size.width * 0.35, height: size.height * 0.35))
                }()
            case .curvedEdgeScroll(let edgeBand, let curlPixels):
                {
                    let curl = Float(curlPixels) * scale
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(Float(min(max(edgeBand, 0.05), 0.5)), curl, 0, 0))
                    return .distortion(EffectShaderID.curvedEdgeScrollWarp.shader(uniforms), maxSampleOffset: CGSize(width: abs(CGFloat(curl)) * 0.5, height: abs(CGFloat(curl))))
                }()
            case .embossRelief(let strength, let angle, let grayMix):
                {
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(Float(strength), Float(min(max(grayMix, 0), 1)), Float(cos(angle.radians)), Float(sin(angle.radians))))
                    return .layer(EffectShaderID.embossRelief.shader(uniforms), maxSampleOffset: CGSize(width: 1, height: 1))
                }()
            case .pixelSort(let lowThreshold, let highThreshold, let spanLength, let axis):
                {
                    let low = min(max(lowThreshold, 0), 1)
                    let high = min(max(highThreshold, low), 1)
                    let span = Float(min(max(spanLength, 1), 32)) * scale
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(Float(low), Float(high), span, 0), mode: axis.rawValue)
                    let pad = CGSize(width: axis == .horizontal ? CGFloat(span) : 0, height: axis == .vertical ? CGFloat(span) : 0)
                    return .layer(EffectShaderID.pixelSortSpans.shader(uniforms), maxSampleOffset: pad)
                }()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == WarpEffect {
    public static func warp(_ effect: WarpEffect) -> WarpEffect { effect }
}
