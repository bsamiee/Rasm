internal import Encoding
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_echo {
    public var ages: [Double] {
        let pictures = delay > 0 ? 1 : min(max(Int(count), 1), Int(imaging_echo_most_pictures))
        return (1..<pictures).map { index in Double(index) * Double(spacing) }
    }

    public func plan(of picture: any MTLTexture, earlier: [any MTLTexture] = [], into shown: any MTLTexture, on stream: Pass.Plan.Stream? = nil, step: Int = 0) throws(RenderingError) -> Pass.Plan {
        let bound = try imaging_echo_role.picture.numbering([picture] + earlier, limit: Int(imaging_echo_most_pictures))
        var record = self
        record.frame = try RenderingError.require(UInt32(exactly: step), or: .unmet(.parameters))
        return Pass.Plan(unsafe imaging_echo_plan, record, sampling: bound, writing: [.shown: shown], stream: stream, step: delay > 0 ? step / Int(delay) : nil)
    }
}
