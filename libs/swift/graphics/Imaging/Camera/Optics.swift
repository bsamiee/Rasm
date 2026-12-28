@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ImageOptics: Sendable {
    public static func exposure(_ meter: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.requireDisjoint([meter], from: target)
        try RenderingError.require(target.pixelFormat == .r16Float, .pixelFormat(.r16Float))
        try RenderingError.require(target.width == 1 && target.height == 1, .parameters)
        return [ImageGPU.kernel("present_copy", into: target, reading: [meter])]
    }
}
