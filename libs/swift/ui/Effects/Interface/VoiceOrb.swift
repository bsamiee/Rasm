public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct VoiceActivity: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case listening
        case thinking
        case speaking
    }

    public let phase: Double
    public let level: Double
    public let bands: SIMD3<Double>
    public let mix: SIMD3<Double>

    public init(state: State = .listening, phase: Double = 0, level: Double = 0, bands: SIMD3<Double> = .zero) { self.init(phase: phase, level: level, bands: bands, mix: state.mix) }

    private init(phase: Double, level: Double, bands: SIMD3<Double>, mix: SIMD3<Double>) {
        self.phase = phase
        self.level = level
        self.bands = bands
        self.mix = mix
    }

    public func advancing(
        by elapsed: Double, toward state: State, level target: Double, bands targetBands: SIMD3<Double>, response: Double = 0.12, restRate: Double = 0.24, levelRate: Double = 0.95,
        speechRate: Double = 0.5
    ) -> Self {
        let elapsed = elapsed.isFinite ? max(0, elapsed) : 0
        let target = min(max(0, target), 1)
        let response = max(0.001, response)
        let blend = -expm1(-elapsed / response)
        let level = self.level + (target - self.level) * blend
        let bands = bands + (targetBands - bands) * blend
        let mix = mix + (state.mix - mix) * blend
        let stableRate = restRate + levelRate * target + speechRate * state.mix.z
        let transientRate = levelRate * (self.level - target) + speechRate * (self.mix.z - state.mix.z)
        let phase = phase + stableRate * elapsed + transientRate * response * blend
        return Self(phase: phase, level: level, bands: bands, mix: mix)
    }
}

@MemberwiseInit(.public) public struct VoiceOrb: SurfaceEffect, ComputeEffect {
    @MemberwiseInit(.public) public struct Fluid: Equatable, Sendable {
        public var ribbon: Color = Color(.sRGBLinear, red: 0.75, green: 0.90, blue: 1)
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
    public var listening: Color = .cyan
    public var thinking: Color = .indigo
    public var speaking: Color = .mint
    public var rim: EffectLength = 8
    public var fluid: Fluid = Fluid()
    public var skin: LayerMaterial? = .glass(roughness: 0.5)
    public var lighting: LayerLighting = LayerLighting(lamps: [LayerLamp(placement: .distant(toward: SIMD3(-0.48, -0.56, 1), radius: .radians(0.1)), intensity: 0.85)])

    private func parts(in frame: EffectFrame) -> [any DrawnEffect] {
        let size = frame.bounds.size
        let radius = max(min(size.width, size.height) / 2 - frame.points(rim), frame.context.pixelLength)
        let place = CGRect(x: size.width / 2 - radius, y: size.height / 2 - radius, width: 2 * radius, height: 2 * radius)
        let ball = SurfaceRegion(place, radii: RectangleCornerRadii(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius), smoothness: 0)
        let shell = skin.map { material in
            LayerBody(
                outline: .region(ball),
                surface: LayerSurface(profile: LayerProfile(dome: .points(radius)), material: material, backing: LayerBacking(thickness: 0), lighting: lighting))
        }
        return [OrbFluid(orb: self)] + [shell].compactMap(\.self)
    }
}

private struct OrbFluid: DrawnEffect {
    let orb: VoiceOrb

    func draw(in frame: EffectFrame) -> EffectDraw {
        let (context, fluid, activity) = (frame.context, orb.fluid, orb.activity)
        let mix = SIMD3<Float>(activity.mix)
        let listening: SIMD4<Float> = context.resolveLinearSRGB(orb.listening) * mix.x
        let thinking: SIMD4<Float> = context.resolveLinearSRGB(orb.thinking) * mix.y
        let speaking: SIMD4<Float> = context.resolveLinearSRGB(orb.speaking) * mix.z
        let bands = SIMD3<Float>(activity.bands)
        let record = effect_orb(
            color: listening + thinking + speaking, ribbon: context.resolveLinearSRGB(fluid.ribbon), bands: .init(x: bands.x, y: bands.y, z: bands.z), level: Float(activity.level),
            opacity: SIMD2(fluid.opacity.lowerBound, fluid.opacity.upperBound), agitation: mix.y, phase: Float(activity.phase - activity.phase.rounded(.down)),
            rim: Float(max(0, frame.points(orb.rim))), frequency: max(0, fluid.frequency), turbulence: max(0, fluid.turbulence), emission: max(0, fluid.emission),
            ribbon_gain: max(0, fluid.ribbonGain), halo_gain: max(0, fluid.haloGain), resting: max(0, fluid.resting), haze: max(0, fluid.haze), sheet: max(0, fluid.sheet), swirl: fluid.swirl,
            depth: max(0, fluid.depth), seed: fluid.seed)
        return EffectDraw(InterfaceMark.orb, record)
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
    public var authoredColors: Set<Color> { Set([listening, thinking, speaking, fluid.ribbon]).union(lighting.colors) }
    public var drivers: EffectDriver { lighting.drivers }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        (0..<(skin == nil ? 1 : 2)).map { index in
            .inline { bounds in
                let frame = EffectFrame(bounds: bounds, context: context, budget: budget)
                return parts(in: frame)[index].inlinePass(in: frame)
            }
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try ImageEffectChain(parts(in: frame)).encode(textures, in: frame, into: &graph)
    }
}
