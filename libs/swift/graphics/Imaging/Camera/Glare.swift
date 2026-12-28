public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_glare_air { public static let clear = Self(extinction: .init(), distance: 1, asymmetry: 0.9, scale: 1) }

extension imaging_glare {
    public init(
        _ spread: imaging_glare_spread, through air: imaging_glare_air = .clear, above threshold: Float = 0, knee: Float = 0, tint: SIMD3<Float> = .one, dirt: Float = 0, opacity: Float = 0,
        occlusion: Float = 0, restraint: UInt32 = 0, from source: shading_color_encoding = .init(), to destination: shading_color_encoding = .init()
    ) {
        self.init(
            spread: spread, air: air, threshold: threshold, knee: knee, tint: .init(tint), dirt: dirt, opacity: opacity, occlusion: occlusion, restraint: restraint, source: source,
            destination: destination)
    }

    public func plan(
        of scene: any MTLTexture, from coverage: (any MTLTexture)? = nil, distance: (any MTLTexture)? = nil, dirt: (any MTLTexture)? = nil, spread: (any MTLTexture)? = nil,
        into picture: any MTLTexture
    ) -> Pass.Plan {
        let reading: [imaging_glare_role: Pass.Plan.Resource?] = [
            .scene: .texture(scene), .coverage: coverage.map { .texture($0) }, .distance: distance.map { .texture($0) }, .dirt: dirt.map { .texture($0) }, .spread: spread.map { .texture($0) }
        ]
        return Pass.Plan(imaging_glare_plan, self, reading: reading, writing: [.picture: .texture(picture)], library: .imaging)
    }

    public func selection(of scene: any MTLTexture, from coverage: (any MTLTexture)? = nil, distance: (any MTLTexture)? = nil, into source: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_glare_role: Pass.Plan.Resource?] = [.scene: .texture(scene), .coverage: coverage.map { .texture($0) }, .distance: distance.map { .texture($0) }]
        return Pass.Plan(imaging_glare_plan, self, reading: reading, writing: [.source: .texture(source)], library: .imaging)
    }
}
