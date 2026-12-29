internal import Containers
internal import Encoding
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Relight: ComputeEffect {
    public var depth: FieldPicture
    public var camera: Camera
    public var lamps: [imaging_relighting_lamp]
    public var level: SIMD3<Float> = .one
    public var retained: Float = 1
    public var ambient: SIMD3<Float> = .one
    public var sky: SIMD3<Float> = .zero
    public var bounce: Float = 1
    public var present: imaging_present_light = .init()
    public var discontinuity: Float = 0.01
    public var shadowBias: Float = 0.005
    public var roughness: Float = 0.5
    public var normals: FieldPicture? = nil
    public var albedo: FieldPicture? = nil
    public var light: FieldPicture? = nil
    public var hidden: FieldPicture? = nil
    public var open: FieldPicture? = nil
    public var bounced: FieldPicture? = nil
    public var shadowRays: Int = 1

    public var drivers: EffectDriver { [depth, normals, albedo, light, hidden, open, bounced].compactMap(\.self).drivers }

    private var record: imaging_relighting {
        imaging_relighting(
            view: .init(), level: .init(level), retained: retained, ambient: .init(ambient), bounce: bounce, sky: .init(sky), discontinuity: discontinuity, shadow_bias: shadowBias,
            roughness: roughness, lamps: 0, rays: UInt32(clamping: shadowRays))
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { record.refusals + present.refusals + lamps.flatMap(\.refusals) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let measures: [imaging_relighting_role: any MTLTexture] = try graph.textures(
            of: [.depth: depth.holding(.data), .normals: normals?.holding(.data), .albedo: albedo, .light: light, .hidden: hidden?.holding(.data), .open: open?.holding(.data), .bounced: bounced],
            over: textures, in: frame)
        let view = try camera.view(of: source)
        let record = record.held.with { record in record.view = view }
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(record.plan(of: input, reading: measures, estimating: present.held, under: lamps.map(\.held), into: [.picture: output]))]
        }
    }
}
