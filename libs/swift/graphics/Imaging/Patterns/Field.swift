public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageField: Sendable {
    public static func normals(
        from heights: any MTLTexture, texelSizeInMeters: SIMD2<Float>, into target: any MTLTexture, slopeVariance: (any MTLTexture)? = nil, across: metal_wrap_mode_code = .clamp,
        down: metal_wrap_mode_code = .clamp
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([], target, sampling: [heights])
        try slopeVariance.map { moments throws(RenderingError) in
            try ImageGPU.match([target], moments)
            try RenderingError.requireDisjoint([heights], from: moments)
        }
        try RenderingError.require(
            [texelSizeInMeters.x, texelSizeInMeters.y].allSatisfy { $0.isNormal && $0 > 0 } && (target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float), .parameters)
        let domain = Relief_domain(texel_size: texelSizeInMeters, across: across, down: down)
        return [Pass("height_normals", bindings: Pass.bindings([target, heights, slopeVariance], buffers: [nil, .value(domain)]), library: .imaging)]
    }

    public static func normals(
        from heights: any MTLTexture, projection: (positions: any MTLTexture, charts: any MTLTexture, normals: any MTLTexture, tangents: any MTLTexture), into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        let inputs = [heights, projection.positions, projection.charts, projection.normals, projection.tangents]
        let rgba: [MTLPixelFormat] = [.rgba16Float, .rgba32Float]
        try ImageGPU.match(inputs, target)
        try RenderingError.require(([.r16Float, .r32Float] + rgba).contains(heights.pixelFormat), .pixelFormat(heights.pixelFormat))
        try RenderingError.require(projection.positions.pixelFormat == .rgba32Float, .pixelFormat(projection.positions.pixelFormat))
        try RenderingError.require(projection.charts.pixelFormat == .r32Uint, .pixelFormat(projection.charts.pixelFormat))
        switch [projection.normals, projection.tangents, target].first(where: { !rgba.contains($0.pixelFormat) }) {
        case let unsupported?: throw .unmet(.pixelFormat(unsupported.pixelFormat))
        case nil: ()
        }
        return [ImageGPU.kernel("height_normals_projected", into: target, reading: inputs)]
    }
}

public struct ImageDistanceProgram: Sendable {
    let layout: metal_field_program_parameters
    let steps: [ImageRecord]

    public init(_ instructions: [metal_field_instruction_parameters]) throws(RenderingError) {
        let limit = Int(metal_field_limit.stackDepth.rawValue)
        let nesting = Int(metal_field_limit.repeats.rawValue)
        let repeats = zip(1..., instructions).reduce((open: [Int](), peak: 0)) { state, step in
            let within = state.open.filter { $0 >= step.0 }
            let entered = [min(step.0 + (Int(exactly: step.1.second.z.rounded(.down)) ?? 0), within.last ?? .max)]
            let open = step.1.operation == .repeated ? within + entered : within
            return (open, max(state.peak, open.count))
        }
        try RenderingError.require(repeats.peak <= nesting, .capacity(repeats.peak, limit: nesting))
        let depths = instructions.reduce((depth: 0, peak: 0, valid: true)) { state, instruction in
            let (required, left): (Int, Int) =
                switch instruction.operation {
                case .empty, .ellipse, .box, .polygon, .ring, .cross, .heart, .triangle, .capsule, .picture: (0, 1)
                case .repeated: (0, 0)
                case .placed, .inverted, .banded: (1, 1)
                default: (2, 1)
                }
            let depth = state.depth + left - required
            return (
                depth, max(state.peak, depth),
                state.valid && state.depth >= required && depth <= limit && instruction.operation != .picture && instruction.operation.rawValue <= metal_distance_field_code.morph.rawValue
            )
        }
        try RenderingError.require(depths.peak <= limit, .capacity(depths.peak, limit: limit))
        try RenderingError.require(depths.valid && depths.depth == 1 && UInt32(exactly: instructions.count) != nil, .parameters)
        layout = .init(count: UInt32(instructions.count), depth: UInt32(depths.peak))
        steps = instructions.map { ImageRecord($0) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_density_picture {
    public func passes(coloring colors: ImageColorTable, glow: ImageColorTable? = nil, cover: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let sources = [matter.noise.scale_x, matter.noise.scale_y] + (matter.bend_reach == 0 ? [] : [matter.bend.scale_x, matter.bend.scale_y])
        let parameters = [
            paint.extinction.x, paint.extinction.y, paint.extinction.z, paint.shadow, paint.level, matter.bend_reach, matter.contrast, matter.bank, matter.threshold_offset, matter.lean.x,
            matter.lean.y, sun.x, sun.y, sun.z, self.cover.value, self.cover.least
        ]
        try RenderingError.require(
            colors.texture.height == 1 && glow?.texture.height ?? 1 == 1 && sources.allSatisfy { $0.isFinite && $0 > 0 } && parameters.allSatisfy(\.isFinite) && matter.contrast >= 0
                && [paint.absorbed, paint.lit, paint.risen].allSatisfy((0...1).contains) && matter.bank >= 0, .parameters)
        return [try ImageGPU.pass(self, function: "imaging_density", into: target, attaching: [(\.paint.colors, colors.texture), (\.paint.glow, glow?.texture), (\.cover.coverage, cover)])]
    }
}

extension imaging_ornament_picture: ImageKernel {
    public static let function = "imaging_ornament"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(strap.width.isFinite && strap.width >= 0 && (0...1).contains(kinds) && (0...1).contains(spread), .parameters) }

    public func passes(coloring palette: ImageColorTable, laying rows: Data, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(palette.texture.height == 1 && palette.count == 3 && rows.count >= MemoryLayout<shading_ornament_rows>.size, .parameters)
        return [try ImageGPU.pass(self, into: target, sampling: [palette.texture], buffers: [.bytes(Array(rows))])]
    }
}

extension Signal_color: ImageKernel {
    public static let function = "signal_color"

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}
