public import ImagingLayout
public import ShadingLayout
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public enum ImageLightPath: Sendable {
    case flare(FlareLayer, spectrum: ImageColorTable, visibility: any MTLTexture)
    case visibility(FlareOcclusionParameters, depth: any MTLTexture)
    case occludedRays(RayOcclusionParameters, light: any MTLTexture, depth: any MTLTexture)
    case rays(RayMarchParameters, light: any MTLTexture, tint: ImageColorTable)

    public func pass(into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        switch self {
        case .flare(let settings, let spectrum, let visibility):
            try ImageGPU.requireDisjoint([visibility], from: target, "Lens flare")
            try PassGraph.require(
                spectrum.texture.height == 1 && spectrum.count.isMultiple(of: 5), subject: "Lens flare",
                message: "Provide five equal ramps for the hotspot, starburst, bar, ring, and ghosts, and a resolved visibility sample")
            return ImageGPU.kernel("flare_layer", into: target, reading: [spectrum.texture, visibility], buffers: [.value(settings), ImageGPU.origin])
        case .visibility(let settings, let depth):
            try ImageGPU.requireDisjoint([depth], from: target, "Flare visibility")
            try PassGraph.require(settings.radius.isFinite && settings.radius >= 0, subject: "Flare visibility", message: "The occlusion radius must be finite and nonnegative")
            return ImageGPU.kernel("flare_occlusion", into: target, reading: [depth], buffers: [.value(settings)])
        case .occludedRays(let settings, let light, let depth):
            try ImageGPU.match([light], target, "Light ray occlusion")
            try ImageGPU.requireDisjoint([depth], from: target, "Light ray occlusion")
            return ImageGPU.kernel("ray_occlusion", into: target, reading: [light, depth], buffers: [.value(settings)])
        case .rays(let settings, let light, let tint):
            try ImageGPU.match([light], target, "Light rays")
            return ImageGPU.kernel("ray_march", into: target, reading: [light, tint.texture], buffers: [.value(settings), ImageGPU.origin])
        }
    }
}

public enum ImagePointSpread: Sendable {
    case veiling(VeilingSpreadParameters)
    case bokeh(BokehSpreadParameters)
    case spectralGain(SpectralGain)
    case aperture(iris: IrisParameters, quadrature: ImageColorTable)

    public func pass(into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        switch self {
        case .veiling(let settings):
            try PassGraph.require(
                settings.degreesPerPixel.isFinite && settings.degreesPerPixel > 0 && settings.block.width > 0 && settings.block.height > 0, subject: "Veiling spread",
                message: "Provide a positive angular pixel pitch and full point-spread extent")
            return ImageGPU.kernel("spread_veiling", into: target, buffers: [.value(settings)])
        case .bokeh(let settings):
            try PassGraph.require(settings.iris.circumradius > 0 && settings.iris.squeeze > 0, subject: "Bokeh spread", message: "The aperture radius and squeeze must be positive")
            return ImageGPU.kernel("spread_bokeh", into: target, buffers: [.value(settings)])
        case .spectralGain(let settings):
            try PassGraph.require(settings.width > 0 && settings.knee >= 0 && settings.exponent.isFinite, subject: "Spectral gain", message: "Provide an extent and finite gain curve")
            return ImageGPU.kernel("spectral_gain", into: target, buffers: [.value(settings)])
        case .aperture(let iris, let rule):
            try PassGraph.require(
                target.width == target.height && iris.circumradius > 0 && iris.squeeze > 0 && rule.texture.height == 1, subject: "Diffraction aperture",
                message: "Provide a square pupil texture, positive aperture support, and one row of quadrature nodes")
            let uniform = ImageGPU.attach(IrisDiffractionParameters(iris: iris, rule: .init()), [(\.rule, rule.texture)])
            return ImageGPU.kernel("diffraction_iris", into: target, buffers: [.value(uniform)], indirectReads: [rule.texture])
        }
    }
}

public struct ImageDiffraction: Sendable {
    public var matching: ImageColorTable
    public var spread: SpreadBlock

    public init(matching: ImageColorTable, spread: SpreadBlock) {
        self.matching = matching
        self.spread = spread
    }

    public func passes(spectrum: any MTLTexture, into target: any MTLTexture) throws(MetalPipelineError) -> [Pass] {
        try ImageGPU.requireDisjoint([spectrum], from: target, "Diffraction")
        try PassGraph.require(
            spectrum.textureType == .type2D && spectrum.width >= spectrum.height / 2 + 1, subject: "Diffraction spectrum",
            message: "Supply the nonnegative frequencies of a square two-dimensional transform")
        try PassGraph.require(
            matching.texture.height == 1 && spread.width > 0 && spread.height > 0 && spread.left >= 0 && spread.top >= 0 && target.width <= Int(spread.width) - Int(spread.left)
                && target.height <= Int(spread.height) - Int(spread.top), subject: "Diffraction", message: "Provide a spectral matching row and an output block within the full spread")
        let normalization = try ImageGPU.surface(target, width: matching.count, height: 1)
        let sections = try ImageGPU.surface(normalization, height: min(Int(spread.height), 64), format: .r32Float)
        let record = ImageGPU.attach(DiffractionLineParameters(block: spread, matching: .init()), [(\.matching, matching.texture)])
        let prepared = ImageGPU.kernel("diffraction_lines", into: sections, reading: [spectrum], buffers: [.value(record), ImageGPU.origin], indirectReads: [matching.texture])
        let summed = ImageGPU.kernel("image_sum_columns", into: normalization, reading: [sections])
        let filtered = ImageGPU.kernel("diffraction", into: target, reading: [spectrum, normalization], buffers: [.value(record), ImageGPU.origin], indirectReads: [matching.texture])
        return [prepared, summed, filtered]
    }
}

public struct ImageLocalTone: Sendable {
    public var stops: ToneStops
    public var grade: LocalToneParameters

    public init(stops: ToneStops, grade: LocalToneParameters) {
        self.stops = stops
        self.grade = grade
    }

    public func passes(
        from source: any MTLTexture, logLuminance: any MTLTexture, range: any MTLTexture, slabs: any MTLTexture, cells: any MTLTexture, into target: any MTLTexture
    ) throws(MetalPipelineError) -> [Pass] {
        try ImageGPU.requireMatchingExtent([source, logLuminance], target, "Local tone")
        try ImageGPU.requireDisjoint([source, slabs, cells], from: target, "Local tone")
        try PassGraph.require(
            stops.slices >= 2 && stops.slices.isMultiple(of: 2) && stops.density >= 0 && grade.scale > 0 && range.width >= 2 && slabs.textureType == .type2DArray
                && slabs.arrayLength >= Int(stops.slices) / 2 && cells.width == slabs.width && cells.height == slabs.height, subject: "Local tone",
            message: "Log range and paired bilateral slabs must match the cells and stated slice count")
        let samples = try ImageGPU.surface(target)
        return [
            ImageGPU.kernel("tone_stops", into: samples, reading: [source, logLuminance, range], buffers: [.value(stops)]),
            ImageGPU.kernel("local_tone", into: target, reading: [source, samples, slabs, cells], buffers: [.value(grade)])
        ]
    }
}

public enum ImageOptics: Sendable {
    public static func bloom(_ source: any MTLTexture, into target: any MTLTexture, levels: Int) throws(MetalPipelineError) -> [Pass] {
        try ImageGPU.match([source], target, "Bloom")
        try PassGraph.require(levels >= 0, subject: "Bloom", message: "Pyramid level count must be nonnegative")
        let extents = sequence(first: (source.width, source.height)) { size in size == (1, 1) ? nil : ((size.0 + 1) / 2, (size.1 + 1) / 2) }.dropFirst().prefix(levels)
        let pyramid = [source] + (try extents.map { size throws(MetalPipelineError) in try ImageGPU.surface(target, width: size.0, height: size.1, format: .rgba16Float) })
        let downsample = zip(pyramid, pyramid.dropFirst()).enumerated().map { index, level in
            ImageGPU.kernel("bloom_downsample", into: level.1, reading: [level.0], buffers: [.value(BloomDownsampleParameters(weighted: index == 0 ? 1 : 0))])
        }
        switch pyramid.count {
        case 1: return [.copy(from: source, to: target)]
        default:
            let mergeTargets = [target] + (try pyramid.dropFirst().dropLast().map { image throws(MetalPipelineError) in try ImageGPU.surface(image, format: .rgba16Float) }) + pyramid.suffix(1)
            let merge = zip(mergeTargets, mergeTargets.dropFirst()).enumerated().reversed().map { index, pair in
                let scale = Float(pyramid.count - index)
                return ImageGPU.kernel("bloom_merge", into: pair.0, reading: [pyramid[index], pair.1], buffers: [.value(BloomMergeParameters(fine: 1 / scale, coarse: (scale - 1) / scale))])
            }
            return downsample + merge
        }
    }

    public static func ghosts(narrow: any MTLTexture, wide: any MTLTexture, into target: any MTLTexture, copies: Int32, modulation: Float) throws(MetalPipelineError) -> [Pass] {
        try ImageGPU.requireMatchingExtent([narrow, wide], target, "Lens ghosts")
        try PassGraph.require(copies >= 2 && (0...1).contains(modulation), subject: "Lens ghosts", message: "Provide at least two copies and modulation in 0...1")
        let pair = try [ImageGPU.surface(target, format: .rgba16Float), ImageGPU.surface(target, format: .rgba16Float)]
        let seeds = ImageGPU.kernel("ghost_sources", into: pair[0], reading: [narrow, wide])
        let ghosts = (1..<Int(copies)).map { index in
            let settings = GhostCopyParameters(pass: Int32(index), iterations: copies, modulation: modulation)
            let output = index == Int(copies) - 1 ? target : pair[index % 2]
            return ImageGPU.kernel("ghost_copies", into: output, reading: [pair[(index - 1) % 2]], buffers: [.value(settings)])
        }
        return [seeds] + ghosts
    }

    public static func radiusMagnitudes(from signedRadii: any MTLTexture, into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        try ImageGPU.match([signedRadii], target, "Bokeh radius")
        return ImageGPU.kernel("bokeh_magnitude", into: target, reading: [signedRadii])
    }

    public static func bokeh(
        _ source: any MTLTexture, radius: any MTLTexture, settings: BokehGatherParameters, into target: any MTLTexture, minimum: (any MTLTexture)? = nil, smoothedMagnitudes: (any MTLTexture)? = nil
    ) throws(MetalPipelineError) -> [Pass] {
        try ImageGPU.requireMatchingExtent([source, radius] + (smoothedMagnitudes.map { [$0] } ?? []), target, "Aperture blur")
        try PassGraph.require(
            settings.cap.isFinite && settings.cap >= 0 && settings.iris.squeeze > 0 && settings.iris.circumradius > 0, subject: "Aperture blur",
            message: "Provide a finite radius cap and positive aperture support")
        let adjusted: (passes: [Pass], radius: any MTLTexture)
        switch smoothedMagnitudes {
        case let smoothed?:
            let signed = try ImageGPU.surface(target)
            adjusted = ([ImageGPU.kernel("bokeh_radii", into: signed, reading: [radius, smoothed])], signed)
        case nil: adjusted = ([], radius)
        }
        let nearest: (passes: [Pass], texture: any MTLTexture) =
            switch minimum {
            case let provided?: ([], provided)
            case nil: try minimumValue(in: adjusted.radius)
            }
        let reads = [source, adjusted.radius, nearest.texture]
        try ImageGPU.requireDisjoint(reads, from: target, "Aperture blur")
        return adjusted.passes + nearest.passes + [ImageGPU.kernel("bokeh_gather", into: target, reading: reads, buffers: [.value(settings), ImageGPU.origin])]
    }

    public static func exposure(_ meter: any MTLTexture, into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        try ImageGPU.requireDisjoint([meter], from: target, "Exposure")
        try PassGraph.require(target.width == 1 && target.height == 1 && target.pixelFormat == .r16Float, subject: "Exposure", message: "Use a one-pixel, half-float exposure texture")
        return ImageGPU.kernel("exposure_half", into: target, reading: [meter])
    }

    private static func minimumValue(in source: any MTLTexture) throws(MetalPipelineError) -> (passes: [Pass], texture: any MTLTexture) {
        let side = 8
        let extents = sequence(first: (source.width, source.height)) { size in size == (1, 1) ? nil : ((size.0 + side - 1) / side, (size.1 + side - 1) / side) }.dropFirst()
        let levels = [source] + (try extents.map { size throws(MetalPipelineError) in try ImageGPU.surface(source, width: size.0, height: size.1, format: .r32Float) })
        let dimensions = Pass.Argument.value(UInt32(side))
        let passes = zip(levels, levels.dropFirst()).map { read, write in ImageGPU.kernel("image_minimum", into: write, reading: [read], buffers: [dimensions]) }
        return (passes, levels.last ?? source)
    }
}
