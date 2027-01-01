internal import Encoding
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_difference {
    public init(within reach: UInt32, pixelsPerDegree: Float = 0, over region: shading_sample_region = .init(), encoding: shading_color_encoding = .init(), alignment: packed_float3x2 = .identity) {
        self.init(alignment: alignment, encoding: encoding, reach: reach, region: region, pixels_per_degree: pixelsPerDegree)
    }

    public func plan(from first: any MTLTexture, to second: any MTLTexture, in selection: (any MTLTexture)? = nil, motion: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_difference_plan, self, sampling: [imaging_difference_role.first: first, .second: second, .selection: selection, .motion: motion], writing: [.picture: picture])
    }

    public static func registered(
        from first: any MTLTexture, to second: any MTLTexture, within reach: UInt32 = 0, pixelsPerDegree: Float = 0, in selection: (any MTLTexture)? = nil,
        over region: shading_sample_region = .init(), encoding: shading_color_encoding = .init(), alignment: packed_float3x2 = .identity, into picture: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        let difference = Self(within: reach, pixelsPerDegree: pixelsPerDegree, over: region, encoding: encoding, alignment: alignment)
        try RenderingError.require(none: difference.refusals)
        try RenderingError.requireMatchingExtent([second], first, sampling: [picture] + [selection].compactMap(\.self))
        let motion = try first.device.texture(width: first.width, height: first.height)
        return [.plan(imaging_flow.footage.plan(from: first, to: second, forward: motion)), .plan(difference.plan(from: first, to: second, in: selection, motion: motion, into: picture))]
    }

    @discardableResult public func register(
        from first: any MTLTexture, to second: any MTLTexture, using flow: imaging_flow = .footage, in selection: (any MTLTexture)? = nil, into picture: any MTLTexture, in graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(none: refusals)
        try RenderingError.requireMatchingExtent([second], first, sampling: [picture] + [selection].compactMap(\.self))
        let result = try graph.encode(flow.plan(from: first, to: second, making: [.forward]))
        let motion = try RenderingError.require(result[imaging_flow_role.forward]?.texture, or: .unavailable(.plan))
        try graph.encode(plan(from: first, to: second, in: selection, motion: motion, into: picture))
        return motion
    }
}
