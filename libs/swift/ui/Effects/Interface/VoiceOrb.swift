internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import MemberwiseInit
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable public struct VoiceActivity: Equatable, Sendable {
    public enum State: String, Codable, Equatable, Sendable {
        case listening
        case thinking
        case speaking
    }

    public private(set) var phase: Double
    public private(set) var level: Double
    public private(set) var bands: SIMD3<Double>
    public private(set) var mix: SIMD3<Double>

    public init(state: State = .listening, phase: Double = 0, level: Double = 0, bands: SIMD3<Double> = .zero) { (self.phase, self.level, self.bands, mix) = (phase, level, bands, state.mix) }

    public func advancing(
        by elapsed: Double, toward state: State, level target: Double, bands targetBands: SIMD3<Double>, response: Double = 0.12, restRate: Double = 0.24, levelRate: Double = 0.95,
        speechRate: Double = 0.5
    ) -> Self {
        let elapsed = elapsed.isFinite ? max(0, elapsed) : 0
        let target = min(max(0, target), 1)
        let response = max(0.001, response)
        let blend = -expm1(-elapsed / response)
        let stableRate = restRate + levelRate * target + speechRate * state.mix.z
        let transientRate = levelRate * (level - target) + speechRate * (mix.z - state.mix.z)
        var next = self
        next.phase += stableRate * elapsed + transientRate * response * blend
        next.level += (target - level) * blend
        next.bands += (targetBands - bands) * blend
        next.mix += (state.mix - mix) * blend
        return next
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct VoiceOrb: SurfaceEffect, ComputeEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Fluid: Equatable, Sendable {
        public var ribbon: EffectColor = .light(SIMD4(0.75, 0.90, 1, 1))
        public var opacity: ClosedRange<Float> = 0.68...0.96
        public var frequency: Float = 2
        public var turbulence: Float = 1
        public var emission: Float = 1
        public var ribbonGain: Float = 1
        public var haloGain: Float = 1
        public var resting: Float = 0.35
        public var haze: Float = 0.2
        public var sheet: Float = 0.18
        public var swirl: Float = 1.4
        public var depth: Float = 1.6
        public var seed: UInt32 = 71
    }

    public var activity: VoiceActivity
    public var listening: EffectColor = .stated(.cyan)
    public var thinking: EffectColor = .stated(.indigo)
    public var speaking: EffectColor = .stated(.mint)
    public var rim: EffectLength = 8
    public var fluid: Fluid = Fluid()
    public var skin: LayerMaterial? = .glass(roughness: 0.5)
    public var lighting: LayerLighting = LayerLighting(lamps: [LayerLamp(placement: .distant(toward: SIMD3(-0.48, -0.56, 1), radius: .radians(0.1)), intensity: 0.85)])

    private func parts(in frame: EffectFrame) -> [any DrawnEffect] {
        let size = frame.bounds.size
        let radius: CGFloat = max(min(size.width, size.height) / 2 - CGFloat(frame.points(rim)), frame.context.pixelLength)
        let place = CGRect(x: size.width / 2 - radius, y: size.height / 2 - radius, width: 2 * radius, height: 2 * radius)
        let ball = effect_layer_region(place, radii: RectangleCornerRadii(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius), smoothness: 0)
        let fluid = OrbFluid(orb: self)
        return skin.map { material -> [any DrawnEffect] in
            let shell = LayerBody(
                outline: .region(ball), surface: LayerSurface(profile: LayerProfile(dome: .points(radius)), material: material, backing: LayerBacking(thickness: 0), lighting: lighting))
            return [fluid, shell]
        } ?? [fluid]
    }
}

private struct OrbFluid: DrawnEffect, UnkeptEffect {
    let orb: VoiceOrb

    func draw(in frame: EffectFrame) -> EffectDraw {
        let (context, fluid, activity) = (frame.context, orb.fluid, orb.activity)
        let mix = SIMD3<Float>(activity.mix)
        let listening: SIMD4<Float> = orb.listening.sRGB(in: context) * mix.x
        let thinking: SIMD4<Float> = orb.thinking.sRGB(in: context) * mix.y
        let speaking: SIMD4<Float> = orb.speaking.sRGB(in: context) * mix.z
        let bands = SIMD3<Float>(activity.bands)
        let record = effect_orb(
            color: listening + thinking + speaking, ribbon: fluid.ribbon.sRGB(in: context), bands: .init(x: bands.x, y: bands.y, z: bands.z), level: Float(activity.level),
            opacity: SIMD2(fluid.opacity.lowerBound, fluid.opacity.upperBound), agitation: mix.y, phase: Float(activity.phase - activity.phase.rounded(.down)), rim: Float(frame.points(orb.rim)),
            frequency: fluid.frequency, turbulence: fluid.turbulence, emission: fluid.emission, ribbon_gain: fluid.ribbonGain, halo_gain: fluid.haloGain, resting: fluid.resting, haze: fluid.haze,
            sheet: fluid.sheet, swirl: fluid.swirl, depth: fluid.depth, seed: fluid.seed)
        return EffectDraw(record)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VoiceActivity.State {
    fileprivate var mix: SIMD3<Double> {
        switch self {
        case .listening: SIMD3(1, 0, 0)
        case .thinking: SIMD3(0, 1, 0)
        case .speaking: SIMD3(0, 0, 1)
        }
    }
}

extension VoiceOrb {
    public var authoredColors: [EffectColor] { [listening, thinking, speaking, fluid.ribbon] + lighting.colors }
    public var drivers: EffectDriver { lighting.drivers }

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] {
        (0..<(skin == nil ? 1 : 2)).map { index in .inline { frame in parts(in: frame)[index].inlinePass(in: frame) } }
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { parts(in: frame).flatMap { part in part.refusals(in: frame) } }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try ImageEffectChain(parts(in: frame)).encode(textures, in: frame, into: &graph)
    }
}
