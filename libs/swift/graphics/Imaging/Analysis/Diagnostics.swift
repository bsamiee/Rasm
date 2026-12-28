public import Color
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageSampling: Sendable {
    public static func normalScores(of source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        return [ImageGPU.kernel("normal_scores", into: target, reading: [source])]
    }

    public static func paletteLabels(of source: any MTLTexture, means: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [means])
        try RenderingError.require(target.pixelFormat == .rgba32Float, .pixelFormat(.rgba32Float))
        return [ImageGPU.kernel("palette_labels", into: target, reading: [source, means])]
    }

    public static func skyKey(of source: any MTLTexture, profile: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [profile])
        try RenderingError.require(profile.width >= 4 && profile.height >= 1, .parameters)
        return [ImageGPU.kernel("sky_key", into: target, reading: [source, profile])]
    }

    public static func coarseSky(from key: any MTLTexture) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
        let stride = Sky_profile.coarseStride
        let coarse = try ImageGPU.surface(key, width: (key.width - 1) / stride + 1, height: (key.height - 1) / stride + 1)
        return (coarse, try coarseSky(from: key, into: coarse))
    }

    public static func coarseSky(from key: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([], target, sampling: [key])
        return [ImageGPU.kernel("sky_coarse", into: target, reading: [key])]
    }

    public static func skyMatte(of source: any MTLTexture, key: any MTLTexture, reached: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source, key], target, sampling: [reached])
        return [ImageGPU.kernel("sky_matte", into: target, reading: [source, key, reached])]
    }

    public static func refinedSky(of source: any MTLTexture, matte: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target, sampling: [matte])
        return [ImageGPU.kernel("sky_refine", into: target, reading: [source, matte])]
    }
}

public enum ImageScope: Sendable {
    public static func histogram(
        from source: any MTLTexture, into target: any MTLTexture, binsPerStop: Float, exposure: (reference: Float, firstStop: Float)? = nil, luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights,
        alpha: metal_pixel_alpha = .straight
    ) throws(RenderingError) -> [Pass] {
        let resolveName: String =
            switch target.pixelFormat {
            case .rgba32Uint: "histogram_integer_counts"
            case .rgba32Float: "histogram_counts"
            default: throw RenderingError.unmet(.pixelFormat(target.pixelFormat))
            }
        let (reference, origin) = exposure ?? (1, 0)
        let floor = reference * exp2(origin)
        try ImageGPU.requireCompatible([source], target)
        try RenderingError.require(target.height == 1 && binsPerStop.isFinite && binsPerStop > 0 && reference.isFinite && reference > 0 && floor.isNormal, .parameters)
        let settings = Histogram_accumulate(
            luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), bins_per_stop: binsPerStop, bins: UInt32(target.width), floor: floor, reference: reference, origin: origin,
            linear_span: exposure == nil ? 1 : 0, alpha: alpha)
        let counters = try target.device.buffer(of: SIMD4<UInt32>.self, count: target.width)
        let clear = Pass.fill(counters, range: 0..<counters.length, value: 0)
        let extent = MTLSize(width: source.width, height: source.height, depth: 1)
        let accumulate = Pass("histogram_accumulate", bindings: Pass.bindings([source], buffers: [.value(settings), nil, .buffer(counters)]), library: .rendering, grid: .threads(extent))
        let resolve = ImageGPU.kernel(resolveName, into: target, buffers: [nil, nil, .buffer(counters)])
        return [clear, accumulate, resolve]
    }

    public static func digest(of source: any MTLTexture, using renderer: Renderer) async throws(RenderingError) -> SIMD4<UInt32> {
        let sums = try renderer.device.buffer(copying: SIMD4<UInt32>.zero)
        let size = MTLSize(width: source.width, height: source.height, depth: 1)
        _ = try await renderer.run([Pass("texture_digest", bindings: Pass.bindings([source], buffers: [.buffer(sums)]), library: .rendering, grid: .threads(size))])
        return unsafe sums.contents().load(as: SIMD4<UInt32>.self)
    }

    fileprivate static func requireCoordinates(width: Int32, height: Int32, in target: any MTLTexture) throws(RenderingError) {
        let limit = 1 << (Float.significandBitCount + 1)
        try RenderingError.require(target.pixelFormat == .rgba32Float, .pixelFormat(.rgba32Float))
        try RenderingError.require(width > 0 && height > 0, .parameters)
        try RenderingError.require(Int(width) * Int(height) <= limit, .capacity(Int(width) * Int(height), limit: limit))
    }
}

// --- [SAMPLES] -------------------------------------------------------------------------

extension Luminance_samples: SingleImageKernel { public static let function = "luminance_samples" }

extension Color_samples: SingleImageKernel {
    public static let function = "color_samples"

    public func passes(from source: any MTLTexture, reference: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, function: "difference_samples", into: target, matching: [source, reference])]
    }
}

extension Clipping_samples: SingleImageKernel { public static let function = "clipping_samples" }

extension Spans_parameters: SingleImageKernel { public static let function = "spans" }

extension Chromatic_band: SingleImageKernel {
    public static let function = "chromatic_band"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require([gain, luminance_power, chroma_power, offset].allSatisfy(\.isFinite), .parameters) }
}

extension Metering_samples: ImageKernel {
    public static let function = "metering_samples"

    public func passes(from source: any MTLTexture, bounds: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(bounds.width >= 2, .parameters)
        return [try ImageGPU.pass(self, into: target, matching: [source], sampling: [bounds])]
    }
}

extension Exposure_adaptation: ImageKernel {
    public static let function = "exposure_adapted"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(elapsed.isFinite && brightening.isFinite && darkening.isFinite && !least.isNaN && least <= most, .parameters)
    }

    public func passes(from measured: any MTLTexture, previous: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [measured, previous])]
    }
}

extension Reduced_value: ImageKernel {
    public static let function = "reduced_value"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(target.width == 1 && target.height == 1, .parameters) }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(source.width >= 2, .parameters)
        return [try ImageGPU.pass(self, into: target, sampling: [source])]
    }
}

extension Tile_tones_parameters: ImageKernel {
    public static let function = "tile_tones"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(columns > 0 && rows > 0 && target.width == Int(columns) && target.height == Int(rows) && (0...1).contains(low) && (0...1).contains(high) && low <= high, .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let tiles = MTLSize(width: target.width, height: target.height, depth: 1)
        let (pixels, most) = (((source.width - 1) / tiles.width + 1) * ((source.height - 1) / tiles.height + 1), Int(tile_tone_pixels))
        try RenderingError.require(pixels <= most, .capacity(pixels, limit: most))
        return [try ImageGPU.pass(self, into: target, sampling: [source], grid: .threadgroups(tiles, threadsPerThreadgroup: MTLSize(width: min(pixels, Int(tile_tone_threads)), height: 1, depth: 1)))]
    }
}

extension Chart_patches: ImageKernel {
    public static let function = "chart_patches"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(target.height == 1 && columns > 0 && target.width.isMultiple(of: Int(columns)) && taps_across > 0 && taps_down > 0 && sides.x > 0 && sides.y > 0, .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, sampling: [source])] }
}

// --- [LIGHTING] ------------------------------------------------------------------------

extension Lighting_levels: SingleImageKernel { public static let function = "lighting_levels" }

extension Lighting_gradients: ImageKernel {
    public static let function = "lighting_gradients"

    public func passes(from source: any MTLTexture, across: any MTLTexture, down: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [source, across, down])]
    }
}

extension Lighting_band: ImageKernel {
    public static let function = "lighting_band"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(low >= 0 && high >= low, .parameters) }

    public func passes(from source: any MTLTexture, levels: any MTLTexture, ranks: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(Int(high) < ranks.width, .parameters)
        return [try ImageGPU.pass(self, into: target, matching: [source, levels], sampling: [ranks])]
    }
}

// --- [KEYS] ----------------------------------------------------------------------------

extension Sky_profile: ImageKernel {
    public static let function = "sky_profile"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(target.width == 4 && target.height == 1 && band.isFinite && band > 0 && band <= 1, .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let grid = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: Sky_profile.threadCount, height: 1, depth: 1))
        return [try ImageGPU.pass(self, into: target, sampling: [source], grid: grid)]
    }
}

extension Sky_sweep: ImageKernel {
    public static let function = "sky_sweep"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(axis < 4 && (0...1).contains(retention), .parameters) }

    public func passes(from source: any MTLTexture, reached: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let extent = axis < 2 ? MTLSize(width: 1, height: target.height, depth: 1) : MTLSize(width: target.width, height: 1, depth: 1)
        return [try ImageGPU.pass(self, into: target, matching: [source, reached], grid: .threads(extent))]
    }
}

extension Peak_key: ImageKernel {
    public static let function = "peak_key"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(stops.isFinite && within.isFinite && within >= 0, .parameters) }

    public func passes(
        from source: any MTLTexture, finest: any MTLTexture, fine: any MTLTexture, coarse: any MTLTexture, coarsest: any MTLTexture, brightest: any MTLTexture, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, matching: [source, finest, fine, coarse, coarsest], sampling: [brightest])] }
}

extension Level_key: ImageKernel {
    public static let function = "level_key"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(softness.isFinite && softness >= 0, .parameters) }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, matching: [source])] }
}

extension Geometry_key: ImageKernel {
    public static let function = "geometry_key"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(low.isFinite && high.isFinite, .parameters) }

    public func passes(from source: any MTLTexture, depth: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [source, depth ?? source])]
    }
}

// --- [SCOPES] --------------------------------------------------------------------------

extension Waveform_parameters: SingleImageKernel {
    public static let function = "waveform"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try ImageScope.requireCoordinates(width: width, height: height, in: target) }
}

extension Plane_scope: SingleImageKernel {
    public static let function = "plane_scope"

    public static func vectorscope(width: Int32, height: Int32, toYPbPr transform: metal_packed_float4x4, magnification: Float) -> Self {
        let place = simd_float4x4(.zero, SIMD4(magnification, 0, 0, 0), SIMD4(0, magnification, 0, 0), SIMD4(0.5, 0.5, 0, 1))
        return Self(width: width, height: height, placing: transform, by: place)
    }

    public static func chromaticity(width: Int32, height: Int32, toXYZ transform: metal_packed_float4x4) -> Self {
        Self(width: width, height: height, placing: transform, by: simd_float4x4(SIMD4(1, 0, 0, 1), SIMD4(0, 1, 0, 1), SIMD4(0, 0, 0, 1), .zero))
    }

    private init(width: Int32, height: Int32, placing color: metal_packed_float4x4, by place: simd_float4x4) {
        let columns = (place * simd_float4x4(color.rows.0, color.rows.1, color.rows.2, color.rows.3)).columns
        self.init(width: width, height: height, to_plane: metal_packed_float4x4(rows: (columns.0, columns.1, columns.2, columns.3)))
    }

    public func validate(into target: any MTLTexture) throws(RenderingError) { try ImageScope.requireCoordinates(width: width, height: height, in: target) }
}
