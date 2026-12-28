internal import Algorithms
internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageLightPath: Sendable {
    public static func visibility(_ record: Flare_occlusion, through depth: any MTLTexture) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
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
            return (visible, measured + [ImageGPU.kernel("image_sum", into: columns, reading: [aperture]), ImageGPU.kernel("image_sum", into: visible, reading: [columns])])
        }
    }

    public static func reflections(of faces: [Lens_face], on device: any MTLDevice) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        try RenderingError.require(2...Lens_prescription.maximumFaces ~= faces.count, .capacity(faces.count, limit: Lens_prescription.maximumFaces))
        var lens = Lens_prescription()
        lens.count = UInt32(faces.count)
        withUnsafeMutableBytes(of: &lens.faces) { bytes in faces.withUnsafeBytes { source in unsafe bytes.copyMemory(from: source) } }
        return try reflections(of: lens, on: device)
    }

    public static func reflections(of lens: Lens_prescription, on device: any MTLDevice) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        let faces = Int(lens.count)
        try RenderingError.require(2...Lens_prescription.maximumFaces ~= faces, .capacity(faces, limit: Lens_prescription.maximumFaces))
        let table = try ImageGPU.texture(on: device, width: Lens_prescription.reflectionColumns, height: faces * (faces - 1) / 2, format: .rgba32Float, storage: .private, usage: [.shaderRead, .shaderWrite])
        return (table, [ImageGPU.kernel("lens_ghosts", into: table, buffers: [.value(lens)])])
    }
}

public struct DefocusLevels: Sendable {
    private static let widestGather: Float = 5

    fileprivate let colors: [any MTLTexture]
    fileprivate let radii: [any MTLTexture]
    fileprivate let depths: [any MTLTexture]
    fileprivate let gathered: [any MTLTexture]
    fileprivate let near: (any MTLTexture)?

    fileprivate var finest: Int { colors.count - gathered.count }

    public init(
        _ settings: Defocus_gather, width: Int, height: Int, isUniform: Bool = false, hasDepth: Bool = false, signedRadii: Bool = true,
        texture: (MTLTextureDescriptor) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) {
        let widest = max(1, settings.reach / Self.widestGather)
        let deepest = max(0, Int.bitWidth - min(width, height).leadingZeroBitCount - 7)
        let count = widest.isFinite ? min(deepest, Int(log2(widest).rounded(.up))) : 0
        func surface(_ level: Int, _ format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, width >> level), height: max(1, height >> level), mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            return try texture(descriptor)
        }
        let levels = 1..<(count + 1)
        colors = try levels.map { level throws(RenderingError) in try surface(level, .rgba16Float) }
        radii = try levels.map { level throws(RenderingError) in try surface(level, .r32Float) }
        depths = try levels.prefix(hasDepth ? count : 0).map { level throws(RenderingError) in try surface(level, .r32Float) }
        let selected = levels.suffix(isUniform ? 1 : 2)
        gathered = try selected.map { level throws(RenderingError) in try surface(level, .rgba16Float) }
        near = try (signedRadii ? selected.first : nil).map { level throws(RenderingError) in try surface(level, .rgba16Float) }
    }

    fileprivate func limit(at level: Int, height: Int, settings: Defocus_gather) -> Float {
        let scaled = settings.limit * (Float(colors[level].height) / Float(height))
        return level < colors.count - 1 ? min(scaled, Self.widestGather / (settings.reach / settings.limit)) : scaled
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension metal_iris_parameters {
    package var maximumRadius: Float { circumradius / min(1, squeeze) }

    fileprivate var isUsable: Bool { circumradius.isFinite && circumradius > 0 && squeeze.isFinite && squeeze > 0 && blades <= iris_most_blades }
}

extension Lens_pupil { fileprivate var isUsable: Bool { iris.isUsable && axial_color.isFinite && spherical.isFinite && coma.isFinite && astigmatism.isFinite && (0...1).contains(barrel) && swirl.isFinite } }

extension Defocus_gather { fileprivate var reach: Float { limit * pupil.iris.maximumRadius * channel_scale.max() } }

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

    public static func bloom(
        _ source: any MTLTexture, into target: any MTLTexture, levels: Int, core: Float = 1, falloff: Float = 0.25, tint: SIMD3<Float> = SIMD3(repeating: 1), outlierSuppressionLevels: Int = 1,
        outermostWeight: Float = 1
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        try RenderingError.require(
            levels >= 0 && core.isFinite && core >= 0 && (0...8).contains(falloff) && outlierSuppressionLevels >= 0 && (0...1).contains(outermostWeight) && (0..<3).allSatisfy { tint[$0].isFinite },
            .parameters)
        let extents = sequence(first: (source.width, source.height)) { size in size == (1, 1) ? nil : ((size.0 + 1) / 2, (size.1 + 1) / 2) }.dropFirst().prefix(levels)
        let precision: MTLPixelFormat = source.pixelFormat == .rgba32Float || target.pixelFormat == .rgba32Float ? .rgba32Float : .rgba16Float
        let pyramid = [source] + (try extents.map { size throws(RenderingError) in try ImageGPU.surface(target, width: size.0, height: size.1, format: precision) })
        let downsample = pyramid.adjacentPairs().enumerated().map { index, level in
            ImageGPU.kernel("bloom_downsample", into: level.1, reading: [level.0], buffers: [.value(Bloom_downsample(weighted: index < outlierSuppressionLevels ? 1 : 0))])
        }
        switch pyramid.count {
        case 1: return [.copy(from: source, to: target)]
        default:
            let mergeTargets = [target] + (try pyramid.dropFirst().dropLast().map { image throws(RenderingError) in try ImageGPU.surface(image, format: precision) }) + pyramid.suffix(1)
            let decay = exp2f(-falloff)
            let halos = sequence(first: decay * (levels == pyramid.count - 1 ? outermostWeight : 1)) { decay * (1 + $0) }
            let merge = zip(pyramid.indices.dropLast().reversed(), halos).map { index, halo in
                let color = index == 0 ? tint : SIMD3(repeating: 1)
                let weight = halo == 0 ? 0 : halo / (halo + (index == 0 ? core : 1))
                let settings = Bloom_merge(weight: weight, tint: .init(x: color.x, y: color.y, z: color.z))
                return ImageGPU.kernel("bloom_merge", into: mergeTargets[index], reading: [pyramid[index], mergeTargets[index + 1]], buffers: [.value(settings)])
            }
            return downsample + merge
        }
    }

    public static func ghosts(narrow: any MTLTexture, wide: any MTLTexture, into target: any MTLTexture, settings: Ghost_copies) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([narrow, wide], target)
        try RenderingError.require(
            (0...).contains(settings.count) && (0...1).contains(settings.modulation) && settings.first.isFinite && settings.last.isFinite && settings.shift.isFinite, .parameters)
        return [ImageGPU.kernel("ghost_copies", into: target, reading: [narrow, wide], buffers: [.value(settings)])]
    }

    public static func radiusMagnitudes(from signedRadii: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([signedRadii], target)
        return [ImageGPU.kernel("defocus_magnitude", into: target, reading: [signedRadii])]
    }

    public static func defocus(
        _ source: any MTLTexture, radius: any MTLTexture, settings: Defocus_gather, into target: any MTLTexture, minimum: (any MTLTexture)? = nil, smoothedMagnitudes: (any MTLTexture)? = nil,
        depth: (any MTLTexture)? = nil, signedRadii: Bool = true, levels provided: DefocusLevels? = nil
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireMatchingExtent([source, radius] + [smoothedMagnitudes, depth].compactMap(\.self), target)
        try RenderingError.require(
            settings.limit.isFinite && settings.limit >= 0 && settings.pupil.isUsable && settings.highlights.isFinite && settings.highlights >= 0
                && (0..<4).allSatisfy { settings.channel_scale[$0].isFinite && settings.channel_scale[$0] >= 0 }, .parameters)
        let adjusted: (passes: [Pass], radius: any MTLTexture) =
            try smoothedMagnitudes.map { smoothed throws(RenderingError) in
                let signed = try ImageGPU.surface(target, format: .r32Float)
                return ([ImageGPU.kernel("defocus_limited", into: signed, reading: [radius, smoothed])], signed)
            } ?? ([], radius)
        func gather(
            _ source: any MTLTexture, _ radius: any MTLTexture, _ depth: (any MTLTexture)?, _ settings: Defocus_gather, minimum: (any MTLTexture)?, into target: any MTLTexture,
            near: (any MTLTexture)? = nil
        ) throws(RenderingError) -> [Pass] {
            let side = 2 * Int(min(settings.reach, Float(Defocus_gather.reachLimit)).rounded(.up)) + 1
            try ImageGPU.requireWork(side * side, into: target)
            let nearest: (passes: [Pass], texture: (any MTLTexture)?) =
                switch (signedRadii, minimum) {
                case (false, _): ([], nil)
                case (true, let provided?): ([], provided)
                case (true, nil): try nearestRadii(in: radius, reach: settings.reach)
                }
            let reads = [source, radius, nearest.texture]
            let indirect = depth.map { [$0] } ?? []
            try ImageGPU.requireDisjoint(reads.compactMap(\.self) + indirect, from: target)
            let record = ImageGPU.attach(settings, [(\.depth, depth)])
            let function = near == nil ? "defocus_gather" : "defocus_layers"
            return nearest.passes + [ImageGPU.kernel(function, into: target, alsoWriting: [near].compactMap(\.self), reading: reads, buffers: [.value(record)], indirectReads: indirect)]
        }
        let levels =
            switch provided {
            case let provided?: provided
            case nil:
                try DefocusLevels(settings, width: target.width, height: target.height, hasDepth: depth != nil, signedRadii: signedRadii) { descriptor throws(RenderingError) in
                    try target.device.texture(descriptor)
                }
            }
        try RenderingError.require(levels.depths.count == (depth == nil ? 0 : levels.colors.count), .requiredInput)
        switch (levels.gathered.first, levels.gathered.last) {
        case (let fine?, let coarse?):
            let near = signedRadii ? levels.near : nil
            try RenderingError.require(!signedRadii || near != nil, .requiredInput)
            let colors = [source] + levels.colors
            let radii = [adjusted.radius] + levels.radii
            let depths = depth.map { [$0] + levels.depths } ?? []
            let reduced = levels.colors.indices.map { index in
                ImageGPU.kernel(
                    depth == nil ? "defocus_reduce" : "defocus_reduce_guided", into: colors[index + 1], alsoWriting: [radii[index + 1]] + depths.dropFirst(index + 1).prefix(1),
                    reading: [colors[index], radii[index]] + depths.dropFirst(index).prefix(1))
            }
            let gathered = try levels.gathered.enumerated().map { index, result throws(RenderingError) in
                let level = levels.finest + index
                var scaled = settings
                scaled.limit = levels.limit(at: level, height: target.height, settings: settings)
                return try gather(levels.colors[level], levels.radii[level], depth == nil ? nil : levels.depths[level], scaled, minimum: nil, into: result, near: index == 0 ? near : nil)
            }
            let resolved = ImageGPU.kernel("defocus_resolve", into: target, reading: [source, adjusted.radius, fine, coarse, near], buffers: [.value(settings.channel_scale)])
            return adjusted.passes + reduced + gathered.flatMap(\.self) + [resolved]
        default: return try adjusted.passes + gather(source, adjusted.radius, depth, settings, minimum: minimum, into: target)
        }
    }

    private static func nearestRadii(in radii: any MTLTexture, reach: Float) throws(RenderingError) -> (passes: [Pass], texture: (any MTLTexture)?) {
        let level = Int(log2(min(reach, Float(Defocus_gather.reachLimit)) + 1).rounded(.up))
        let isResolved = level < ImagePyramid.slots && max(radii.width, radii.height) >> level >= 2
        let nearest = try isResolved ? ImagePyramid.level(level, of: radii, reduction: .minimum, format: .r32Float) : ImagePyramid.least(in: radii)
        return (nearest.passes, nearest.texture)
    }

    public static func exposure(_ meter: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireDisjoint([meter], from: target)
        try RenderingError.require(target.pixelFormat == .r16Float, .pixelFormat(.r16Float))
        try RenderingError.require(target.width == 1 && target.height == 1, .parameters)
        return [ImageGPU.kernel("present_copy", into: target, reading: [meter])]
    }
}

// --- [LIGHT] ---------------------------------------------------------------------------

extension Flare_layer: ImageKernel {
    public static let function = "flare_layer"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        let limit = Int(flare_ghost_limit)
        try RenderingError.require(Int(ghost_count) <= limit, .capacity(Int(ghost_count), limit: limit))
        try RenderingError.require(
            bar_falloff.isFinite && bar_falloff >= 0 && ghost_count >= 0 && (ghost_count == 0 || (ghost_spacing.isFinite && ghost_spacing > 0)) && (0...1).contains(ghost_variation)
                && ghost_softness.isFinite && ghost_softness >= 0 && starburst_density.isFinite && starburst_density >= 0
                && (starburst_gain == 0 || (starburst_sharpness.isFinite && starburst_sharpness >= 0)) && lens.pupil.isUsable, .parameters)
    }

    public func passes(spectrum: ImageColorTable, visibility: (any MTLTexture)? = nil, reflections: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let ramps = [spectra.hotspot, spectra.starburst, spectra.bar, spectra.ring, spectra.ghosts]
        try RenderingError.require(
            spectrum.texture.height == 1
                && ramps.allSatisfy { (ramp: Flare_ramp) in
                    let samples = UInt64(ramp.first)..<(UInt64(ramp.first) + UInt64(ramp.count))
                    return samples.isEmpty || (samples.upperBound <= UInt64(spectrum.count) && (0...0.5).contains(ramp.offset))
                }, .parameters)
        try ImageGPU.match([], target, sampling: [spectrum.texture, visibility, reflections].compactMap(\.self))
        return [try Pass(self, into: target, reading: [spectrum.texture, visibility], attaching: [(\.reflections, reflections)])]
    }

    public func passes(
        spectrum: ImageColorTable, occludedBy depth: any MTLTexture, reflections: (any MTLTexture)? = nil, radius: Float? = nil, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        let aperture = Flare_occlusion(anchor: anchor, radius: radius ?? hotspot_size * Float(min(target.width, target.height)))
        let visible = try ImageLightPath.visibility(aperture, through: depth)
        return try visible.passes + passes(spectrum: spectrum, visibility: visible.texture, reflections: reflections, into: target)
    }
}

extension Flare_occlusion: ImageKernel {
    public static let function = "flare_occlusion"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(radius.isFinite && radius >= 0, .parameters) }

    public func passes(through depth: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, sampling: [depth])] }
}

extension Ray_occlusion: ImageKernel {
    public static let function = "ray_occlusion"

    public func passes(from light: any MTLTexture, through depth: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [light], sampling: [depth])]
    }
}

extension Ray_march: ImageKernel {
    public static let function = "ray_march"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        let limit = Int(ray_sample_limit)
        try RenderingError.require(1...limit ~= Int(samples), .capacity(Int(samples), limit: limit))
        try RenderingError.require(
            falloff.isFinite && falloff >= 0 && reach.isFinite && reach >= 0 && gain.isFinite && gain >= 0 && (0...1).contains(jitter) && density.isFinite && density >= 0, .parameters)
    }

    public func passes(from light: any MTLTexture, tint: ImageColorTable? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([light], target, sampling: [tint?.texture].compactMap(\.self))
        return [try Pass(self, into: target, reading: [light, tint?.texture])]
    }
}

// --- [LEAKS]

extension Light_leak: ImageKernel {
    public static let function = "light_leak"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        let limit = Int(leak_opening_limit)
        try RenderingError.require(Int(openings) <= limit, .capacity(Int(openings), limit: limit))
        try RenderingError.require([exposure, peak, transmission, angle, place, scatter, width, distance, reach, variation, drift, time].allSatisfy(\.isFinite), .parameters)
    }

    public func passes(over picture: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, matching: [picture])] }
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

extension Spectral_gain: ImageKernel {
    public static let function = "spectral_gain"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(width > 0 && knee.isFinite && knee >= 0 && exponent.isFinite, .parameters) }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}
