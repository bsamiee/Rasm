public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_echo {
    public var ages: [Double] {
        let pictures = delay > 0 ? 1 : min(max(Int(count), 1), Int(imaging_echo_most_pictures))
        return (1..<pictures).map { index in Double(index) * Double(spacing) }
    }

    public func plan(of picture: any MTLTexture, earlier: [any MTLTexture] = [], into shown: any MTLTexture, on stream: Pass.Plan.Stream? = nil, step: Int = 0) -> Pass.Plan {
        let bound = ([picture] + earlier).prefix(Int(imaging_echo_most_pictures)).enumerated().compactMap { index, texture in
            imaging_echo_role(rawValue: imaging_echo_role.picture.rawValue + UInt32(index)).map { role in (role, Pass.Plan.Resource.texture(texture)) }
        }
        var record = self
        record.frame = UInt32(clamping: step)
        return Pass.Plan(
            unsafe imaging_echo_plan, record, reading: Dictionary(uniqueKeysWithValues: bound).mapValues(Optional.some), writing: [.shown: .texture(shown)], stream: stream,
            step: delay > 0 ? step / Int(delay) : nil, library: .imaging)
    }
}
