internal import Containers
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Relight: ComputeEffect {
    public var depth: FieldPicture
    public var camera: Camera
    public var lamps: [RelightingLamp]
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

    private var inputs: [FieldPicture] { [depth, normals, albedo, light, hidden, open, bounced].compactMap(\.self) + lamps.map(\.light).pictures }
    public var drivers: EffectDriver { inputs.drivers }
    public var authoredColors: [EffectColor] { inputs.authoredColors }

    private var record: imaging_relighting {
        imaging_relighting(
            view: .init(), level: .init(level), retained: retained, ambient: .init(ambient), bounce: bounce, sky: .init(sky), discontinuity: discontinuity, shadow_bias: shadowBias,
            roughness: roughness, lamps: 0, rays: UInt32(clamping: shadowRays))
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let lit = lamps.enumerated().flatMap { index, lamp in (lamp.record.refusals + lamp.light.masks.flatMap(\.record.refusals)).map { refusal in refusal.within("lamps[\(index)]") } }
        return record.refusals + present.refusals + imaging_relighting.refusals(of: Double(shadowRays), at: \.rays) + lit
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try RenderingError.require(count: lamps.count, within: 0...Int(shading_most_lamps), at: "lamps")
        try RenderingError.require(none: imaging_relighting.refusals(of: Double(shadowRays), at: \.rays))
        let measures: [imaging_relighting_role: any MTLTexture] = try graph.textures(
            of: [.depth: depth.holding(.data), .normals: normals?.holding(.data), .albedo: albedo, .light: light, .hidden: hidden?.holding(.data), .open: open?.holding(.data), .bounced: bounced],
            over: textures, in: frame)
        let (view, space) = (try camera.view(of: source), shading_color_pixel(space: frame.context.working(for: source)))
        let record = record.held.with { record in record.view = view }
        try textures.filter(in: frame, into: &graph) { input, output, graph throws(RenderingError) in
            [
                .plan(
                    try record.plan(of: input, reading: measures, estimating: present.held, under: lamps, into: [.picture: output]) { picture, _ throws(RenderingError) in
                        try graph.opened(picture, as: space, over: textures, in: frame)
                    })
            ]
        }
    }
}
