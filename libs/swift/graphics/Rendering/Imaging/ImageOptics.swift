internal import Darwin
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageLightPath: Sendable {
    public static func visibility(_ record: FlareOcclusionParameters, through depth: any MTLTexture) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        let diameter = (2 * Double(record.radius)).rounded(.up)
        let extent =
            switch Int(exactly: diameter) {
            case let diameter? where diameter >= 0 && diameter < depth.device.maximumTexture2DExtent: diameter + 1
            default: throw RenderingError.unmet(.parameters)
            }
        let aperture = try ImageGPU.surface(depth, width: extent, height: extent)
        let measured = try record.passes(through: depth, into: aperture)
        switch extent {
        case 1: return (aperture, measured)
        default:
            let columns = try ImageGPU.surface(aperture, height: 1)
            let visible = try ImageGPU.surface(columns, width: 1)
            return (
                visible,
                measured + [
                    ImageGPU.kernel("image_sum_columns", into: columns, reading: [aperture]), ImageGPU.kernel("image_pyramid", into: visible, reading: [columns], buffers: [nil, ImageGPU.origin])
                ]
            )
        }
    }
}

@MemberwiseInit(.public) public struct ImageDiffraction: Sendable {
    public var matching: ImageColorTable
    public var spread: SpreadBlock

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IrisParameters {
    package var maximumRadius: Float { circumradius / min(1, squeeze) }

    fileprivate var isUsable: Bool { circumradius.isFinite && circumradius > 0 && squeeze.isFinite && squeeze > 0 }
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

    public static func ghosts(narrow: any MTLTexture, wide: any MTLTexture, into target: any MTLTexture, settings: GhostCopyParameters) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([narrow, wide], target)
        try RenderingError.require(
            (0...).contains(settings.count) && (0...1).contains(settings.modulation) && settings.first.isFinite && settings.last.isFinite && settings.shift.isFinite, .parameters)
        return [ImageGPU.kernel("ghost_copies", into: target, reading: [narrow, wide], buffers: [.value(settings)])]
    }

    public static func radiusMagnitudes(from signedRadii: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([signedRadii], target)
        return [ImageGPU.kernel("bokeh_magnitude", into: target, reading: [signedRadii])]
    }

    public static func bokeh(
        _ source: any MTLTexture, radius: any MTLTexture, settings: BokehGatherParameters, into target: any MTLTexture, minimum: (any MTLTexture)? = nil, smoothedMagnitudes: (any MTLTexture)? = nil,
        depth: (any MTLTexture)? = nil, signedRadii: Bool = true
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
            switch (signedRadii, minimum) {
            case (false, _): ([], adjusted.radius)
            case (true, let provided?): ([], provided)
            case (true, nil): try minimumValue(in: adjusted.radius)
            }
        let reads = [source, adjusted.radius, nearest.texture]
        let indirect = depth.map { [$0] } ?? []
        try ImageGPU.requireDisjoint(reads + indirect, from: target)
        let record = ImageGPU.attach(settings, [(\.depth, depth)])
        let gather = ImageGPU.kernel("bokeh_gather", into: target, reading: reads, buffers: [.value(record), ImageGPU.origin], indirectReads: indirect)
        return adjusted.passes + nearest.passes + [gather]
    }

    static func minimumValue(in source: any MTLTexture) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let side = 8
        let extents = sequence(first: (source.width, source.height)) { size in size == (1, 1) ? nil : ((size.0 + side - 1) / side, (size.1 + side - 1) / side) }.dropFirst()
        let levels = [source] + (try extents.map { size throws(RenderingError) in try ImageGPU.surface(source, width: size.0, height: size.1, format: .r32Float) })
        let dimensions = Pass.Argument.value(UInt32(side / 2))
        let passes = zip(levels, levels.dropFirst()).map { read, write in ImageGPU.kernel("image_minimum", into: write, reading: [read], buffers: [dimensions]) }
        return (passes, levels.last ?? source)
    }

    public static func exposure(_ meter: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireDisjoint([meter], from: target)
        try RenderingError.require(target.pixelFormat == .r16Float, .pixelFormat(.r16Float))
        try RenderingError.require(target.width == 1 && target.height == 1, .parameters)
        return [ImageGPU.kernel("exposure_half", into: target, reading: [meter])]
    }
}

// --- [LIGHT] ---------------------------------------------------------------------------

extension FlareLayer: ImageKernel {
    public static let function = "flare_layer"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            barFalloff.isFinite && barFalloff >= 0 && ghostCount >= 0 && (ghostCount == 0 || (ghostSpacing.isFinite && ghostSpacing > 0)) && (0...1).contains(ghostVariation) && ghostSoftness.isFinite
                && ghostSoftness >= 0 && starburstDensity.isFinite && starburstDensity >= 0 && (starburstGain == 0 || (starburstSharpness.isFinite && starburstSharpness > 0)) && fringe.isFinite
                && iris.isUsable, .parameters)
    }

    public func passes(spectrum: ImageColorTable, visibility: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let ramps = [spectra.hotspot, spectra.starburst, spectra.bar, spectra.ring, spectra.ghosts]
        try RenderingError.require(
            spectrum.texture.height == 1
                && ramps.allSatisfy { (ramp: FlareRamp) in
                    let samples = UInt64(ramp.first)..<(UInt64(ramp.first) + UInt64(ramp.count))
                    return samples.isEmpty || (samples.upperBound <= UInt64(spectrum.count) && (0...0.5).contains(ramp.offset))
                }, .parameters)
        return [try ImageGPU.pass(self, into: target, sampling: [spectrum.texture, visibility], buffers: [ImageGPU.origin])]
    }

    public func passes(spectrum: ImageColorTable, occludedBy depth: any MTLTexture, radius: Float? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let aperture = FlareOcclusionParameters(anchor: anchor, radius: radius ?? hotspotSize * Float(min(target.width, target.height)))
        let visible = try ImageLightPath.visibility(aperture, through: depth)
        return try visible.passes + passes(spectrum: spectrum, visibility: visible.texture, into: target)
    }
}

extension FlareOcclusionParameters: ImageKernel {
    public static let function = "flare_occlusion"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(radius.isFinite && radius >= 0, .parameters) }

    public func passes(through depth: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, sampling: [depth])] }
}

extension RayOcclusionParameters: ImageKernel {
    public static let function = "ray_occlusion"

    public func passes(from light: any MTLTexture, through depth: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [light], sampling: [depth])]
    }
}

extension RayMarchParameters: ImageKernel {
    public static let function = "ray_march"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(samples > 0 && falloff.isFinite && falloff >= 0 && reach.isFinite && reach >= 0 && gain.isFinite && gain >= 0 && (0...1).contains(jitter), .parameters)
    }

    public func passes(from light: any MTLTexture, tint: ImageColorTable, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [light], sampling: [tint.texture], buffers: [ImageGPU.origin])]
    }
}

// --- [POINT_SPREADS] -------------------------------------------------------------------

extension VeilingSpreadParameters: ImageKernel {
    public static let function = "spread_veiling"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(degreesPerPixel.isFinite && degreesPerPixel > 0 && block.width > 0 && block.height > 0, .parameters)
    }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}

extension BokehSpreadParameters: ImageKernel {
    public static let function = "spread_bokeh"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(iris.isUsable && fringe.isFinite && (0..<4).allSatisfy { radii[$0].isFinite && radii[$0] >= 0 }, .parameters)
    }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}

extension SpectralGain: ImageKernel {
    public static let function = "spectral_gain"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(width > 0 && knee.isFinite && knee >= 0 && exponent.isFinite, .parameters) }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}

extension IrisDiffractionParameters: ImageKernel {
    public static let function = "diffraction_iris"

    public init(iris: IrisParameters) { self.init(iris: iris, rule: .init()) }

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(target.width == target.height && iris.isUsable, .parameters) }

    public func passes(quadrature: ImageColorTable, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(quadrature.texture.height == 1, .parameters)
        return [try ImageGPU.pass(self, into: target, attaching: [(\.rule, quadrature.texture)])]
    }
}
