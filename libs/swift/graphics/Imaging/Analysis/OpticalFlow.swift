public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_flow {
    public func plan(
        from first: any MTLTexture, to second: any MTLTexture, forward: (any MTLTexture)? = nil, backward: (any MTLTexture)? = nil, making: Set<imaging_flow_role> = []
    ) -> Pass.Plan {
        let writing: [imaging_flow_role: Pass.Plan.Resource?] = [.forward: forward.map { .texture($0) }, .backward: backward.map { .texture($0) }]
        return Pass.Plan(
            unsafe imaging_flow_plan, self, size: SIMD2(first.width, first.height), reading: [.first: .texture(first), .second: .texture(second)], writing: writing.compactMapValues(\.self), making: making,
            library: .imaging)
    }
}

extension imaging_frame_between {
    public init(at moment: Float, of interval: Float, flow: imaging_flow = .footage, forward: shading_motion_field = .init(), backward: shading_motion_field = .init()) {
        self.init(flow: flow, forward: forward, backward: backward, interval: interval, moment: moment)
    }

    public func plan(between first: any MTLTexture, and second: any MTLTexture, forward: (any MTLTexture)? = nil, backward: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_flow_role: Pass.Plan.Resource?] = [
            .first: .texture(first), .second: .texture(second), .forward: forward.map { .texture($0) }, .backward: backward.map { .texture($0) }
        ]
        return Pass.Plan(unsafe imaging_frame_between_plan, self, reading: reading, writing: [.picture: .texture(picture)], library: .imaging)
    }
}
