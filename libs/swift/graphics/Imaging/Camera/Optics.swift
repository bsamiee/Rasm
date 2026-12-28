public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension metal_iris_parameters {
    fileprivate var isUsable: Bool { circumradius.isFinite && circumradius > 0 && squeeze.isFinite && squeeze > 0 && blades <= iris_most_blades }
}

extension Lens_pupil {
    fileprivate var isUsable: Bool { iris.isUsable && axial_color.isFinite && spherical.isFinite && coma.isFinite && astigmatism.isFinite && (0...1).contains(barrel) && swirl.isFinite }
}

public enum ImageOptics: Sendable {
    public static func glareSource(_ picture: any MTLTexture, into target: any MTLTexture, settings: Glare_source, coverage: (any MTLTexture)? = nil) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([picture] + [coverage].compactMap(\.self), target)
        return [ImageGPU.kernel("glare_source", into: target, reading: [picture, coverage], buffers: [.value(settings)])]
    }

    public static func glareJoin(
        _ picture: any MTLTexture, spread: any MTLTexture, into target: any MTLTexture, settings: Glare_join, tint: SIMD4<Float> = .one, source: (any MTLTexture)? = nil,
        green: (any MTLTexture)? = nil, blue: (any MTLTexture)? = nil
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([picture, spread] + [source, green, blue].compactMap(\.self), target)
        try RenderingError.require(settings.core == 0 || source != nil, .requiredInput)
        return [ImageGPU.kernel("glare_join", into: target, reading: [picture, spread, source, green, blue], buffers: [.value(settings), .value(tint)])]
    }

    public static func exposure(_ meter: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.requireDisjoint([meter], from: target)
        try RenderingError.require(target.pixelFormat == .r16Float, .pixelFormat(.r16Float))
        try RenderingError.require(target.width == 1 && target.height == 1, .parameters)
        return [ImageGPU.kernel("present_copy", into: target, reading: [meter])]
    }
}

// --- [POINT_SPREADS] -------------------------------------------------------------------

extension Eye_spread: ImageKernel {
    public static let function = "eye_spread"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(degrees_per_pixel.isFinite && degrees_per_pixel > 0 && block.width > 0 && block.height > 0, .parameters)
    }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}

extension Defocus_spread: ImageKernel {
    public static let function = "defocus_spread"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(pupil.isUsable && block.width > 0 && block.height > 0 && (0..<4).allSatisfy { radii[$0].isFinite && radii[$0] >= 0 }, .parameters)
    }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}

extension Diffraction_spread: ImageKernel {
    public static let function = "diffraction_spread"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(iris.isUsable && radius.isFinite && radius > 0 && (0...1).contains(dispersion) && block.width > 0 && block.height > 0, .parameters)
    }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}
