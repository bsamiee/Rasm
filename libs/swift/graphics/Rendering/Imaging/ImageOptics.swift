internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [MODELS] --------------------------------------------------------------------------

public enum ImageLightPath: Sendable {
    case flare(FlareLayer, spectrum: ImageColorTable, visibility: any MTLTexture)
    case visibility(FlareOcclusionParameters, depth: any MTLTexture)
    case occludedRays(RayOcclusionParameters, light: any MTLTexture, depth: any MTLTexture)
    case rays(RayMarchParameters, light: any MTLTexture, tint: ImageColorTable)

    public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
        switch self {
        case .flare(let settings, let spectrum, let visibility):
            try ImageGPU.requireDisjoint([visibility], from: target)
            let spectra = settings.spectra
            let ramps = [spectra.hotspot, spectra.starburst, spectra.bar, spectra.ring, spectra.ghosts]
            try RenderingError.require(
                settings.barFalloff.isFinite && settings.barFalloff >= 0 && settings.ghostCount >= 0 && (settings.ghostCount == 0 || (settings.ghostSpacing.isFinite && settings.ghostSpacing > 0))
                    && (0...1).contains(settings.ghostVariation) && settings.ghostSoftness.isFinite && settings.ghostSoftness >= 0 && settings.starburstDensity.isFinite
                    && settings.starburstDensity >= 0 && (settings.starburstGain == 0 || (settings.starburstSharpness.isFinite && settings.starburstSharpness > 0)) && settings.fringe.isFinite
                    && settings.iris.circumradius.isFinite && settings.iris.circumradius > 0 && settings.iris.squeeze.isFinite && settings.iris.squeeze > 0 && spectrum.texture.height == 1
                    && ramps.allSatisfy { ramp in ramp.first < spectrum.count && (1...(spectrum.count - Int(ramp.first))).contains(Int(ramp.count)) && (0...0.5).contains(ramp.offset) }, .parameters)
            return ImageGPU.kernel("flare_layer", into: target, reading: [spectrum.texture, visibility], buffers: [.value(settings), ImageGPU.origin])
        case .visibility(let settings, let depth):
            try ImageGPU.requireDisjoint([depth], from: target)
            try RenderingError.require(settings.radius.isFinite && settings.radius >= 0, .parameters)
            return ImageGPU.kernel("flare_occlusion", into: target, reading: [depth], buffers: [.value(settings)])
        case .occludedRays(let settings, let light, let depth):
            try ImageGPU.match([light], target)
            try ImageGPU.requireDisjoint([depth], from: target)
            return ImageGPU.kernel("ray_occlusion", into: target, reading: [light, depth], buffers: [.value(settings)])
        case .rays(let settings, let light, let tint):
            try ImageGPU.match([light], target)
            try RenderingError.require(
                settings.samples > 0 && settings.falloff.isFinite && settings.falloff >= 0 && settings.reach.isFinite && settings.reach >= 0 && settings.gain.isFinite && settings.gain >= 0
                    && (0...1).contains(settings.jitter), .parameters)
            return ImageGPU.kernel("ray_march", into: target, reading: [light, tint.texture], buffers: [.value(settings), ImageGPU.origin])
        }
    }
}

public enum ImagePointSpread: Sendable {
    case veiling(VeilingSpreadParameters)
    case bokeh(BokehSpreadParameters)
    case spectralGain(SpectralGain)
    case aperture(iris: IrisParameters, quadrature: ImageColorTable)

    public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
        switch self {
        case .veiling(let settings):
            try RenderingError.require(settings.degreesPerPixel.isFinite && settings.degreesPerPixel > 0 && settings.block.width > 0 && settings.block.height > 0, .parameters)
            return ImageGPU.kernel("spread_veiling", into: target, buffers: [.value(settings)])
        case .bokeh(let settings):
            try RenderingError.require(
                settings.iris.circumradius.isFinite && settings.iris.circumradius > 0 && settings.iris.squeeze.isFinite && settings.iris.squeeze > 0 && settings.fringe.isFinite
                    && (0..<4).allSatisfy { settings.radii[$0].isFinite && settings.radii[$0] >= 0 }, .parameters)
            return ImageGPU.kernel("spread_bokeh", into: target, buffers: [.value(settings)])
        case .spectralGain(let settings):
            try RenderingError.require(settings.width > 0 && settings.knee.isFinite && settings.knee >= 0 && settings.exponent.isFinite, .parameters)
            return ImageGPU.kernel("spectral_gain", into: target, buffers: [.value(settings)])
        case .aperture(let iris, let rule):
            try RenderingError.require(
                target.width == target.height && iris.circumradius.isFinite && iris.circumradius > 0 && iris.squeeze.isFinite && iris.squeeze > 0 && rule.texture.height == 1, .parameters)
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

    public func passes(spectrum: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireDisjoint([spectrum], from: target)
        try RenderingError.require(spectrum.textureType == .type2D && spectrum.width >= spectrum.height / 2 + 1, .parameters)
        try RenderingError.require(
            matching.texture.height == 1 && spread.width > 0 && spread.height > 0 && spread.left >= 0 && spread.top >= 0 && target.width <= Int(spread.width) - Int(spread.left)
                && target.height <= Int(spread.height) - Int(spread.top), .parameters)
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
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireMatchingExtent([source, logLuminance], target)
        try ImageGPU.requireDisjoint([source, slabs, cells], from: target)
        try RenderingError.require(
            stops.slices >= 2 && stops.slices.isMultiple(of: 2) && stops.density >= 0 && grade.scale > 0 && (0...1).contains(grade.baseMix) && range.width >= 2 && slabs.textureType == .type2DArray
                && slabs.arrayLength >= Int(stops.slices) / 2 && cells.width == slabs.width && cells.height == slabs.height, .parameters)
        let samples = try ImageGPU.surface(target)
        return [
            ImageGPU.kernel("tone_stops", into: samples, reading: [source, logLuminance, range], buffers: [.value(stops)]),
            ImageGPU.kernel("local_tone", into: target, reading: [source, samples, slabs, cells], buffers: [.value(grade)])
        ]
    }
}

public enum ImageOptics: Sendable {
    public static func bloom(
        _ source: any MTLTexture, into target: any MTLTexture, levels: Int, core: Float = 1, falloff: Float = 0.25, tint: SIMD3<Float> = SIMD3(repeating: 1), outlierSuppressionLevels: Int = 1,
        outermostWeight: Float = 1
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        try RenderingError.require(
            levels >= 0 && core.isFinite && core >= 0 && (0...8).contains(falloff) && outlierSuppressionLevels >= 0 && (0...1).contains(outermostWeight) && (0..<3).allSatisfy { tint[$0].isFinite },
            .parameters)
        let extents = sequence(first: (source.width, source.height)) { size in size == (1, 1) ? nil : ((size.0 + 1) / 2, (size.1 + 1) / 2) }.dropFirst().prefix(levels)
        let pyramid = [source] + (try extents.map { size throws(RenderingError) in try ImageGPU.surface(target, width: size.0, height: size.1, format: .rgba16Float) })
        let downsample = zip(pyramid, pyramid.dropFirst()).enumerated().map { index, level in
            ImageGPU.kernel("bloom_downsample", into: level.1, reading: [level.0], buffers: [.value(BloomDownsampleParameters(weighted: index < outlierSuppressionLevels ? 1 : 0))])
        }
        switch pyramid.count {
        case 1: return [.copy(from: source, to: target)]
        default:
            let mergeTargets = [target] + (try pyramid.dropFirst().dropLast().map { image throws(RenderingError) in try ImageGPU.surface(image, format: .rgba16Float) }) + pyramid.suffix(1)
            let decay = exp2f(-falloff)
            let halos = sequence(first: decay * (levels == pyramid.count - 1 ? outermostWeight : 1)) { decay * (1 + $0) }
            let merge = zip(pyramid.indices.dropLast().reversed(), halos).map { index, halo in
                let color = index == 0 ? tint : SIMD3(repeating: 1)
                let weight = halo == 0 ? 0 : halo / (halo + (index == 0 ? core : 1))
                let settings = BloomMergeParameters(weight: weight, tint: .init(x: color.x, y: color.y, z: color.z))
                return ImageGPU.kernel("bloom_merge", into: mergeTargets[index], reading: [pyramid[index], mergeTargets[index + 1]], buffers: [.value(settings)])
            }
            return downsample + merge
        }
    }

    public static func ghosts(narrow: any MTLTexture, wide: any MTLTexture, into target: any MTLTexture, settings: GhostCopyParameters) throws(RenderingError) -> Pass {
        try ImageGPU.match([narrow, wide], target)
        try RenderingError.require(settings.count >= 2 && (0...1).contains(settings.modulation) && settings.first.isFinite && settings.last.isFinite && settings.shift.isFinite, .parameters)
        return ImageGPU.kernel("ghost_copies", into: target, reading: [narrow, wide], buffers: [.value(settings)])
    }

    public static func radiusMagnitudes(from signedRadii: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([signedRadii], target)
        return ImageGPU.kernel("bokeh_magnitude", into: target, reading: [signedRadii])
    }

    public static func bokeh(
        _ source: any MTLTexture, radius: any MTLTexture, settings: BokehGatherParameters, into target: any MTLTexture, minimum: (any MTLTexture)? = nil, smoothedMagnitudes: (any MTLTexture)? = nil,
        depth: (any MTLTexture)? = nil
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireMatchingExtent([source, radius] + [smoothedMagnitudes, depth].compactMap(\.self), target)
        try RenderingError.require(
            settings.cap.isFinite && settings.cap >= 0 && (0...1).contains(settings.catEye) && settings.swirl.isFinite && settings.highlights.isFinite && settings.highlights >= 0
                && settings.fringe.isFinite && settings.iris.squeeze.isFinite && settings.iris.squeeze > 0 && settings.iris.circumradius.isFinite && settings.iris.circumradius > 0
                && (0..<4).allSatisfy { settings.channelScale[$0].isFinite && settings.channelScale[$0] >= 0 }, .parameters)
        let adjusted: (passes: [Pass], radius: any MTLTexture) =
            try smoothedMagnitudes.map { smoothed throws(RenderingError) in
                let signed = try ImageGPU.surface(target, format: .r32Float)
                return ([ImageGPU.kernel("bokeh_radii", into: signed, reading: [radius, smoothed])], signed)
            } ?? ([], radius)
        let nearest: (passes: [Pass], texture: any MTLTexture) =
            switch minimum {
            case let provided?: ([], provided)
            case nil: try minimumValue(in: adjusted.radius)
            }
        let reads = [source, adjusted.radius, nearest.texture]
        let indirect = depth.map { [$0] } ?? []
        try ImageGPU.requireDisjoint(reads + indirect, from: target)
        let record = ImageGPU.attach(settings, [(\.depth, depth)])
        let gather = ImageGPU.kernel("bokeh_gather", into: target, reading: reads, buffers: [.value(record), ImageGPU.origin], indirectReads: indirect)
        return adjusted.passes + nearest.passes + [gather]
    }

    public static func exposure(_ meter: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.requireDisjoint([meter], from: target)
        try RenderingError.require(target.pixelFormat == .r16Float, .pixelFormat(.r16Float))
        try RenderingError.require(target.width == 1 && target.height == 1, .parameters)
        return ImageGPU.kernel("exposure_half", into: target, reading: [meter])
    }

    private static func minimumValue(in source: any MTLTexture) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let side = 8
        let extents = sequence(first: (source.width, source.height)) { size in size == (1, 1) ? nil : ((size.0 + side - 1) / side, (size.1 + side - 1) / side) }.dropFirst()
        let levels = [source] + (try extents.map { size throws(RenderingError) in try ImageGPU.surface(source, width: size.0, height: size.1, format: .r32Float) })
        let dimensions = Pass.Argument.value(UInt32(side / 2))
        let passes = zip(levels, levels.dropFirst()).map { read, write in ImageGPU.kernel("image_minimum", into: write, reading: [read], buffers: [dimensions]) }
        return (passes, levels.last ?? source)
    }
}
