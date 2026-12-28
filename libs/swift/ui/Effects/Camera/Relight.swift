internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Relight: ComputeEffect {
    public var depth: any MTLTexture
    public var camera: Camera
    public var lamps: [Relighting_lamp]
    public var level: SIMD3<Float> = .one
    public var retained: Float = 1
    public var ambient: SIMD3<Float> = .one
    public var sky: SIMD3<Float> = .zero
    public var bounce: Float = 1
    public var present: Present_light = .init()
    public var discontinuity: Float = 0.01
    public var shadowBias: Float = 0.005
    public var roughness: Float = 0.5
    public var normals: (any MTLTexture)? = nil
    public var albedo: (any MTLTexture)? = nil
    public var light: (any MTLTexture)? = nil
    public var hidden: (any MTLTexture)? = nil
    public var open: (any MTLTexture)? = nil
    public var bounced: (any MTLTexture)? = nil
    public var shadowRays: Int = 1

    private var record: Relighting {
        Relighting(
            view: .init(), level: .init(level), retained: retained, ambient: .init(ambient), bounce: bounce, sky: .init(sky), discontinuity: discontinuity, shadow_bias: shadowBias,
            roughness: roughness, lamps: 0, rays: UInt32(clamping: shadowRays))
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { record.refusals + present.refusals + lamps.flatMap(\.refusals) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let given: [relighting_role: (any MTLTexture)?] = [.depth: depth, .normals: normals, .albedo: albedo, .light: light, .hidden: hidden, .open: open, .bounced: bounced]
        let measures = given.compactMapValues(\.self)
        try textures.destination.requireExtent(of: Array(measures.values))
        let view = try camera.view(of: depth)
        let record = record.held.with { record in record.view = view }
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in
            [.plan(record.plan(of: input, reading: measures, estimating: present.held, under: lamps.map(\.held), into: [.picture: output]))]
        }
    }
}
