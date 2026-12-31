public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_spans {
    public func plan(
        of scene: any MTLTexture, along motion: (picture: any MTLTexture, field: shading_motion_field)? = nil, within mask: (any MTLTexture)? = nil, share: (any MTLTexture)? = nil, hold: Float = 0,
        interval: Float = 0, from origin: shading_kernel_origin = .init(), into picture: (any MTLTexture)? = nil, moves: (any MTLTexture)? = nil, stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        let reading: [imaging_sort_role: (any MTLTexture)?] = [.scene: scene, .motion: motion?.picture, .mask: mask, .share: share]
        return plan(reading, writing: [.picture: picture, .moves: moves], along: motion?.field, hold: hold, interval: interval, from: origin, stream: stream)
    }

    public func plan(moving scene: any MTLTexture, by moves: any MTLTexture, share: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        plan([.scene: scene, .moves: moves, .share: share], writing: [.picture: picture])
    }

    private func plan(
        _ reading: [imaging_sort_role: (any MTLTexture)?], writing: [imaging_sort_role: (any MTLTexture)?], along field: shading_motion_field? = nil, hold: Float = 0, interval: Float = 0,
        from origin: shading_kernel_origin = .init(), stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        unsafe Pass.Plan(imaging_sort_plan, sampling: reading, writing: writing, stream: stream) { arena in
            unsafe imaging_sort(spans: self, motion: arena.stored(field), hold: hold, interval: interval, origin: origin)
        }
    }
}
