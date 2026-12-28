internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Relight: ComputeEffect {
    public var depth: any MTLTexture
    public var camera: Camera
    public var lamps: [Relighting_lamp]
    public var level: SIMD3<Float> = .one
    public var retained: Float = 1
    public var ambient: SIMD3<Float> = .one
    public var present: Present_light = .init()
    public var discontinuity: Float = 0.01
    public var shadowBias: Float = 0.005
    public var roughness: Float = 0.5
    public var normals: (any MTLTexture)? = nil
    public var albedo: (any MTLTexture)? = nil
    public var light: (any MTLTexture)? = nil
    public var shadowRays: Int = 1

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try textures.destination.requireExtent(of: [depth, normals, albedo, light].compactMap(\.self))
        let record = try Relighting(
            view: camera.view(of: depth), level: .init(level), retained: min(max(retained, 0), 1), ambient: .init(simd_max(ambient, .zero)), discontinuity: max(discontinuity, 0),
            shadow_bias: max(shadowBias, 0), roughness: min(max(roughness, 0), 1), lamps: 0, rays: UInt32(clamping: shadowRays))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in
            [.plan(record.plan(of: input, depth: depth, normals: normals, albedo: albedo, light: light, estimating: present, under: lamps, into: output))]
        }
    }
}
