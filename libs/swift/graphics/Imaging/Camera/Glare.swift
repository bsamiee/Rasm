public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_glare {
    public init(
        _ spread: imaging_glare_spread, through air: imaging_glare_air = .clear, radian: Float = 1, above threshold: Float = 0, knee: Float = 0, tint: SIMD3<Float> = .one, dirt: Float = 0,
        opacity: Float = 0, occlusion: Float = 0, restraint: UInt32 = 0, highlights: Float = 0, from source: shading_color_encoding = .init(), to destination: shading_color_encoding = .init()
    ) {
        self.init(
            spread: spread, air: air, radian: radian, threshold: threshold, knee: knee, tint: .init(tint), dirt: dirt, opacity: opacity, occlusion: occlusion, restraint: restraint,
            highlights: highlights, stored: source, destination: destination)
    }

    public func plan(
        of scene: any MTLTexture, by causes: [imaging_glare_cause], strength: Float = 1, scale: Float = 1, from coverage: (any MTLTexture)? = nil, distance: (any MTLTexture)? = nil,
        dirt: (any MTLTexture)? = nil, spread: (any MTLTexture)? = nil, giving role: imaging_glare_role = .picture, into picture: any MTLTexture
    ) -> Pass.Plan {
        let read: [imaging_glare_role: (any MTLTexture)?] = [.scene: scene, .coverage: coverage, .distance: distance, .dirt: dirt, .spread: spread]
        return plan(by: causes, strength: strength, scale: scale, reading: read.resources, writing: [role: .texture(picture)])
    }

    public func plan(
        size: SIMD2<Int>? = nil, by causes: [imaging_glare_cause], strength: Float = 1, scale: Float = 1, reading: [imaging_glare_role: Pass.Plan.Resource?], halved halvings: Int = 0,
        from origin: shading_kernel_origin = .init(), in whole: shading_kernel_origin = .init(), writing: [imaging_glare_role: Pass.Plan.Resource] = [:], making: Set<imaging_glare_role> = []
    ) -> Pass.Plan {
        Pass.Plan(size: size, reading: reading, writing: writing, making: making, library: .imaging) { request, storage, bytes, refusal in
            causes.withUnsafeBufferPointer { causes in
                var scene = unsafe imaging_glare_scene(
                    causes: .init(first: causes.baseAddress, count: UInt32(clamping: causes.count), offset: 0), glare: self, strength: strength, size: scale, halvings: UInt32(clamping: halvings),
                    origin: origin, whole: whole)
                return unsafe imaging_glare_plan(&scene, request, storage, bytes, refusal)
            }
        }
    }
}
