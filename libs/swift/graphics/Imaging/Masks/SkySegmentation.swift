public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageSampling: Sendable {
    public static func skyKey(of source: any MTLTexture, profile: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [profile])
        try RenderingError.require(profile.width >= 4 && profile.height >= 1, .parameters)
        return [ImageGPU.kernel("sky_key", into: target, reading: [source, profile])]
    }

    public static func coarseSky(from key: any MTLTexture) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        let stride = Sky_profile.coarseStride
        let coarse = try ImageGPU.surface(key, width: (key.width - 1) / stride + 1, height: (key.height - 1) / stride + 1)
        return (coarse, try coarseSky(from: key, into: coarse))
    }

    public static func coarseSky(from key: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([], target, sampling: [key])
        return [ImageGPU.kernel("sky_coarse", into: target, reading: [key])]
    }

    public static func skyMatte(of source: any MTLTexture, key: any MTLTexture, reached: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source, key], target, sampling: [reached])
        return [ImageGPU.kernel("sky_matte", into: target, reading: [source, key, reached])]
    }

    public static func refinedSky(of source: any MTLTexture, matte: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [matte])
        return [ImageGPU.kernel("sky_refine", into: target, reading: [source, matte])]
    }
}

// --- [KEYS] ----------------------------------------------------------------------------

extension Sky_profile: ImageKernel {
    public static let function = "sky_profile"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(target.width == 4 && target.height == 1 && band.isFinite && band > 0 && band <= 1, .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let grid = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: Sky_profile.threadCount, height: 1, depth: 1))
        return [try ImageGPU.pass(self, into: target, sampling: [source], grid: grid)]
    }
}

extension Sky_sweep: ImageKernel {
    public static let function = "sky_sweep"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(axis < 4 && (0...1).contains(retention), .parameters) }

    public func passes(from source: any MTLTexture, reached: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let extent = axis < 2 ? MTLSize(width: 1, height: target.height, depth: 1) : MTLSize(width: target.width, height: 1, depth: 1)
        return [try ImageGPU.pass(self, into: target, matching: [source, reached], grid: .threads(extent))]
    }
}

extension Peak_key: ImageKernel {
    public static let function = "imaging_peak_key"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(stops.isFinite && within.isFinite && within >= 0, .parameters) }

    public func passes(
        from source: any MTLTexture, finest: any MTLTexture, fine: any MTLTexture, coarse: any MTLTexture, coarsest: any MTLTexture, brightest: any MTLTexture, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, matching: [source, finest, fine, coarse, coarsest], sampling: [brightest])] }
}
