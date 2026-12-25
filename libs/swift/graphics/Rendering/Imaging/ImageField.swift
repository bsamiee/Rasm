public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageField: Sendable {
    public static func normals(
        from heights: any MTLTexture, texelSizeInMeters: SIMD2<Float>, into target: any MTLTexture, across: TextureWrapMode = .clamp, down: TextureWrapMode = .clamp
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([heights], target)
        try RenderingError.require(
            [texelSizeInMeters.x, texelSizeInMeters.y].allSatisfy { $0.isNormal && $0 > 0 } && (target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float), .parameters)
        let settings = HeightNormalParameters(texelSize: texelSizeInMeters, across: across, down: down)
        return [ImageGPU.kernel("height_normals", into: target, reading: [heights], buffers: [.value(settings)])]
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
        case gradient(RampGradient)
        case stripes(StripeLayer, profile: WaveProfile)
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
        let (name, profile, parameters): (String, WaveProfile, Pass.Argument) =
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
        let describe = RampBins(profile: profile, offset: offset, duty: duty)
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
    private let layout: DistanceFieldHeader
    private let steps: [ImageRecord]

    public init(_ instructions: [DistanceFieldInstruction]) throws(RenderingError) {
        let limit = Int(DistanceFieldLimit.stackDepth.rawValue)
        let depths = instructions.reduce((depth: 0, peak: 0, valid: true)) { state, instruction in
            let required: Int =
                switch instruction.operation {
                case .empty, .ellipse, .box, .polygon, .ring, .cross, .heart, .triangle, .capsule: 0
                case .placed, .inverted: 1
                default: 2
                }
            let depth = state.depth + 1 - required
            return (depth, max(state.peak, depth), state.valid && state.depth >= required && depth <= limit && instruction.operation.rawValue <= DistanceFieldOperation.morph.rawValue)
        }
        try RenderingError.require(depths.peak <= limit, .capacity(depths.peak, limit: limit))
        try RenderingError.require(depths.valid && depths.depth == 1 && UInt32(exactly: instructions.count) != nil, .parameters)
        layout = .init(count: UInt32(instructions.count), depth: UInt32(depths.peak))
        steps = instructions.map { ImageRecord($0) }
    }

    public func distances(into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let program = ImageRecord(layout, prefixed: false, followedBy: steps)
        let data = try target.device.buffer(copying: program.bytes.span)
        return [ImageGPU.kernel("distance", into: target, buffers: [.buffer(data), ImageGPU.origin])]
    }

    public func focus(feather: Float, power: Int32, cap: Float, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(feather.isFinite && feather > 0 && power > 0 && cap.isFinite && cap >= 0, .parameters)
        let record = DistanceFieldFocusParameters(program: layout, feather: feather, power: power, cap: cap)
        let program = ImageRecord(record, prefixed: false, followedBy: steps)
        let data = try target.device.buffer(copying: program.bytes.span)
        return [ImageGPU.kernel("focus", into: target, buffers: [.buffer(data), ImageGPU.origin])]
    }

    public func copies(
        _ elements: ScatterParameters, colors: ImageColorTable, style: ShapeLayer, radius: Float, into target: any MTLTexture, turn: Float = 0, sizeSpread: Float = 0, density: (any MTLTexture)? = nil,
        size: (any MTLTexture)? = nil, gain: (any MTLTexture)? = nil
    ) throws(RenderingError) -> [Pass] {
        let reads = [density, size, gain].compactMap(\.self)
        try ImageGPU.requireDisjoint(reads, from: target)
        let numbers = [elements.density, elements.size, elements.gain]
        try RenderingError.require(
            (1...2).contains(colors.count) && colors.texture.height == 1 && radius.isFinite && radius > 0 && (0...1).contains(sizeSpread) && turn.isFinite && style.band > 0
                && elements.spacing.isFinite && elements.spacing > 0 && (1...32).contains(elements.levels) && (0...1).contains(elements.evenness)
                && numbers.allSatisfy { $0.value.isFinite && $0.least.isFinite }, .parameters)
        let program = ImageRecord(
            ShapeCopies(elements: elements, style: style, program: layout, radius: radius, turn: turn, sizeSpread: sizeSpread),
            attaching: [(\.elements.density.coverage, density), (\.elements.size.coverage, size), (\.elements.gain.coverage, gain)], prefixed: false, followedBy: steps)
        let data = try target.device.buffer(copying: program.bytes.span)
        return [ImageGPU.kernel("shape_copies", into: target, reading: [colors.texture], buffers: [.buffer(data)], indirectReads: reads)]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ImageShapeLayer: Sendable {
    public static func paint(_ distances: any MTLTexture, colors: ImageColorTable, settings: ShapeLayer, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([distances], target)
        try RenderingError.require((1...2).contains(colors.count) && colors.texture.height == 1 && settings.band > 0 && settings.outlineWidth >= 0, .parameters)
        return [ImageGPU.kernel("shape_layer", into: target, reading: [distances, colors.texture], buffers: [.value(settings)])]
    }

    public static func bolt(_ path: BoltPath, field: BoltField, branches: Int, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let levels = Int(BoltLimit.levels.rawValue)
        try RenderingError.require(
            (0..<1 << levels).contains(branches) && (0...Int32(levels)).contains(path.depth) && path.length.isFinite && path.length >= 0 && path.thickness.isFinite && path.thickness >= 0
                && path.displacement.isFinite && path.displacement >= 0 && path.reach.isFinite && path.reach >= 0 && path.taper.isFinite && path.taper >= 0 && path.spread.isFinite
                && (0...1).contains(path.chance) && (0...1).contains(path.roughness) && field.reach.isFinite && field.reach >= 0 && field.gain.isFinite && field.gain >= 0, .parameters)
        let paths = try ImageGPU.surface(target, width: (1 << levels) + 1, height: branches + 1)
        return [ImageGPU.kernel("bolt_path", into: paths, buffers: [.value(path)]), ImageGPU.kernel("bolt_field", into: target, reading: [paths], buffers: [.value(field)])]
    }
}

// --- [FIELDS] --------------------------------------------------------------------------

extension NoiseParameters: ImageKernel {
    public static let function = "noise"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            source.scaleX.isFinite && source.scaleX > 0 && source.scaleY.isFinite && source.scaleY > 0 && (1...4).contains(source.dimensions)
                && (fourthCoordinate == 0 || source.dimensions == 4 && source.basis != .magic && fourthCoordinate.isFinite), .parameters)
    }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, buffers: [ImageGPU.origin])] }
}

extension RandomNormalParameters: ImageKernel {
    public static let function = "normals"

    public init(seed: SeedParameters, lines: Int32? = nil) { self.init(seed: seed, hasLines: lines == nil ? 0 : 1, lines: lines ?? 0) }

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(hasLines == 0 || lines > 0, .parameters) }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}

extension TiledNoiseParameters: ImageKernel {
    public static let function = "tiled"

    public init(frame: PackedFloat3x2, seed: SeedParameters? = nil) { self.init(tile: .init(), frame: frame, hasSeed: seed == nil ? 0 : 1, seed: seed ?? .init()) }

    public func passes(from tile: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, attaching: [(\.tile, tile)])] }
}

extension NoiseLayer: ImageKernel {
    public static let function = "noise_layer"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        let scaled = noise.scaleX.isFinite && noise.scaleX > 0 && noise.scaleY.isFinite && noise.scaleY > 0
        let warped = warp.isFinite && (warp == 0 || (warpBasis.scaleX.isFinite && warpBasis.scaleX > 0 && warpBasis.scaleY.isFinite && warpBasis.scaleY > 0))
        let shaded =
            contrast.isFinite && contrast >= 0 && bank.isFinite && bank >= 0 && shadow.isFinite && lean.isFinite && flicker.isFinite && (hasExtinction == 0 || (extinction.isFinite && extinction >= 0))
        let burning = flame.x.isFinite && flame.y.isFinite && flame.y >= 0 && (flame.y == 0 || flame.x > 0)
        let spaced = [sparks, leaks].allSatisfy { (field: ScatterParameters) in field.levels == 0 || (field.spacing.isFinite && field.spacing > 0) }
        try RenderingError.require(colors > 0 && scaled && warped && shaded && burning && spaced, .parameters)
    }

    public func passes(
        coloring palette: ImageColorTable, attaching coverage: [(WritableKeyPath<Self, TextureTableHandle>, (any MTLTexture)?)] = [], into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(palette.texture.height == 1 && Int(colors) <= palette.count, .parameters)
        return [try ImageGPU.pass(self, into: target, sampling: [palette.texture], attaching: coverage)]
    }
}

extension ColorFieldLayer: ImageKernel {
    public static let function = "color_field_layer"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(falloff.isFinite && falloff >= 0 && grain.isFinite && grain >= 0 && hue.isFinite, .parameters)
    }

    public func passes(through points: ImageColorTable, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(points.texture.height == 1 && points.count.isMultiple(of: 2), .parameters)
        return [try ImageGPU.pass(self, into: target, sampling: [points.texture])]
    }
}

extension GridLayer: ImageKernel {
    public static let function = "grid_layer"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(rowHeight > 0 && brickWidth > 0 && band > 0 && (squashFrequency <= 0 || squash > 0), .parameters)
    }

    public func passes(coloring palette: ImageColorTable, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(palette.texture.height == 1 && palette.count == 3, .parameters)
        return [try ImageGPU.pass(self, into: target, sampling: [palette.texture])]
    }
}

extension SignalColor: ImageKernel {
    public static let function = "signal_color"

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, buffers: [ImageGPU.origin])] }
}

extension ScatterCoverageParameters: ImageKernel {
    public static let function = "scatter_coverage"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            scatter.spacing.isFinite && scatter.spacing > 0 && scatter.levels > 0 && softness.isFinite && softness >= 0
                && [scatter.density, scatter.size, scatter.gain].allSatisfy { $0.value.isFinite && $0.least.isFinite }, .parameters)
    }

    public func passes(attaching coverage: [(WritableKeyPath<Self, TextureTableHandle>, (any MTLTexture)?)] = [], into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, attaching: coverage, buffers: [ImageGPU.origin])]
    }
}
