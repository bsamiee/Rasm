internal import Algorithms
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

private func readingDepth(_ depth: any MTLTexture) -> FunctionConstants {
    let isDepth = depth.pixelFormat.isDepth
    return [Int(reprojection_constant_depth_buffer): .uint32(isDepth ? 1 : 0), Int(reprojection_constant_depth_picture): .uint32(isDepth ? 0 : 1)]
}

extension Camera_blur: ImageKernel {
    public static let function = "camera_motion_blur"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            (1...UInt32(metal_motion_most_tile)).contains(motion.tile) && (1...UInt32(metal_motion_most_taps)).contains(motion.taps) && motion.reach.isFinite && motion.reach >= 0
                && discontinuity.isFinite && discontinuity > 0, .parameters)
    }

    public func passes(from source: any MTLTexture, velocity: any MTLTexture, depth: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try validate(into: target)
        try ImageGPU.match([source, velocity, depth], target)
        let fastest = try maximum(of: velocity, depth: depth)
        return [
            fastest.pass, Pass(Self.function, bindings: Pass.bindings([target, source, velocity, fastest.texture, depth], buffers: [.value(self)]), library: .imaging, constants: readingDepth(depth))
        ]
    }

    fileprivate func maximum(of velocity: any MTLTexture, depth: any MTLTexture) throws(RenderingError) -> (pass: Pass, texture: any MTLTexture) {
        let side = Int(motion.tile)
        let tiles = MTLSize(width: (velocity.width - 1) / side + 1, height: (velocity.height - 1) / side + 1, depth: 1)
        let fastest = try ImageGPU.surface(velocity, width: tiles.width, height: tiles.height)
        let lanes = MTLSize(width: Int(reprojection_tile_lanes), height: 1, depth: 1)
        let pass = Pass(
            "camera_motion_maximum", bindings: Pass.bindings([fastest, velocity, depth], buffers: [.value(self)]), library: .imaging, constants: readingDepth(depth),
            grid: .threadgroups(tiles, threadsPerThreadgroup: lanes))
        return (pass, fastest)
    }
}

extension Depth_relight: ImageKernel {
    public static let function = "depth_relight"

    public func passes(
        from source: any MTLTexture, depth: any MTLTexture, normals: (any MTLTexture)? = nil, albedo: (any MTLTexture)? = nil, lamps: [Relight_lamp], into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source, depth] + [normals, albedo].compactMap(\.self), target)
        try RenderingError.require(lamps.count <= Int(relight_most_lights), .capacity(lamps.count, limit: Int(relight_most_lights)))
        var record = self
        (record.lights, record.has_normals, record.has_albedo) = (UInt32(lamps.count), normals == nil ? 0 : 1, albedo == nil ? 0 : 1)
        return [
            Pass(
                Self.function, bindings: Pass.bindings([target, source, depth, normals, albedo], buffers: [.value(record), .array(lamps.isEmpty ? [.init()] : lamps)]), library: .imaging,
                constants: readingDepth(depth))
        ]
    }
}
