public import CoreGraphics
internal import EffectsLayout
internal import Interface
public import SwiftUI
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public enum WarpEffect: InlineSurfaceEffect, FiniteSurfaceEffect {
    public struct RippleWave: Hashable, Sendable {
        fileprivate let origin: SIMD2<Float>
        fileprivate let start: Double
        fileprivate let shape: SIMD4<Float>
        fileprivate let damping: Double
        fileprivate let crest: Float?
        let lifetime: Range<Double>?

        /// Speed and spatial decay are measured in points per second and inverse points. Damping is per second.
        public init(
            origin: CGPoint = .zero, startTime: TimeInterval = 0, amplitude: CGFloat = 8, frequency: CGFloat = 0.08, speed: CGFloat = 240, decay: CGFloat = 0.015, damping: Double = 0.9,
            crest: CGFloat? = nil, minimumDisplacement: CGFloat = 1 / 256
        ) {
            self.origin = SIMD2(Float(origin.x), Float(origin.y))
            start = startTime
            shape = SIMD4(SIMD4<Double>(amplitude, max(0.001, frequency), max(1, speed), max(0, decay)))
            self.damping = damping
            self.crest = crest.map { min(1, max(0, Float($0))) }
            let end = startTime + log(Double(abs(shape.x)) / minimumDisplacement) / damping
            lifetime =
                startTime.isFinite && end.isFinite && end > startTime && damping > 0 && self.origin.x.isFinite && self.origin.y.isFinite && shape.y.isFinite && shape.z.isFinite && shape.w.isFinite
                ? startTime..<end : nil
        }
    }

    static let rippleCapacity = MemoryLayout.size(ofValue: RippleUniforms().waves) / MemoryLayout<EffectsLayout::RippleWave>.stride

    public enum SortAxis: UInt32, CaseIterable, Sendable {
        case horizontal
        case vertical
    }

    public enum BrushMode: UInt32, CaseIterable, Sendable {
        case push
        case pinch
        case twirl
    }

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

    internal func animationWindows(in _: CGSize, budget _: EffectBudget) -> [Range<Double>]? {
        switch self {
        case .ripple(let waves): waves.compactMap(\.lifetime)
        default: nil
        }
    }

    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = budget.sampleScale
        let extent = SIMD2<Double>(size.width, size.height)
        let pointer = context.interaction
        return switch self {
        case .ripple(let waves):
            EffectShaderID.multiWaveRipple.pass(uniforms: RippleUniforms(waves, scale: Float(scale), time: context.time), reach: { parameters in SIMD2(repeating: Double(parameters.peakOffset)) })
        case .heatVibration(let amplitude, let frequency, let speed, let seed):
            EffectShaderID.heatVibrationWarp.pass(
                SIMD4(max(0, amplitude) * scale, max(1, frequency), speed, 0), seed: seed, time: context.time, reach: { parameters in SIMD2(repeating: parameters.x) })
        case .waveEquation(let frequency, let speed, let amplitude, let damping):
            EffectShaderID.waveEquationWarp.pass(SIMD4(max(1, frequency), speed, amplitude * scale, max(0, damping)), time: context.time, reach: { parameters in SIMD2(repeating: parameters.z) })
        case .parametricDisplacement(let strength): EffectShaderID.parametricDisplacement.pass(SIMD4(strength * scale, 0, 0, 0), reach: { parameters in SIMD2(repeating: max(1, abs(parameters.x))) })
        case .lensWarp(let k1, let k2, let p1, let p2, let k3, let zoom):
            {
                let magnification = max(0.25, zoom)
                let polynomial = abs(k1) + abs(k2) + abs(k3) + 3 * hypot(p1, p2)
                let radial = 0.5 * hypot(extent.x, extent.y) * polynomial * magnification
                return EffectShaderID.brownConradyLensWarp.pass(SIMD4(k1, k2, p1, p2), SIMD4(k3, magnification, 0, 0)) { _ in extent * (0.5 * abs(magnification - 1)) + radial }
            }()
        case .projectionReproject(let tiltX, let tiltY, let zoom):
            {
                let magnification = max(0.25, zoom)
                let tilt = 0.5 * (abs(tiltX) + abs(tiltY))
                let closest = max(0.2, 1 - tilt)
                let furthest = 1 + tilt
                let reach = max(abs(1 / (closest * magnification) - 1), abs(1 / (furthest * magnification) - 1))
                return EffectShaderID.projectionReproject.pass(SIMD4(tiltX, tiltY, magnification, 0)) { _ in extent * (0.5 * reach) }
            }()
        case .curvedEdgeScroll(let edgeBand, let curlPixels):
            EffectShaderID.curvedEdgeScrollWarp.pass(SIMD4(simd_clamp(edgeBand, 0.05, 0.5), curlPixels * scale, 0, 0), reach: { parameters in SIMD2(extent.x * 0.0075, 1) * parameters.y })
        case .embossRelief(let strength, let angle, let grayMix):
            EffectShaderID.embossRelief.pass(SIMD4(strength, simd_clamp(grayMix, 0, 1), cos(angle.radians), sin(angle.radians)), reach: { _ in .one })
        case .pixelSort(let lowThreshold, let highThreshold, let spanLength, let axis):
            EffectShaderID.pixelSortSpans.pass(
                SIMD4(simd_clamp(lowThreshold, 0, 1), simd_clamp(max(lowThreshold, highThreshold), 0, 1), max(1, min(spanLength, 32) * scale), 0), mode: axis.rawValue,
                reach: { parameters in axis == .horizontal ? SIMD2(parameters.z, 0) : SIMD2(0, parameters.z) })
        case .liquify(let center, let radius, let strength, let mode): Self.liquify(center: center, radius: radius, strength: strength * scale, mode: mode, pointer: pointer)
        case .meshDeform(let offset, let bulge, let twist):
            EffectShaderID.meshDeformWarp.pass(
                SIMD4(offset.width, offset.height, bulge * scale, twist.radians * scale),
                reach: { (mesh: SIMD4<Double>) -> SIMD2<Double> in
                    let offset = simd_abs(mesh)
                    let rotation: Double = 2.0.squareRoot() * sin(min(offset.w, .pi) * 0.5)
                    let expansion = offset.z * 0.5 + rotation * (1 + offset.z)
                    let reach: SIMD2<Double> = offset.lowHalf + expansion
                    return extent * reach
                })
        }
    }

    private static func liquify(center: UnitPoint, radius: CGFloat, strength: Double, mode: BrushMode, pointer: SurfaceInteraction) -> InlinePass {
        let location = pointer.isActive ? pointer.normalizedLocation : CGPoint(x: center.x, y: center.y)
        let motion = SIMD2<Float>(Float(pointer.velocity.dx * 0.03), Float(pointer.velocity.dy * 0.03))
        let brush = SIMD4(Float(max(1, radius)), Float(strength), 0, 0)
        let gain = Double(abs(brush.y))
        let width = Double(brush.x)
        let reach: SIMD2<Double> =
            switch mode {
            case .push: SIMD2<Double>(motion) * gain
            case .pinch: SIMD2(repeating: 2 * width * gain / 27)
            case .twirl: SIMD2(repeating: width * min(2, 4 * gain / 27))
            }
        let uniforms = EffectUniforms.make(params0: SIMD4(Float(location.x), Float(location.y), motion.x, motion.y), params1: brush, mode: mode.rawValue)
        return EffectShaderID.interactiveLiquify.pass(EffectShaderID.interactiveLiquify.shader(uniforms), reach: reach)
    }
}

extension RippleUniforms {
    fileprivate init(_ waves: [WarpEffect.RippleWave], scale: Float, time: Double) {
        self.init()
        let live = waves.filter { $0.lifetime?.contains(time) == true }
        let capacity = WarpEffect.rippleCapacity
        let active = (live.count > capacity ? live.sorted { lhs, rhs in lhs.start > rhs.start } : live).prefix(capacity).map { wave in
            let elapsed = time - wave.start
            let attenuation = Float(exp(-elapsed * wave.damping))
            let crest = wave.crest ?? min(1, abs(wave.shape.x) * scale / 32)
            return EffectsLayout::RippleWave(
                originTimeCrest: SIMD4(wave.origin.x, wave.origin.y, Float(elapsed), crest * attenuation), ampFreqSpeedDecay: wave.shape * SIMD4(scale * attenuation, 1, 1, 1))
        }
        count = UInt32(withUnsafeMutableBytes(of: &self.waves) { slots in unsafe slots.bindMemory(to: EffectsLayout::RippleWave.self).update(from: active).index })
        peakOffset = active.reduce(0) { total, wave in total + abs(wave.ampFreqSpeedDecay.x) }
    }
}
