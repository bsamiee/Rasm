internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Interface
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum WarpFunction: String, EffectFunction {
    case heatHaze = "heat_haze"
    case lens = "lens_warp"
    case projection = "projection_warp"
    case edgeCurl = "edge_curl"
    case push = "liquify_push"
    case pinch = "liquify_pinch"
    case twirl = "liquify_twirl"
    case wave = "wave_warp"
    case mesh = "mesh_warp"
    case ripple
    case displacement
    case emboss
    case pixelSort = "pixel_sort"

    var usage: Shader.UsageType { .layerEffect }

    var moves: Bool {
        switch self {
        case .heatHaze, .lens, .projection, .edgeCurl, .push, .pinch, .twirl, .wave, .mesh: true
        case .ripple, .displacement, .emboss, .pixelSort: false
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum WarpEffect: DrawnEffect, FiniteSurfaceEffect {
    internal static let rippleCapacity = Int(shader_ripple_capacity)

    public struct RippleWave: Hashable, Sendable {
        fileprivate let origin: SIMD2<Float>
        fileprivate let start: Double
        fileprivate let amplitude: Float
        fileprivate let frequency: Float
        fileprivate let speed: Float
        fileprivate let decay: Float
        fileprivate let damping: Double
        fileprivate let crest: Float?
        let lifetime: Range<Double>?

        public init(
            origin: CGPoint = .zero, startTime: TimeInterval = 0, amplitude: CGFloat = 8, frequency: CGFloat = 0.08, speed: CGFloat = 240, decay: CGFloat = 0.015, damping: Double = 0.9,
            crest: CGFloat? = nil, minimumDisplacement: CGFloat = 1 / 256
        ) {
            self.origin = SIMD2(Float(origin.x), Float(origin.y))
            start = startTime
            self.amplitude = Float(amplitude)
            self.frequency = Float(max(0.001, frequency))
            self.speed = Float(max(1, speed))
            self.decay = Float(max(0, decay))
            self.damping = damping
            self.crest = crest.map { min(1, max(0, Float($0))) }
            let end = startTime + log(Double(abs(self.amplitude)) / minimumDisplacement) / damping
            lifetime =
                startTime.isFinite && end.isFinite && end > startTime && damping > 0 && self.origin.x.isFinite && self.origin.y.isFinite && self.frequency.isFinite && self.speed.isFinite
                    && self.decay.isFinite ? startTime..<end : nil
        }
    }

    public enum SortAxis: CaseIterable, Sendable {
        case horizontal
        case vertical
    }

    public enum BrushMode: CaseIterable, Sendable {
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
        case .heatVibration, .waveEquation, .parametricDisplacement, .lensWarp, .projectionReproject, .curvedEdgeScroll, .embossRelief, .pixelSort, .liquify, .meshDeform: nil
        }
    }

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let extent = SIMD2(Float(size.width), Float(size.height))
        switch self {
        case .ripple(let waves):
            let live = Self.active(waves, scale: scale, time: context.time)
            return Self.drawn(.ripple, RippleRecord(live), reach: SIMD2(repeating: live.reduce(0) { total, wave in total + abs(wave.amplitude) }))
        case .heatVibration(let amplitude, let frequency, let speed, let seed):
            let record = HeatHazeRecord(amplitude: Float(max(0, amplitude)) * scale, frequency: Float(max(1, frequency)), rise: Float(context.time * speed), seed: seed)
            return Self.drawn(.heatHaze, record, reach: SIMD2(repeating: record.amplitude))
        case .waveEquation(let frequency, let speed, let amplitude, let damping):
            let record = WaveWarpRecord(frequency: Float(max(1, frequency)), phase: Float(context.time * speed), amplitude: Float(amplitude) * scale, damping: Float(max(0, damping)))
            return Self.drawn(.wave, record, reach: SIMD2(repeating: abs(record.amplitude)))
        case .parametricDisplacement(let strength):
            let record = DisplacementRecord(strength: Float(strength) * scale)
            return Self.drawn(.displacement, record, reach: SIMD2(repeating: max(1, abs(record.strength))))
        case .lensWarp(let k1, let k2, let p1, let p2, let k3, let zoom):
            let record = LensWarpRecord(k1: Float(k1), k2: Float(k2), k3: Float(k3), p1: Float(p1), p2: Float(p2), zoom: Float(max(0.25, zoom)))
            let polynomial = abs(record.k1) + abs(record.k2) + abs(record.k3) + 3 * hypot(record.p1, record.p2)
            let radial = 0.5 * hypot(extent.x, extent.y) * polynomial * record.zoom
            return Self.drawn(.lens, record, reach: extent * (0.5 * abs(record.zoom - 1)) + radial)
        case .projectionReproject(let tiltX, let tiltY, let zoom):
            let record = ProjectionWarpRecord(tilt: SIMD2(Float(tiltX), Float(tiltY)), zoom: Float(max(0.25, zoom)))
            let tilt = 0.5 * (abs(record.tilt.x) + abs(record.tilt.y))
            let reach = max(abs(1 / (max(0.2, 1 - tilt) * record.zoom) - 1), abs(1 / ((1 + tilt) * record.zoom) - 1))
            return Self.drawn(.projection, record, reach: extent * (0.5 * reach))
        case .curvedEdgeScroll(let edgeBand, let curlPixels):
            let record = EdgeCurlRecord(band: Float(min(max(edgeBand, 0.05), 0.5)), curl: Float(curlPixels) * scale)
            return Self.drawn(.edgeCurl, record, reach: SIMD2(extent.x * 0.0075, 1) * abs(record.curl))
        case .embossRelief(let strength, let angle, let grayMix):
            let record = EmbossRecord(facing: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), strength: Float(strength), gray: Float(min(max(grayMix, 0), 1)))
            return Self.drawn(.emboss, record, reach: SIMD2(repeating: 1))
        case .pixelSort(let lowThreshold, let highThreshold, let spanLength, let axis):
            let direction: SIMD2<Float> = axis == .horizontal ? SIMD2(1, 0) : SIMD2(0, 1)
            let record = PixelSortRecord(
                axis: direction, low: Float(min(max(lowThreshold, 0), 1)), high: Float(min(max(lowThreshold, highThreshold, 0), 1)), pitch: max(1, Float(min(spanLength, 32)) * scale))
            return Self.drawn(.pixelSort, record, reach: direction * record.pitch)
        case .liquify(let center, let radius, let strength, let mode): return Self.liquify(center: center, radius: radius, strength: strength, mode: mode, scale: scale, pointer: context.interaction)
        case .meshDeform(let offset, let bulge, let twist):
            let record = MeshWarpRecord(offset: SIMD2(Float(offset.width), Float(offset.height)), bulge: Float(bulge) * scale, twist: Float(twist.radians) * scale)
            let turned = Float(2).squareRoot() * sin(min(abs(record.twist), .pi) * 0.5)
            let expansion = abs(record.bulge) * 0.5 + turned * (1 + abs(record.bulge))
            return Self.drawn(.mesh, record, reach: extent * (SIMD2(abs(record.offset.x), abs(record.offset.y)) + expansion))
        }
    }

    private static func drawn(_ function: WarpFunction, _ record: some BitwiseCopyable, reach: SIMD2<Float>) -> EffectDraw {
        EffectDraw(function, record, reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
    }

    private static func liquify(center: UnitPoint, radius: CGFloat, strength: CGFloat, mode: BrushMode, scale: Float, pointer: SurfaceInteraction) -> EffectDraw {
        let location = pointer.isActive ? pointer.normalizedLocation : CGPoint(x: center.x, y: center.y)
        let velocity = SIMD2(Float(pointer.velocity.dx), Float(pointer.velocity.dy))
        let record = LiquifyRecord(center: SIMD2(Float(location.x), Float(location.y)), motion: velocity * 0.03, radius: Float(max(1, radius)), strength: Float(strength) * scale)
        let gain = abs(record.strength)
        let (function, reach): (WarpFunction, SIMD2<Float>) =
            switch mode {
            case .push: (.push, simd_abs(record.motion) * gain)
            case .pinch: (.pinch, SIMD2(repeating: 2 * record.radius * gain / 27))
            case .twirl: (.twirl, SIMD2(repeating: record.radius * min(2, 4 * gain / 27)))
            }
        return drawn(function, record, reach: reach)
    }

    private static func active(_ waves: [RippleWave], scale: Float, time: Double) -> [RippleWaveRecord] {
        let live = waves.filter { $0.lifetime?.contains(time) == true }
        return live.max(count: Self.rippleCapacity) { lhs, rhs in lhs.start < rhs.start }.map { wave in
            let elapsed = time - wave.start
            let attenuation = Float(exp(-elapsed * wave.damping))
            let crest = wave.crest ?? min(1, abs(wave.amplitude) * scale / 32)
            return RippleWaveRecord(
                origin: wave.origin, elapsed: Float(elapsed), crest: crest * attenuation, amplitude: wave.amplitude * scale * attenuation, frequency: wave.frequency, speed: wave.speed,
                decay: wave.decay)
        }
    }
}

extension RippleRecord {
    fileprivate init(_ waves: [RippleWaveRecord]) {
        let still = RippleWaveRecord()
        let held: (Int) -> RippleWaveRecord = { index in index < waves.count ? waves[index] : still }
        self.init(waves: (held(0), held(1), held(2), held(3), held(4), held(5), held(6), held(7)), count: UInt32(waves.count))
    }
}
