internal import Containers
internal import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
public import Rendering
public import SwiftUI
internal import simd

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

extension VoiceActivity.State {
    fileprivate var mix: SIMD3<Double> {
        switch self {
        case .listening: SIMD3(1, 0, 0)
        case .thinking: SIMD3(0, 1, 0)
        case .speaking: SIMD3(0, 0, 1)
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct VoiceOrb: SurfaceEffect, ComputeEffect {
    public var activity: VoiceActivity
    public var listening: EffectColor = .stated(.cyan)
    public var thinking: EffectColor = .stated(.indigo)
    public var speaking: EffectColor = .stated(.mint)
    public var rim: EffectLength = 8
    public var ribbon: EffectColor = .light(SIMD4(0.75, 0.90, 1, 1))
    public var fluid: effect_orb = .voice
    public var skin: LayerMaterial? = .glass(roughness: 0.5)
    public var lighting: LayerLighting = LayerLighting(lamps: [LayerLamp(placement: .distant(toward: SIMD3(-0.48, -0.56, 1), radius: .radians(0.1)), intensity: 0.85)])

    private func parts(in frame: EffectFrame) -> [any DrawnEffect] {
        let size = frame.bounds.size
        let radius: CGFloat = max(min(size.width, size.height) / 2 - CGFloat(frame.points(rim)), frame.pixelSize.width)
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

extension VoiceOrb {
    public var authoredColors: [EffectColor] { [listening, thinking, speaking, ribbon] + (skin.map { skin in [skin.color].compactMap(\.self) + lighting.colors } ?? []) }
    public var drivers: EffectDriver { skin == nil ? [] : lighting.drivers }

    public func passes(in frame: EffectFrame) -> [EffectPass] { [.draws(parts(in: frame).flatMap { part in part.draws(in: frame) })] }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { parts(in: frame).flatMap { part in part.refusals(in: frame) } }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try ImageEffectChain(parts(in: frame)).encode(textures, in: frame, into: &graph)
    }
}

private struct OrbFluid: DrawnEffect, UnkeptEffect {
    let orb: VoiceOrb

    func draw(in frame: EffectFrame) -> EffectDraw {
        let (context, activity) = (frame.context, orb.activity)
        let mix = SIMD3<Float>(activity.mix)
        let listening: SIMD4<Float> = orb.listening.sRGB(in: context) * mix.x
        let thinking: SIMD4<Float> = orb.thinking.sRGB(in: context) * mix.y
        let speaking: SIMD4<Float> = orb.speaking.sRGB(in: context) * mix.z
        let bands = SIMD3<Float>(activity.bands)
        return EffectDraw(
            orb.fluid.with { fluid in
                (fluid.color, fluid.ribbon, fluid.rim) = (listening + thinking + speaking, orb.ribbon.sRGB(in: context), Float(frame.points(orb.rim)))
                (fluid.bands, fluid.level) = (packed_float3(bands), Float(activity.level))
                (fluid.agitation, fluid.phase) = (mix.y, Float(simd_fract(activity.phase)))
            })
    }
}
