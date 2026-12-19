internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

private let terrestrialRadius: Float = 6360

public struct BackgroundCamera: Equatable, Sendable {
    public var direction: SIMD3<Float>
    public var verticalFieldOfView: Angle

    public init(direction: SIMD3<Float> = SIMD3(0, 0, 1), verticalFieldOfView: Angle = .degrees(50)) {
        self.direction = direction
        self.verticalFieldOfView = verticalFieldOfView
    }

    internal var record: SkyCameraRecord {
        let length = simd_length(direction)
        let forward = length.isFinite && length > 0 ? direction / length : SIMD3(0, 0, 1)
        let radians = simd_clamp(verticalFieldOfView.radians, Double.ulpOfOne, Double.pi.nextDown)
        return SkyCameraRecord(direction: forward, spread: Float(tan(radians * 0.5)))
    }
}

public struct ClearSky: Equatable, Sendable {
    public struct Air: Equatable, Sendable {
        public var observerAltitude: Float
        public var turbidity: Float
        public var groundAlbedo: SIMD3<Float>
        public var planetRadius: Float
        public var atmosphereHeight: Float
        public var rayleighScaleHeight: Float
        public var aerosolScaleHeight: Float
        public var aerosolAsymmetry: Float

        public init(
            observerAltitude: Float = 0.16, turbidity: Float = 2, groundAlbedo: SIMD3<Float> = SIMD3(0.18, 0.17, 0.15), planetRadius: Float? = nil, atmosphereHeight: Float = 100,
            rayleighScaleHeight: Float = 8, aerosolScaleHeight: Float = 1.2, aerosolAsymmetry: Float = 0.76
        ) {
            self.observerAltitude = observerAltitude
            self.turbidity = turbidity
            self.groundAlbedo = groundAlbedo
            self.planetRadius = planetRadius ?? terrestrialRadius
            self.atmosphereHeight = atmosphereHeight
            self.rayleighScaleHeight = rayleighScaleHeight
            self.aerosolScaleHeight = aerosolScaleHeight
            self.aerosolAsymmetry = aerosolAsymmetry
        }
    }

    public struct Lookup: Sendable {
        fileprivate let air: Air
        fileprivate let sunHeight: Float
        fileprivate let samples: UInt32
        let scattering: any MTLTexture
    }

    public var air: Air
    public var sun: SIMD3<Float>
    public var exposure: Float
    public var camera: BackgroundCamera
    public var samples: Int
    public var solarAngularRadius: Angle
    public var solarRadiance: SIMD3<Float>

    public init(
        sun: SIMD3<Float>, air: Air = .init(), exposure: Float = 1, camera: BackgroundCamera = .init(), samples: Int = 24, solarAngularRadius: Angle = .radians(0.00465),
        solarRadiance: SIMD3<Float> = SIMD3(18, 16.4, 13)
    ) {
        self.air = air
        self.sun = sun
        self.exposure = exposure
        self.camera = camera
        self.samples = samples
        self.solarAngularRadius = solarAngularRadius
        self.solarRadiance = solarRadiance
    }

    public func prepare(into graph: inout PassGraph, width: Int = 192, height: Int = 160) throws(RenderingError) -> Lookup {
        let session = ComputeEffectSession(device: graph.commandQueue.device)
        let table = try session.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, label: "Atmospheric scattering")
        let atmosphere = max(air.atmosphereHeight, 0.002)
        let record = SkyAirRecord(
            ground: air.groundAlbedo, altitude: min(max(air.observerAltitude, 0.001), min(atmosphere - 0.001, 0.99 * atmosphere)), turbidity: max(air.turbidity, 0), sun: normalizedSun.y,
            samples: sampleCount, scale_heights: pointwiseMax(SIMD2(air.rayleighScaleHeight, air.aerosolScaleHeight), SIMD2(repeating: Float.ulpOfOne)), planet_radius: max(air.planetRadius, 1),
            atmosphere_height: atmosphere, aerosol_asymmetry: min(max(air.aerosolAsymmetry, -0.99), 0.99))
        try EffectLibrary.encode([EffectLibrary.pass("clear_sky_scattering", textures: [table], buffers: [.value(record)])], into: &graph, label: "Effects.ClearSky.scattering")
        return Lookup(air: air, sunHeight: record.sun, samples: record.samples, scattering: table)
    }

    public func canReuse(_ table: Lookup) -> Bool { table.air == air && table.sunHeight == normalizedSun.y && table.samples == sampleCount }

    public func encode(_ table: Lookup, to output: any MTLTexture, into graph: inout PassGraph, visibility: (any MTLTexture)? = nil, colorSpace: PixelColorSpace? = nil) throws(RenderingError) {
        try RenderingError.require(canReuse(table), .parameters)
        try output.validateField(inputs: [table.scattering, visibility].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        let radius = Float(min(max(solarAngularRadius.radians, 0), Double.pi / 4))
        let radiance = pointwiseMax(solarRadiance, SIMD3<Float>.zero)
        let record = ClearSkyRecord(
            camera: camera.record, sun: normalizedSun, exposure: max(exposure, 0), encoding: colorSpace?.displayEncoding ?? .linearSRGB, solar_radius: radius, solar_radiance: radiance)
        let pass = EffectLibrary.pass(visibility == nil ? "clear_sky" : "clear_sky_masked", textures: [output, table.scattering, visibility], buffers: [.value(record)])
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.ClearSky")
    }

    @MainActor public func view(table: Lookup, configuration: MetalSurfaceConfiguration = .init()) -> some View {
        MetalSurface<EmptySurfaceState>(
            scheduling: .onDemand { graph, drawable, _, _, _, _ throws(RenderingError) in try encode(table, to: drawable.texture, into: &graph, colorSpace: configuration.pixels.drawableColorSpace) },
            configuration: configuration)
    }

    private var normalizedSun: SIMD3<Float> {
        let length = simd_length(sun)
        return length.isFinite && length > 0 ? sun / length : SIMD3(0, 1, 0)
    }

    private var sampleCount: UInt32 { UInt32(min(max(samples, 4), 256)) }
}

public struct CloudLayer: Equatable, Sendable {
    public enum Genus: Equatable, Sendable {
        case cumulus
        case stratus
        case cirrus

        fileprivate var altitude: ClosedRange<Float> {
            switch self {
            case .cumulus: 1.4...3.2
            case .stratus: 0.5...0.95
            case .cirrus: 6...8
            }
        }

        fileprivate var profile: SIMD4<Float> {
            switch self {
            case .cumulus: SIMD4(0.14, 0.49, 0.72, 0.72)
            case .stratus: SIMD4(0.1, 0.75, 0.38, 0.38)
            case .cirrus: SIMD4(0.3, 0.45, 0.25, 1.25)
            }
        }
    }

    public var genus: Genus
    public var altitude: ClosedRange<Float>
    public var coverage: Float
    public var density: Float
    public var turbulenceScale: Float
    public var edgeErosion: Float
    public var wind: SIMD2<Float>
    public var sun: SIMD3<Float>
    public var sunlight: Float
    public var steps: Int
    public var maxDistance: Float
    public var observerAltitude: Float
    public var planetRadius: Float
    public var shadingScale: Float
    public var historyOffset: SIMD2<Float>
    public var historyRejection: Float
    public var camera: BackgroundCamera
    public var seed: UInt32

    public init(
        sun: SIMD3<Float>, genus: Genus = .cumulus, altitude: ClosedRange<Float>? = nil, coverage: Float = 0.54, density: Float = 2.5, turbulenceScale: Float = 3, edgeErosion: Float = 0.23,
        wind: SIMD2<Float> = SIMD2(0.015, 0), sunlight: Float = 7, steps: Int = 32, maxDistance: Float = 70, observerAltitude: Float = 0.16, camera: BackgroundCamera = .init(), seed: UInt32 = 0,
        planetRadius: Float? = nil, shadingScale: Float = 1, historyOffset: SIMD2<Float> = .zero, historyRejection: Float = 1
    ) {
        self.genus = genus
        self.altitude = altitude ?? genus.altitude
        self.coverage = coverage
        self.density = density
        self.turbulenceScale = turbulenceScale
        self.edgeErosion = edgeErosion
        self.wind = wind
        self.sun = sun
        self.sunlight = sunlight
        self.steps = steps
        self.maxDistance = maxDistance
        self.observerAltitude = observerAltitude
        self.planetRadius = planetRadius ?? terrestrialRadius
        self.shadingScale = shadingScale
        self.historyOffset = historyOffset
        self.historyRejection = historyRejection
        self.camera = camera
        self.seed = seed
    }

    public func encode(
        to output: any MTLTexture, at time: Double, into graph: inout PassGraph, history: (any MTLTexture)? = nil, historyWeight: Float = 0.8, resolutionScale: Double = 0.5,
        session: ComputeEffectSession? = nil
    ) throws(RenderingError) {
        try output.validateWrite(inputs: [history].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        try RenderingError.require(resolutionScale.isFinite && resolutionScale > 0 && resolutionScale <= 1, .parameters)
        let session = session ?? ComputeEffectSession(device: output.device)
        switch resolutionScale {
        case 1: try march(to: output, at: time, history: history, historyWeight: historyWeight, session: session, into: &graph)
        default:
            let layer = try sampled(width: output.width, height: output.height, scale: resolutionScale, at: time, history: history, historyWeight: historyWeight, session: session, into: &graph)
            try EffectLibrary.encode([EffectLibrary.pass("cloud_resolve", textures: [output, layer])], into: &graph, label: "Effects.CloudLayer.resolve")
        }
    }

    private func march(to output: any MTLTexture, at time: Double, history: (any MTLTexture)?, historyWeight: Float, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError)
    {
        let travel = SIMD2<Float>(SIMD2<Double>(wind) * time)
        try RenderingError.require(
            [travel.x, travel.y, altitude.lowerBound, altitude.upperBound, coverage, density, turbulenceScale, edgeErosion, sunlight, observerAltitude, maxDistance, historyWeight].allSatisfy(
                \.isFinite), .parameters)
        let jitter = history == nil ? 0 : Float(time.truncatingRemainder(dividingBy: 1))
        let record = CloudsRecord(
            camera: camera.record, sun: sun, base: SIMD2(altitude.lowerBound, max(altitude.upperBound, altitude.lowerBound + 0.01)), travel: travel, coverage: min(max(coverage, 0), 1),
            density: max(density, 0), turbulence: max(turbulenceScale, 0.001), sunlight: max(sunlight, 0), altitude: observerAltitude, reach: max(maxDistance, 0.01),
            history: min(max(historyWeight, 0), 1), steps: UInt32(min(max(steps, 4), 64)), seed: seed, erosion: min(max(edgeErosion, 0), 1), jitter: jitter, profile: genus.profile,
            history_offset: historyOffset, planet_radius: planetRadius.isFinite ? max(planetRadius, 1) : terrestrialRadius, history_rejection: historyRejection.isFinite ? max(historyRejection, 0) : 1)
        let quality = shadingScale.isFinite ? min(max(shadingScale, 0.25), 2) : 1
        let side = min(128, Int((Float(max(48, (max(output.width, output.height) + 7) / 8)) * quality).rounded(.up)))
        let slices = Int((Float(max(8, Int(record.steps) / 2)) * quality).rounded(.up))
        let shading = try session.resources(of: CloudsRecord.self, for: (side, slices), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: side, height: slices, pixelFormat: .rg16Float, label: "Effects.CloudLayer.Shading", depth: side)
        }
        let parameters = Pass.Argument.value(record)
        let shade = EffectLibrary.pass("cloud_shading", textures: [shading], buffers: [parameters])
        let march = EffectLibrary.pass(history == nil ? "cloud_layer" : "cloud_layer_temporal", textures: [output, shading, history], buffers: [parameters])
        try EffectLibrary.encode([shade, march], into: &graph, label: "Effects.CloudLayer")
    }

    public func encodeQuarterSize(
        width: Int, height: Int, at time: Double, session: ComputeEffectSession, into graph: inout PassGraph, history: (any MTLTexture)? = nil
    ) throws(RenderingError) -> any MTLTexture { try sampled(width: width, height: height, scale: 0.25, at: time, history: history, historyWeight: 0.8, session: session, into: &graph) }

    private func sampled(
        width: Int, height: Int, scale: Double, at time: Double, history: (any MTLTexture)?, historyWeight: Float, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let (width, height) = (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
        let layers = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
            try (0..<2).map { layer throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Effects.CloudLayer.\(layer)") }
        }
        let output = history.map { StorageIdentity.overlaps($0, layers[0]) } == true ? layers[1] : layers[0]
        try output.validateWrite(inputs: [history].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        try march(to: output, at: time, history: history, historyWeight: historyWeight, session: session, into: &graph)
        return output
    }
}
