internal import Algorithms
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ReconstructionLayout
public import Rendering
internal import ShadingLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageFlow: Sendable {
    public var reach: Float
    public var matching: Optical_flow = Optical_flow(contrast: 0.02, outlier: 0.1, steps: 4)
    public var agreement: Flow_agreement = Flow_agreement(tolerance: 1, relative: 0.1)

    public func passes(from picture: any MTLTexture, to next: any MTLTexture, into target: any MTLTexture, reverse: (any MTLTexture)? = nil) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([picture, next], target)
        try requireParameters()
        let outputs =
            try reverse.map { other throws(RenderingError) in
                try ImageGPU.match([picture, next, target], other)
                return [target, other]
            } ?? [target]
        let (first, second) = (try pyramid(of: picture), try pyramid(of: next))
        let still = try ImageGPU.table([.zero], on: target.device)
        let forward = try descended(first.levels, second.levels, from: still)
        let backward = try descended(second.levels, first.levels, from: still)
        let directions = [[forward.texture, backward.texture], [backward.texture, forward.texture]]
        let agreed = zip(outputs, directions).map { output, fields in ImageGPU.kernel("flow_agreement", into: output, reading: fields, buffers: [.value(agreement)]) }
        return first.passes + second.passes + forward.passes + backward.passes + agreed
    }

    public func passes(between picture: any MTLTexture, and next: any MTLTexture, at moment: Float, into target: any MTLTexture, tile: Int = 32) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([picture, next], target)
        try RenderingError.require((0...1).contains(moment) && (1...Int(metal_motion_most_tile)).contains(tile), .parameters)
        let side = min(tile, max(target.width, target.height))
        let motion = metal_motion_blur(shutter: .init(), reach: min(reach, Float(side * Int(metal_motion_most_neighbors))), taps: 1, tile: UInt32(side), frame: 0)
        let blur = Camera_blur(depth: metal_depth_coding(scale: 1, offset: 0, empty: .infinity, reciprocal: 0), discontinuity: 1, motion: motion)
        let flat = try ImageGPU.table([.one], on: target.device)
        let (forward, backward) = (try ImageGPU.surface(target), try ImageGPU.surface(target))
        let (first, second) = (try blur.maximum(of: forward, depth: flat), try blur.maximum(of: backward, depth: flat))
        return try passes(from: picture, to: next, into: forward, reverse: backward) + [
            first.pass, second.pass,
            ImageGPU.kernel(
                "interpolated_frame", into: target, reading: [picture, next, forward, backward, first.texture, second.texture],
                buffers: [.value(Interpolated_frame(moment: moment, reach: motion.reach, tile: motion.tile))])
        ]
    }

    private func requireParameters() throws(RenderingError) {
        try RenderingError.require(
            reach.isFinite && reach >= 0 && matching.contrast > 0 && matching.contrast <= 1 && matching.outlier > 0 && matching.outlier <= 1
                && (1...UInt32(optical_flow_most_steps)).contains(matching.steps) && agreement.tolerance.isFinite && agreement.tolerance > 0 && (0...1).contains(agreement.relative), .parameters)
    }

    private func pyramid(of picture: any MTLTexture) throws(RenderingError) -> (passes: [Pass], levels: [any MTLTexture]) {
        let short = min(picture.width, picture.height)
        let most = max(1, Int.bitWidth - 3 - short.leadingZeroBitCount)
        let count = min(max(1, Int(log2(max(reach, 1)).rounded(.up))), most, ImagePyramid.slots - 1)
        let levels = try (1...count).map { level throws(RenderingError) in try ImageGPU.surface(picture, width: max(1, picture.width >> level), height: max(1, picture.height >> level)) }
        return (try ImagePyramid.passes(of: picture, into: [nil] + levels, reduction: .average), [picture] + levels)
    }

    private func descended(_ reference: [any MTLTexture], _ target: [any MTLTexture], from still: any MTLTexture) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let sweeps = reference.indices.reversed().flatMap { level in repeatElement(level, count: level == 0 ? 1 : 2) }
        let fields = try sweeps.map { level throws(RenderingError) in try ImageGPU.surface(reference[level]) }
        let passes = zip(sweeps, chain(CollectionOfOne(still), fields).adjacentPairs()).map { level, planes in
            ImageGPU.kernel("optical_flow", into: planes.1, reading: [reference[level], target[level], planes.0], buffers: [.value(matching)])
        }
        return (passes, fields[fields.count - 1])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func readingDepth(_ depth: any MTLTexture) -> FunctionConstants {
    let isDepth = depth.pixelFormat.isDepth
    return [Int(reprojection_constant_depth_buffer): .uint32(isDepth ? 1 : 0), Int(reprojection_constant_depth_picture): .uint32(isDepth ? 0 : 1)]
}

extension Frame_motion: ImageKernel {
    public static let function = "frame_motion"

    public func passes(from depth: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([depth], target)
        return [Pass(Self.function, bindings: Pass.bindings([target, depth], buffers: [.value(self)]), library: .rendering)]
    }

    public func passes(from depth: any MTLTexture, identifiers: any MTLTexture, objects: [Object_motion], into target: any MTLTexture, reactive: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([depth, identifiers, reactive], target)
        try RenderingError.require(identifiers.pixelFormat == .r32Uint, .pixelFormat(identifiers.pixelFormat))
        let count = UInt32(clamping: objects.count)
        let held = objects.isEmpty ? [Object_motion()] : objects
        let bindings = Pass.bindings([target, depth, identifiers, reactive], buffers: [.value(Self(current: current, previous: previous, objects: count)), .array(held)])
        return [Pass(Self.function, bindings: bindings, library: .rendering, constants: [Int(frame_motion_constant_objects): .bool(true)])]
    }
}

extension Object_motion {
    public init(previousFromCurrent transform: simd_float4x4, reactivity: Float = 0) {
        let rows = transform.transpose.columns
        self.init(previous_from_current: metal_packed_float4x4(rows: (rows.0, rows.1, rows.2, rows.3)), reactivity: reactivity)
    }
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
            fastest.pass, Pass(Self.function, bindings: Pass.bindings([target, source, velocity, fastest.texture, depth], buffers: [.value(self)]), library: .rendering, constants: readingDepth(depth))
        ]
    }

    fileprivate func maximum(of velocity: any MTLTexture, depth: any MTLTexture) throws(RenderingError) -> (pass: Pass, texture: any MTLTexture) {
        let side = Int(motion.tile)
        let tiles = MTLSize(width: (velocity.width - 1) / side + 1, height: (velocity.height - 1) / side + 1, depth: 1)
        let fastest = try ImageGPU.surface(velocity, width: tiles.width, height: tiles.height)
        let lanes = MTLSize(width: Int(reprojection_tile_lanes), height: 1, depth: 1)
        let pass = Pass(
            "camera_motion_maximum", bindings: Pass.bindings([fastest, velocity, depth], buffers: [.value(self)]), library: .rendering, constants: readingDepth(depth),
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
                Self.function, bindings: Pass.bindings([target, source, depth, normals, albedo], buffers: [.value(record), .array(lamps.isEmpty ? [.init()] : lamps)]), library: .rendering,
                constants: readingDepth(depth))
        ]
    }
}
