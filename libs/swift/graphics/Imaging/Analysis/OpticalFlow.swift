public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_flow {
    public func plan(from first: any MTLTexture, to second: any MTLTexture, forward: (any MTLTexture)? = nil, backward: (any MTLTexture)? = nil, making: Set<imaging_flow_role> = []) -> Pass.Plan {
        Pass.Plan(unsafe imaging_flow_plan, self, size: SIMD2(first.width, first.height), sampling: [.first: first, .second: second], writing: [.forward: forward, .backward: backward], making: making)
    }
}

extension imaging_frame_between {
    public init(at moment: Float, of interval: Float, flow: imaging_flow = .footage, forward: shading_motion_field = .init(), backward: shading_motion_field = .init()) {
        self.init(flow: flow, forward: forward, backward: backward, interval: interval, moment: moment)
    }

    public func plan(between first: any MTLTexture, and second: any MTLTexture, forward: (any MTLTexture)? = nil, backward: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_frame_between_plan, self, sampling: [imaging_flow_role.first: first, .second: second, .forward: forward, .backward: backward], writing: [.picture: picture])
    }
}
