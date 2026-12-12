public import CoreGraphics
internal import Errors
internal import Motion
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum WarpEffect: InlineSurfaceEffect {
    public struct RippleWave: Hashable, Sendable {
        fileprivate let origin: SIMD4<Float>
        fileprivate let shape: SIMD4<Float>

        public init(origin: CGPoint = .zero, startTime: TimeInterval = 0, amplitude: CGFloat = 8, frequency: CGFloat = 0.08, speed: CGFloat = 240, decay: CGFloat = 0.015) {
            self.origin = SIMD4(SIMD4<Double>(origin.x, origin.y, startTime, 0))
            shape = SIMD4(SIMD4<Double>(amplitude, max(0.001, frequency), max(1, speed), max(0, decay)))
        }
    }

    public enum SortAxis: UInt32, CaseIterable, Sendable { case horizontal, vertical }

    public enum BrushMode: UInt32, CaseIterable, Sendable { case push, pinch, twirl }

    case ripple(waves: [RippleWave] = [RippleWave()])
    case heatVibration(amplitude: CGFloat = 4, frequency: CGFloat = 12, speed: CGFloat = 1.6, seed: UInt32 = 1)
    case waveEquation(frequency: CGFloat = 4, speed: CGFloat = 5, amplitude: CGFloat = 8, damping: CGFloat = 1.8)
    case parametricDisplacement(strength: CGFloat = 14)
    case lensWarp(k1: CGFloat = -0.18, k2: CGFloat = 0.04, p1: CGFloat = 0, p2: CGFloat = 0, k3: CGFloat = 0, zoom: CGFloat = 1)
    case projectionReproject(tiltX: CGFloat = 0, tiltY: CGFloat = 0.15, zoom: CGFloat = 1)
    case curvedEdgeScroll(edgeBand: CGFloat = 0.18, curlPixels: CGFloat = 18)
    case embossRelief(strength: CGFloat = 1.25, angle: Angle = .degrees(-45), grayMix: CGFloat = 0.4)
    case pixelSort(lowThreshold: CGFloat = 0.2, highThreshold: CGFloat = 0.85, spanLength: CGFloat = 16, axis: SortAxis = .horizontal)
    case liquify(center: UnitPoint = .center, radius: CGFloat = 64, strength: CGFloat = 0.85, mode: BrushMode = .push)
    case meshDeform(offset: CGSize = .zero, bulge: CGFloat = 0.15, twist: Angle = .degrees(12))

    public var drivers: EffectDriver {
        switch self {
        case .ripple(let waves): waves.isEmpty ? [] : .clock
        case .heatVibration(_, _, let speed, _), .waveEquation(_, let speed, _, _): speed != 0 ? .clock : []
        case .parametricDisplacement, .lensWarp, .projectionReproject, .curvedEdgeScroll, .embossRelief, .pixelSort, .meshDeform: []
        case .liquify: .drag
        }
    }

    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = budget.sampleScale
        let extent = SIMD2<Double>(size.width, size.height)
        let pointer = context.interaction
        return switch self {
        case .ripple(let waves):
            EffectShaderID.multiWaveRipple.pass(uniforms: rasm_ripple_uniforms(waves, scale: Float(scale), time: Float(context.time)), reach: { SIMD2(repeating: Double($0.peak_offset)) })
        case .heatVibration(let amplitude, let frequency, let speed, let seed):
            EffectShaderID.heatVibrationWarp.pass(SIMD4(max(0, amplitude) * scale, max(1, frequency), speed, 0), seed: seed, time: context.time, reach: { SIMD2(repeating: $0.x) })
        case .waveEquation(let frequency, let speed, let amplitude, let damping):
            EffectShaderID.waveEquationWarp.pass(SIMD4(max(1, frequency), speed, amplitude * scale, max(0, damping)), time: context.time, reach: { SIMD2(repeating: $0.z) })
        case .parametricDisplacement(let strength): EffectShaderID.parametricDisplacement.pass(SIMD4(strength * scale, 0, 0, 0), reach: { SIMD2(repeating: max(1, abs($0.x))) })
        case .lensWarp(let k1, let k2, let p1, let p2, let k3, let zoom):
            EffectShaderID.brownConradyLensWarp.pass(
                SIMD4(k1, k2, p1, p2), SIMD4(k3, max(0.25, zoom), 0, 0),
                reach: { lens in SIMD2(repeating: extent.max() * min(1, abs(lens.x) + abs(lens.y) + abs(lens.z) + abs(lens.w) + abs(k3) + abs(zoom - 1) + 0.1)) })
        case .projectionReproject(let tiltX, let tiltY, let zoom): EffectShaderID.projectionReproject.pass(SIMD4(tiltX, tiltY, max(0.25, zoom), 0), reach: { _ in extent / 2 })
        case .curvedEdgeScroll(let edgeBand, let curlPixels):
            EffectShaderID.curvedEdgeScrollWarp.pass(SIMD4(edgeBand.clamped(to: 0.05...0.5), curlPixels * scale, 0, 0), reach: { SIMD2(extent.x * 0.0075, 1) * $0.y })
        case .embossRelief(let strength, let angle, let grayMix):
            EffectShaderID.embossRelief.pass(SIMD4(strength, grayMix.clamped(to: 0...1), cos(angle.radians), sin(angle.radians)), reach: { _ in .one })
        case .pixelSort(let lowThreshold, let highThreshold, let spanLength, let axis):
            EffectShaderID.pixelSortSpans.pass(
                SIMD4(lowThreshold.clamped(to: 0...1), max(lowThreshold, highThreshold).clamped(to: 0...1), max(1, min(spanLength, 32) * scale), 0), mode: axis.rawValue,
                reach: { axis == .horizontal ? SIMD2($0.z, 0) : SIMD2(0, $0.z) })
        case .liquify(let center, let radius, let strength, let mode):
            EffectShaderID.interactiveLiquify.pass(
                SIMD4(
                    lowHalf: pointer.isActive ? SIMD2(pointer.normalizedLocation.x, pointer.normalizedLocation.y) : SIMD2(center.x, center.y),
                    highHalf: SIMD2(pointer.velocity.dx, pointer.velocity.dy) * 0.03), SIMD4(max(1, radius), strength * scale, 0, 0), mode: mode.rawValue,
                reach: { brush in SIMD2(repeating: min(extent.max(), abs(strength * scale) * max(1, radius, abs(brush.z), abs(brush.w)))) })
        case .meshDeform(let offset, let bulge, let twist):
            EffectShaderID.meshDeformWarp.pass(
                SIMD4(offset.width, offset.height, bulge * scale, twist.radians * scale),
                reach: { mesh in extent * (SIMD2(abs(mesh.x), abs(mesh.y)) + 0.2 * abs(mesh.z) + 0.28 * (1 + abs(mesh.z)) * abs(mesh.w)) })
        }
    }
}

extension rasm_ripple_uniforms {
    fileprivate init(_ waves: [WarpEffect.RippleWave], scale: Float, time: Float) {
        self.init()
        self.time = time
        count = UInt32(
            withUnsafeMutableBytes(of: &self.waves) { slots in
                unsafe slots.bindMemory(to: rasm_ripple_wave.self).update(from: waves.lazy.map { rasm_ripple_wave(origin_time: $0.origin, amp_freq_speed_decay: $0.shape * SIMD4(scale, 1, 1, 1)) })
                    .index
            })
        peak_offset = waves.prefix(Int(count)).reduce(0) { $0 + abs($1.shape.x) } * scale
    }
}
