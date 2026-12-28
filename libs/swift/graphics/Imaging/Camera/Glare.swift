public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_glare {
    public init(
        _ spread: imaging_glare_spread = .init(), through air: imaging_glare_air = .clear, radian: Float = 1, above threshold: Float = 0, knee: Float = 0, tint: SIMD3<Float> = .one, dirt: Float = 0,
        opacity: Float = 0, occlusion: Float = 0, restraint: UInt32 = 0, highlights: Float = 0, from source: shading_color_encoding = .init(), to destination: shading_color_encoding = .init()
    ) {
        self.init(
            spread: spread, air: air, radian: radian, threshold: threshold, knee: knee, tint: .init(tint), dirt: dirt, opacity: opacity, occlusion: occlusion, restraint: restraint, highlights: highlights,
            stored: source, destination: destination)
    }

    public func plan(
        of scene: any MTLTexture, by causes: [imaging_glare_cause], from coverage: (any MTLTexture)? = nil, distance: (any MTLTexture)? = nil, dirt: (any MTLTexture)? = nil,
        spread: (any MTLTexture)? = nil, far: (any MTLTexture)? = nil, halved halvings: Int = 0, from origin: metal_grid_origin = .init(), in whole: metal_grid_origin = .init(),
        giving role: imaging_glare_role = .picture, into picture: any MTLTexture
    ) -> Pass.Plan {
        let reading: [imaging_glare_role: Pass.Plan.Resource?] = [
            .scene: .texture(scene), .coverage: coverage.map { .texture($0) }, .distance: distance.map { .texture($0) }, .dirt: dirt.map { .texture($0) }, .spread: spread.map { .texture($0) },
            .far: far.map { .texture($0) }
        ]
        return Pass.Plan(reading: reading, writing: [role: .texture(picture)], library: .imaging) { request, storage, size, refusal in
            unsafe causes.withUnsafeBufferPointer { causes in
                let scene = unsafe imaging_glare_scene(
                    glare: self, causes: .init(first: causes.baseAddress, count: UInt32(clamping: causes.count), offset: 0), strength: 1, size: 1, halvings: UInt32(clamping: halvings),
                    origin: origin, whole: whole)
                return unsafe withUnsafePointer(to: scene) { scene in unsafe imaging_glare_plan(scene, request, storage, size, refusal) }
            }
        }
    }
}
