public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [KEYS] ----------------------------------------------------------------------------

extension Peak_key: ImageKernel {
    public static let function = "imaging_peak_key"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(stops.isFinite && within.isFinite && within >= 0, .parameters) }

    public func passes(
        from source: any MTLTexture, finest: any MTLTexture, fine: any MTLTexture, coarse: any MTLTexture, coarsest: any MTLTexture, brightest: any MTLTexture, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, matching: [source, finest, fine, coarse, coarsest], sampling: [brightest])] }
}
