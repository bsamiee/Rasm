internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageLightPath: Sendable {
    case flare(FlareLayer, spectrum: ImageColorTable, visibility: any MTLTexture, reflections: (any MTLTexture)? = nil)
    case visibility(FlareOcclusionParameters, depth: any MTLTexture)
    case occludedRays(RayOcclusionParameters, light: any MTLTexture, depth: any MTLTexture)
    case rays(RayMarchParameters, light: any MTLTexture, tint: ImageColorTable)

    public static func measureVisibility(_ settings: FlareOcclusionParameters, depth: any MTLTexture) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        let diameter = (2 * Double(settings.radius)).rounded(.up)
        let extent =
            switch Int(exactly: diameter) {
            case let diameter? where diameter >= 0 && diameter < depth.device.maximumTexture2DExtent: diameter + 1
            default: throw RenderingError(.unmet(.parameters))
            }
        let aperture = try ImageGPU.surface(depth, width: extent, height: extent)
        let measured = try Self.visibility(settings, depth: depth).pass(into: aperture)
        switch extent {
        case 1: return (aperture, [measured])
        default:
            let columns = try ImageGPU.surface(aperture, height: 1)
            let visible = try ImageGPU.surface(columns, width: 1)
            return (
                visible,
                [
                    measured, ImageGPU.kernel("image_sum_columns", into: columns, reading: [aperture]),
                    ImageGPU.kernel("image_pyramid", into: visible, reading: [columns])
                ]
            )
        }
    }

    public static func flare(_ settings: FlareLayer, spectrum: ImageColorTable, occludedBy depth: any MTLTexture, into target: any MTLTexture, radius: Float? = nil) throws(RenderingError) -> [Pass] {
        let aperture = FlareOcclusionParameters(anchor: settings.anchor, radius: radius ?? settings.hotspotSize * Float(min(target.width, target.height)))
        let visible = try measureVisibility(aperture, depth: depth)
        return try visible.passes + [Self.flare(settings, spectrum: spectrum, visibility: visible.texture).pass(into: target)]
    }

    public static func reflections(of faces: [LensFace], on device: any MTLDevice) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass) {
        try RenderingError.require(2...LensGhosts.maximumFaces ~= faces.count, .parameters)
        let ghosts = record(faces)
        let table = try ImageGPU.texture(
            on: device, width: LensGhosts.columns, height: faces.count * (faces.count - 1) / 2, format: .rgba32Float, storage: .private, usage: [.shaderRead, .shaderWrite])
        return (table, ImageGPU.kernel("lens_ghosts", into: table, buffers: [.value(ghosts)]))
    }

    private static func record(_ faces: [LensFace]) -> LensGhosts {
        var ghosts = LensGhosts()
        ghosts.count = UInt32(faces.count)
        withUnsafeMutableBytes(of: &ghosts.faces) { bytes in unsafe faces.withUnsafeBytes { source in unsafe bytes.copyMemory(from: source) } }
        return ghosts
    }

    public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
        switch self {
        case .flare(let settings, let spectrum, let visibility, let reflections):
            try ImageGPU.match([], target, sampling: [spectrum.texture, visibility])
            let spectra = settings.spectra
            let ramps = [spectra.hotspot, spectra.starburst, spectra.bar, spectra.ring, spectra.ghosts]
            try RenderingError.require(
                settings.barFalloff.isFinite && settings.barFalloff >= 0 && settings.ghostCount >= 0 && (settings.ghostCount == 0 || (settings.ghostSpacing.isFinite && settings.ghostSpacing > 0))
                    && (0...1).contains(settings.ghostVariation) && settings.ghostSoftness.isFinite && settings.ghostSoftness >= 0 && settings.starburstDensity.isFinite
                    && settings.starburstDensity >= 0 && (settings.starburstGain == 0 || (settings.starburstSharpness.isFinite && settings.starburstSharpness > 0)) && settings.lens.pupil.axialColor.isFinite
                    && settings.lens.pupil.iris.circumradius.isFinite && settings.lens.pupil.iris.circumradius > 0 && settings.lens.pupil.iris.squeeze.isFinite && settings.lens.pupil.iris.squeeze > 0 && spectrum.texture.height == 1
                    && ramps.allSatisfy { ramp in
                        let samples = UInt64(ramp.first)..<(UInt64(ramp.first) + UInt64(ramp.count))
                        return samples.isEmpty || (samples.upperBound <= UInt64(spectrum.count) && (0...0.5).contains(ramp.offset))
                    }, .parameters)
            return ImageGPU.kernel("flare_layer", into: target, reading: [spectrum.texture, visibility], buffers: [.value(settings)])
        case .visibility(let settings, let depth):
            try ImageGPU.match([], target, sampling: [depth])
            try RenderingError.require(settings.radius.isFinite && settings.radius >= 0, .parameters)
            return ImageGPU.kernel("flare_occlusion", into: target, reading: [depth], buffers: [.value(settings)])
        case .occludedRays(let settings, let light, let depth):
            try ImageGPU.match([light], target, sampling: [depth])
            return ImageGPU.kernel("ray_occlusion", into: target, reading: [light, depth], buffers: [.value(settings)])
        case .rays(let settings, let light, let tint):
            try ImageGPU.match([light], target, sampling: [tint.texture])
            try RenderingError.require(
                settings.samples > 0 && settings.falloff.isFinite && settings.falloff >= 0 && settings.reach.isFinite && settings.reach >= 0 && settings.gain.isFinite && settings.gain >= 0
                    && (0...1).contains(settings.jitter), .parameters)
            return ImageGPU.kernel("ray_march", into: target, reading: [light, tint.texture], buffers: [.value(settings)])
        }
    }
}

public enum ImagePointSpread: Sendable {
    case eye(EyeSpread)
    case defocus(DefocusSpread)
    case diffraction(DiffractionSpread)
    case spectralGain(SpectralGain)

    public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
        func requireIris(_ iris: IrisParameters) throws(RenderingError) {
            try RenderingError.require(iris.circumradius.isFinite && iris.circumradius > 0 && iris.squeeze.isFinite && iris.squeeze > 0, .parameters)
        }
        switch self {
        case .eye(let settings):
            try RenderingError.require(settings.degreesPerPixel.isFinite && settings.degreesPerPixel > 0 && settings.block.width > 0 && settings.block.height > 0, .parameters)
            return ImageGPU.kernel("eye_spread", into: target, buffers: [.value(settings)])
        case .defocus(let settings):
            try requireIris(settings.pupil.iris)
            try RenderingError.require(settings.pupil.axialColor.isFinite && (0..<4).allSatisfy { settings.radii[$0].isFinite && settings.radii[$0] >= 0 }, .parameters)
            return ImageGPU.kernel("defocus_spread", into: target, buffers: [.value(settings)])
        case .diffraction(let settings):
            try requireIris(settings.iris)
            try RenderingError.require(settings.radius.isFinite && settings.radius > 0 && (0...1).contains(settings.dispersion), .parameters)
            return ImageGPU.kernel("diffraction_spread", into: target, buffers: [.value(settings)])
        case .spectralGain(let settings):
            try RenderingError.require(settings.width > 0 && settings.knee.isFinite && settings.knee >= 0 && settings.exponent.isFinite, .parameters)
            return ImageGPU.kernel("spectral_gain", into: target, buffers: [.value(settings)])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IrisParameters { package var maximumRadius: Float { circumradius / min(1, squeeze) } }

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
        try RenderingError.require(
            (0...).contains(settings.count) && (0...1).contains(settings.modulation) && settings.first.isFinite && settings.last.isFinite && settings.shift.isFinite, .parameters)
        return ImageGPU.kernel("ghost_copies", into: target, reading: [narrow, wide], buffers: [.value(settings)])
    }

    public static func radiusMagnitudes(from signedRadii: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([signedRadii], target)
        return ImageGPU.kernel("defocus_magnitude", into: target, reading: [signedRadii])
    }

    public static func bokeh(
        _ source: any MTLTexture, radius: any MTLTexture, settings: DefocusGather, into target: any MTLTexture, minimum: (any MTLTexture)? = nil, smoothedMagnitudes: (any MTLTexture)? = nil,
        depth: (any MTLTexture)? = nil, signedRadii: Bool = true
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireMatchingExtent([source, radius] + [smoothedMagnitudes, depth].compactMap(\.self), target)
        try RenderingError.require(
            settings.limit.isFinite && settings.limit >= 0 && (0...1).contains(settings.pupil.barrel) && settings.pupil.swirl.isFinite && settings.pupil.spherical.isFinite && settings.highlights.isFinite && settings.highlights >= 0
                && settings.pupil.axialColor.isFinite && settings.pupil.iris.squeeze.isFinite && settings.pupil.iris.squeeze > 0 && settings.pupil.iris.circumradius.isFinite && settings.pupil.iris.circumradius > 0
                && (0..<4).allSatisfy { settings.channelScale[$0].isFinite && settings.channelScale[$0] >= 0 }, .parameters)
        let adjusted: (passes: [Pass], radius: any MTLTexture) =
            try smoothedMagnitudes.map { smoothed throws(RenderingError) in
                let signed = try ImageGPU.surface(target, format: .r32Float)
                return ([ImageGPU.kernel("defocus_limited", into: signed, reading: [radius, smoothed])], signed)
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
        let gather = ImageGPU.kernel("defocus_gather", into: target, reading: reads, buffers: [.value(record)], indirectReads: indirect)
        return adjusted.passes + nearest.passes + [gather]
    }

    static func minimumValue(in source: any MTLTexture) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let (slots, threads, reach, texel) = (13, 16, 31, MemoryLayout<SIMD4<Float>>.stride)
        let level = min(Int.bitWidth - 1 - max(source.width, source.height).leadingZeroBitCount, slots - 1)
        switch level {
        case 0: return ([], source)
        default:
            let halved = { (length: Int, count: Int) in max(1, length >> count) }
            let images = try (0..<slots).map { index throws(RenderingError) -> (any MTLTexture)? in
                index == level || index == 7 && level > index ? try ImageGPU.surface(source, width: halved(source.width, index), height: halved(source.height, index), format: .r32Float) : nil
            }
            let least = images[level] ?? source
            let tiles = MTLSize(width: halved(source.width, 6), height: halved(source.height, 6), depth: 1)
            let scratch = try source.device.buffer(of: SIMD4<Float>.self, count: 1 + tiles.width * tiles.height, options: .storageModePrivate)
            let reduction = Pass(
                "pyramid_minimum",
                bindings: [
                    .buffer(0): .buffer(scratch), .texture(0): .textures(images), .texture(slots): .texture(source),
                    .threadgroupMemory(0): .threadgroupMemory(texel * (reach * reach + threads * threads + 1))
                ], library: .rendering, grid: .threadgroups(tiles, threadsPerThreadgroup: MTLSize(width: threads, height: threads, depth: 1)))
            let rest = try minimumValue(in: least)
            return ([Pass.fill(scratch, range: 0..<texel, value: 0), reduction] + rest.passes, rest.texture)
        }
    }

    public static func exposure(_ meter: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.requireDisjoint([meter], from: target)
        try RenderingError.require(target.pixelFormat == .r16Float, .pixelFormat(.r16Float))
        try RenderingError.require(target.width == 1 && target.height == 1, .parameters)
        return ImageGPU.kernel("exposure_half", into: target, reading: [meter])
    }
}
