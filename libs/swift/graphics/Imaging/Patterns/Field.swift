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
            try ImageGPU.requireDisjoint([heights], from: moments)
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

    public static func cornerColors(_ colors: ImageColorTable, ease: Float = 1, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(colors.texture.height == 1 && colors.count == 4 && (0...1).contains(ease), .parameters)
        return [ImageGPU.kernel("corner_colors", into: target, reading: [colors.texture], buffers: [.value(ease)])]
    }
}

public struct ImageRamp: Sendable {
    public enum Pattern: Sendable {
        case gradient(Ramp_gradient)
        case stripes(Stripe_layer, profile: metal_wave_profile_code)
    }

    public var colors: ImageColorTable
    public var pattern: Pattern
    public var offset: Float
    public var duty: Float

    public init(_ colors: ImageColorTable, pattern: Pattern, offset: Float = 0, duty: Float = 0.5) {
        self.colors = colors
        self.pattern = pattern
        self.offset = offset
        self.duty = duty
    }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(colors.texture.height == 1 && offset.isFinite && (0...1).contains(duty), .parameters)
        let (name, profile, parameters): (String, metal_wave_profile_code, Pass.Argument) =
            switch pattern {
            case .gradient(let settings) where settings.extent.x > 0 && settings.extent.y > 0: ("ramp_gradient", .sawtooth, .value(settings))
            case .stripes(let settings, let profile) where settings.wavelength.isFinite && settings.wavelength > 0 && (0...1).contains(settings.radial): ("stripe_layer", profile, .value(settings))
            case .gradient, .stripes: throw .unmet(.parameters)
            }
        let groupsPerRow = 8
        let blockRows = 8
        let binsPerRow = 64
        let bins = try ImageGPU.surface(target, width: binsPerRow, height: groupsPerRow * blockRows)
        let within = try ImageGPU.surface(bins)
        let totals = try ImageGPU.surface(target, width: groupsPerRow, height: blockRows)
        let groups = try ImageGPU.surface(totals)
        let describe = Ramp_bins(profile: profile, offset: offset, duty: duty)
        return [
            ImageGPU.kernel("ramp_bins", into: bins, reading: [colors.texture], buffers: [.value(describe)]), Self.scan(bins, into: within, inclusive: false),
            ImageGPU.kernel("ramp_totals", into: totals, reading: [bins, within]), Self.scan(totals, into: groups, inclusive: true),
            ImageGPU.kernel(name, into: target, reading: [bins, within, totals, groups], buffers: [parameters])
        ]
    }

    private static func scan(_ source: any MTLTexture, into target: any MTLTexture, inclusive: Bool) -> Pass {
        let extent = MTLSize(width: source.width, height: source.height, depth: 1)
        let row = MTLSize(width: source.width, height: 1, depth: 1)
        return ImageGPU.kernel("image_row_prefix", into: target, reading: [source], buffers: [.value(UInt32(inclusive ? 1 : 0))], grid: .threads(extent, threadsPerThreadgroup: row))
    }
}

public struct ImageDistanceProgram: Sendable {
    let layout: metal_field_program_parameters
    let steps: [ImageRecord]

    public init(_ instructions: [metal_field_instruction_parameters]) throws(RenderingError) {
        let limit = Int(metal_field_limit.stackDepth.rawValue)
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

    public func distances(into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let program = ImageRecord(layout, prefixed: false, followedBy: steps)
        let data = try target.device.buffer(copying: program.bytes.span)
        return [ImageGPU.kernel("distance", into: target, buffers: [.buffer(data)])]
    }

    public func focus(feather: Float, power: Int32, cap: Float, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(feather.isFinite && feather > 0 && power > 0 && cap.isFinite && cap >= 0, .parameters)
        let record = metal_focus_parameters(program: layout, feather: feather, power: power, cap: cap)
        let program = ImageRecord(record, prefixed: false, followedBy: steps)
        let data = try target.device.buffer(copying: program.bytes.span)
        return [ImageGPU.kernel("focus", into: target, buffers: [.buffer(data)])]
    }

    public func copies(
        _ elements: metal_scatter_parameters, colors: ImageColorTable, style: Shape_layer, radius: Float, into target: any MTLTexture, turn: Float = 0, sizeSpread: Float = 0, thinness: Float = 0.04,
        density: (any MTLTexture)? = nil, size: (any MTLTexture)? = nil, gain: (any MTLTexture)? = nil
    ) throws(RenderingError) -> [Pass] {
        let reads = [density, size, gain].compactMap(\.self)
        try ImageGPU.requireDisjoint(reads, from: target)
        let numbers = [elements.density, elements.size, elements.gain]
        try RenderingError.require(
            (1...2).contains(colors.count) && colors.texture.height == 1 && radius.isFinite && radius > 0 && (0...1).contains(sizeSpread) && turn.isFinite && style.band > 0
                && elements.spacing.isFinite && elements.spacing > 0 && (1...32).contains(elements.levels) && (0...1).contains(elements.evenness)
                && numbers.allSatisfy { $0.value.isFinite && $0.least.isFinite }, .parameters)
        let program = ImageRecord(
            Shape_copies(elements: elements, style: style, program: layout, radius: radius, turn: turn, size_spread: sizeSpread, thinness: min(max(thinness, 0), 1), reserved: 0),
            attaching: [(\.elements.density.coverage, density), (\.elements.size.coverage, size), (\.elements.gain.coverage, gain)], prefixed: false, followedBy: steps)
        let data = try target.device.buffer(copying: program.bytes.span)
        return [ImageGPU.kernel("shape_copies", into: target, reading: [colors.texture], buffers: [.buffer(data)], indirectReads: reads)]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ImageShapeLayer: Sendable {
    public static func paint(_ distances: any MTLTexture, colors: ImageColorTable, settings: Shape_layer, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([distances], target)
        try RenderingError.require((1...2).contains(colors.count) && colors.texture.height == 1 && settings.band > 0 && settings.outline_width >= 0, .parameters)
        return [ImageGPU.kernel("shape_layer", into: target, reading: [distances, colors.texture], buffers: [.value(settings)])]
    }

    public static func bolt(_ path: Bolt_path, field: Bolt_field, branches: Int, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let levels = Int(Bolt_limit.bolt_limit_levels.rawValue)
        try RenderingError.require(
            (0..<1 << levels).contains(branches) && (0...Int32(levels)).contains(path.depth) && path.length.isFinite && path.length >= 0 && path.thickness.isFinite && path.thickness >= 0
                && path.displacement.isFinite && path.displacement >= 0 && path.reach.isFinite && path.reach >= 0 && path.taper.isFinite && path.taper >= 0 && path.spread.isFinite
                && (0...1).contains(path.chance) && (0...1).contains(path.roughness) && field.reach.isFinite && field.reach >= 0 && field.gain.isFinite && field.gain >= 0, .parameters)
        let paths = try ImageGPU.surface(target, width: (1 << levels) + 1, height: branches + 1)
        return [ImageGPU.kernel("bolt_path", into: paths, buffers: [.value(path)]), ImageGPU.kernel("bolt_field", into: target, reading: [paths], buffers: [.value(field)])]
    }
}

// --- [FIELDS] --------------------------------------------------------------------------

extension metal_noise_parameters: ImageKernel {
    public static let function = "noise"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            source.scale_x.isFinite && source.scale_x > 0 && source.scale_y.isFinite && source.scale_y > 0 && (1...4).contains(source.dimensions)
                && (fourth_coordinate == 0 || source.dimensions == 4 && source.basis != .magic && fourth_coordinate.isFinite), .parameters)
    }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}

extension metal_normals_parameters: ImageKernel {
    public static let function = "normals"

    public init(seed: metal_seed_parameters, lines: Int32? = nil) { self.init(seed: seed, has_lines: lines == nil ? 0 : 1, lines: lines ?? 0) }

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(has_lines == 0 || lines > 0, .parameters) }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}

extension metal_tiled_parameters: ImageKernel {
    public static let function = "tiled"

    public init(frame: metal_packed_float3x2, seed: metal_seed_parameters? = nil) { self.init(tile: .init(), frame: frame, has_seed: seed == nil ? 0 : 1, seed: seed ?? .init()) }

    public func passes(from tile: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, attaching: [(\.tile, tile)])] }
}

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

extension Flame: ImageKernel {
    public static let function = "flame"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        let limit = Flame_limit.flame_limit_slices.rawValue
        try RenderingError.require(slices <= limit, .capacity(Int(slices), limit: Int(limit)))
        try RenderingError.require([width, height, stretch, sheet, soot, cooling].allSatisfy { $0.isFinite && $0 >= 0 } && width > 0 && height > 0, .parameters)
    }

    public func passes(glow: ImageColorTable, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, attaching: [(\.glow, glow.texture)])] }
}

extension Embers: ImageKernel {
    public static let function = "embers"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            sparks.spacing.isFinite && sparks.spacing > 0 && (1...32).contains(sparks.levels) && [width, height, streak, halo, halo_reach, reflected].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters
        )
    }

    public func passes(glow: ImageColorTable, attaching coverage: [(WritableKeyPath<Self, metal_table_texture>, (any MTLTexture)?)] = [], into target: any MTLTexture) throws(RenderingError) -> [Pass]
    { [try ImageGPU.pass(self, into: target, attaching: [(\.glow, glow.texture)] + coverage)] }
}

extension Color_field_layer: ImageKernel {
    public static let function = "color_field_layer"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(falloff.isFinite && falloff >= 0 && grain.isFinite && grain >= 0 && hue.isFinite, .parameters) }

    public func passes(through points: ImageColorTable, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(points.texture.height == 1 && points.count.isMultiple(of: 2), .parameters)
        return [try ImageGPU.pass(self, into: target, sampling: [points.texture])]
    }
}

extension Grid_layer: ImageKernel {
    public static let function = "grid_layer"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(row_height > 0 && brick_width > 0 && band > 0 && (squash_frequency <= 0 || squash > 0), .parameters)
    }

    public func passes(coloring palette: ImageColorTable, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(palette.texture.height == 1 && palette.count == 3, .parameters)
        return [try ImageGPU.pass(self, into: target, sampling: [palette.texture])]
    }
}

extension Signal_color: ImageKernel {
    public static let function = "signal_color"

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}

extension metal_scatter_coverage_parameters: ImageKernel {
    public static let function = "scatter_coverage"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            scatter.spacing.isFinite && scatter.spacing > 0 && scatter.levels > 0 && softness.isFinite && softness >= 0
                && [scatter.density, scatter.size, scatter.gain].allSatisfy { $0.value.isFinite && $0.least.isFinite }, .parameters)
    }

    public func passes(attaching coverage: [(WritableKeyPath<Self, metal_table_texture>, (any MTLTexture)?)] = [], into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, attaching: coverage)]
    }
}
