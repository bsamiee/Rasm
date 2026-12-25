internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import Synchronization
internal import simd

// --- [VALUES] --------------------------------------------------------------------------

private let terrestrialRadius: Float = 6360

// --- [TYPES] ---------------------------------------------------------------------------

internal final class PreparedTextures: Sendable {
    let textures: [any MTLTexture]
    private let isReady = Atomic<Bool>(false)

    init(_ textures: [any MTLTexture]) { self.textures = textures }

    func fill(in graph: inout PassGraph, label: String, _ passes: [Pass]) throws(RenderingError) {
        switch isReady.load(ordering: .acquiring) {
        case true: ()
        case false:
            try graph.prepare(
                textures[0], onSubmission: { self.isReady.store(true, ordering: .releasing) }, { graph throws(RenderingError) in try EffectLibrary.encode(passes, into: &graph, label: label) })
        }
    }
}

@MemberwiseInit(.public) public struct BackgroundCamera: Equatable, Sendable {
    public var direction: SIMD3<Float> = SIMD3(0, 0, 1)
    public var verticalFieldOfView: Angle = .degrees(50)

    internal var record: SkyCameraRecord {
        let length = simd_length(direction)
        let forward = length.isFinite && length > 0 ? direction / length : SIMD3(0, 0, 1)
        let radians = simd_clamp(verticalFieldOfView.radians, Double.ulpOfOne, Double.pi.nextDown)
        return SkyCameraRecord(direction: forward, spread: Float(tan(radians * 0.5)))
    }
}

@MemberwiseInit(.public) public struct ClearSky: Equatable, Sendable {
    public struct Air: Hashable, Sendable {
        public var observerAltitude: Float
        public var turbidity: Float
        public var groundAlbedo: SIMD3<Float>
        public var planetRadius: Float
        public var atmosphereHeight: Float
        public var rayleighScaleHeight: Float
        public var aerosolScaleHeight: Float
        public var aerosolAsymmetry: Float
        public var rayleighScattering: SIMD3<Float>
        public var aerosolExtinction: Float
        public var aerosolAlbedo: Float
        public var ozoneAbsorption: SIMD3<Float>
        public var ozonePeakAltitude: Float
        public var ozoneHalfWidth: Float

        public init(
            observerAltitude: Float = 0.16, turbidity: Float = 2, groundAlbedo: SIMD3<Float> = SIMD3(0.18, 0.17, 0.15), planetRadius: Float? = nil, atmosphereHeight: Float = 100,
            rayleighScaleHeight: Float = 8, aerosolScaleHeight: Float = 1.2, aerosolAsymmetry: Float = 0.76, rayleighScattering: SIMD3<Float> = SIMD3(0.005802, 0.013558, 0.033100),
            aerosolExtinction: Float = 0.003996, aerosolAlbedo: Float = 0.9134, ozoneAbsorption: SIMD3<Float> = SIMD3(0.000650, 0.001881, 0.000085), ozonePeakAltitude: Float = 25,
            ozoneHalfWidth: Float = 15
        ) {
            self.observerAltitude = observerAltitude
            self.turbidity = turbidity
            self.groundAlbedo = groundAlbedo
            self.planetRadius = planetRadius ?? terrestrialRadius
            self.atmosphereHeight = atmosphereHeight
            self.rayleighScaleHeight = rayleighScaleHeight
            self.aerosolScaleHeight = aerosolScaleHeight
            self.aerosolAsymmetry = aerosolAsymmetry
            self.rayleighScattering = rayleighScattering
            self.aerosolExtinction = aerosolExtinction
            self.aerosolAlbedo = aerosolAlbedo
            self.ozoneAbsorption = ozoneAbsorption
            self.ozonePeakAltitude = ozonePeakAltitude
            self.ozoneHalfWidth = ozoneHalfWidth
        }

        fileprivate var medium: Self {
            var profile = self
            profile.observerAltitude = 0
            return profile
        }

        fileprivate var record: SkyMediumRecord {
            let aerosol = max(aerosolExtinction, 0) * max(turbidity, 0)
            return SkyMediumRecord(
                ground: simd_clamp(groundAlbedo, .zero, SIMD3(repeating: 1)), rayleigh: pointwiseMax(rayleighScattering, .zero), ozone: pointwiseMax(ozoneAbsorption, .zero),
                scaleHeights: pointwiseMax(SIMD2(rayleighScaleHeight, aerosolScaleHeight), SIMD2(repeating: 0.001)), ozoneLayer: SIMD2(ozonePeakAltitude, max(ozoneHalfWidth, 0.001)),
                aerosol: SIMD2(aerosol * simd_clamp(aerosolAlbedo, 0, 1), aerosol), planetRadius: max(planetRadius, 1), atmosphereHeight: max(atmosphereHeight, 0.002),
                aerosolAsymmetry: simd_clamp(aerosolAsymmetry, -0.99, 0.99))
        }

        internal func optics(session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> Optics {
            let format: MTLPixelFormat = session.device.supports32BitFloatFiltering ? .rgba32Float : .rgba16Float
            let tables = try session.resources(of: Self.self, for: medium, in: graph) { allocator throws(RenderingError) in
                PreparedTextures([
                    try allocator.texture(width: 256, height: 96, pixelFormat: format, label: "Atmospheric optical depth"),
                    try allocator.texture(width: 48, height: 32, pixelFormat: format, label: "Atmospheric multiple scattering")
                ])
            }
            let optics = Optics(depth: tables.textures[0], scattered: tables.textures[1])
            try tables.fill(
                in: &graph, label: "Effects.ClearSky.optics",
                [
                    EffectLibrary.pass("atmosphere_optical_depth", textures: [optics.depth], buffers: [.value(record)]),
                    EffectLibrary.pass("atmosphere_multiple_scattering", textures: [optics.scattered, optics.depth], buffers: [.value(record)])
                ])
            return optics
        }
    }

    internal struct Optics: Sendable {
        let depth: any MTLTexture
        let scattered: any MTLTexture
    }

    internal struct Radiance: Sendable {
        let optics: Optics
        let air: SkyAirRecord
        let scattering: any MTLTexture
    }

    public var sun: SIMD3<Float>
    public var air: Air = .init()
    public var exposure: Float = 1
    public var camera: BackgroundCamera = .init()
    public var samples: Int = 24
    public var solarAngularRadius: Angle = .radians(0.00465)
    public var solarIrradiance: SIMD3<Float> = SIMD3(repeating: 14)
    public var solarLimbDarkening: Float = 0.6
    public var showSolarDisc: Bool = true

    fileprivate var record: SkyAirRecord {
        SkyAirRecord(
            medium: air.record, irradiance: pointwiseMax(solarIrradiance, .zero), sun: normalizedSun, altitude: max(air.observerAltitude, 0),
            solarRadius: Float(simd_clamp(solarAngularRadius.radians, 0, Double.pi / 4)), samples: UInt32(min(max(samples, 4), 256)))
    }

    private var normalizedSun: SIMD3<Float> {
        let length = simd_length(sun)
        return length.isFinite && length > 0 ? sun / length : SIMD3(0, 1, 0)
    }

    internal func radiance(session: ComputeEffectSession, into graph: inout PassGraph, width: Int = 192, height: Int = 160) throws(RenderingError) -> Radiance {
        let optics = try air.optics(session: session, into: &graph)
        let sky = record
        let format: MTLPixelFormat = session.device.supports32BitFloatFiltering ? .rgba32Float : .rgba16Float
        let tables = try session.resources(of: Radiance.self, for: (air.medium, SIMD4(sky.altitude, sky.sun.y, sky.solarRadius, Float(sky.samples)), sky.irradiance, width, height), in: graph) {
            allocator throws(RenderingError) in PreparedTextures([try allocator.texture(width: width, height: height, pixelFormat: format, label: "Atmospheric radiance")])
        }
        let scattering = tables.textures[0]
        try tables.fill(in: &graph, label: "Effects.ClearSky.scattering", [EffectLibrary.pass("clear_sky_scattering", textures: [scattering, optics.depth, optics.scattered], buffers: [.value(sky)])])
        return Radiance(optics: optics, air: sky, scattering: scattering)
    }

    public func encode(
        to output: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph, visibility: (any MTLTexture)? = nil, colorSpace: PixelColorSpace? = nil
    ) throws(RenderingError) {
        let table = try radiance(session: session, into: &graph)
        let textures = [table.scattering, visibility, table.optics.depth]
        let radius = table.air.solarRadius
        let limb = simd_clamp(solarLimbDarkening, 0, 1)
        let projectedRadius = sin(radius)
        let projectedArea = Float.pi * projectedRadius * projectedRadius * (1 - limb / 3)
        let energy = projectedArea > 0 ? table.air.irradiance / projectedArea : .zero
        let limit = output.pixelFormat == .rgba16Float ? Float(Float16.greatestFiniteMagnitude) : Float.greatestFiniteMagnitude
        let record = ClearSkyRecord(
            camera: camera.record, sun: normalizedSun, solarRadiance: energy, exposure: max(exposure, 0), encoding: colorSpace?.displayEncoding ?? .linearSRGB, solarRadius: showSolarDisc ? radius : 0,
            limbDarkening: limb, observerRadius: table.air.medium.planetRadius + table.air.altitude, outputLimit: limit)
        let pass = EffectLibrary.pass(visibility == nil ? "clear_sky" : "clear_sky_masked", textures: [output] + textures, buffers: [.value(record), .value(table.air.medium)])
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.ClearSky")
    }

    @MainActor public func view(configuration: MetalSurfaceConfiguration = .init()) -> some View {
        Color.clear.surfaceEffect(SkySurface(sky: self, configuration: configuration.with { $0.drawableAccess = .shaderReadWrite }))
    }
}

private struct SkySurface: SurfaceEffect {
    let sky: ClearSky
    let configuration: MetalSurfaceConfiguration

    func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] {
        [
            .surface(configuration: configuration, cadence: .demand) { graph, drawable, _, _, live, _, session throws(RenderingError) in
                try sky.encode(to: drawable.texture, session: session, into: &graph, colorSpace: live.destination)
            }
        ]
    }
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
    public var maxDistance: Float?
    public var atmosphere: ClearSky.Air
    public var scatteringAlbedo: Float
    public var forwardAsymmetry: Float
    public var backwardAsymmetry: Float
    public var forwardShare: Float
    public var shadowSteps: Int
    public var shadingScale: Float
    public var historyOffset: SIMD2<Float>
    public var historyRejection: Float
    public var camera: BackgroundCamera
    public var seed: UInt32

    public init(
        sun: SIMD3<Float>, genus: Genus = .cumulus, altitude: ClosedRange<Float>? = nil, coverage: Float = 0.54, density: Float = 2.5, turbulenceScale: Float = 3, edgeErosion: Float = 0.23,
        wind: SIMD2<Float> = SIMD2(0.015, 0), sunlight: Float = 7, steps: Int = 32, maxDistance: Float? = nil, atmosphere: ClearSky.Air = .init(), camera: BackgroundCamera = .init(), seed: UInt32 = 0,
        shadingScale: Float = 1, historyOffset: SIMD2<Float> = .zero, historyRejection: Float = 1, scatteringAlbedo: Float = 0.998, forwardAsymmetry: Float = 0.62, backwardAsymmetry: Float = -0.25,
        forwardShare: Float = 0.84, shadowSteps: Int = 8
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
        self.atmosphere = atmosphere
        self.scatteringAlbedo = scatteringAlbedo
        self.forwardAsymmetry = forwardAsymmetry
        self.backwardAsymmetry = backwardAsymmetry
        self.forwardShare = forwardShare
        self.shadowSteps = shadowSteps
        self.shadingScale = shadingScale
        self.historyOffset = historyOffset
        self.historyRejection = historyRejection
        self.camera = camera
        self.seed = seed
    }

    public func encode(
        to output: any MTLTexture, at time: Double, session: ComputeEffectSession, into graph: inout PassGraph, history: (any MTLTexture)? = nil, historyWeight: Float = 0.8,
        resolutionScale: Double = 0.5, sky: ClearSky? = nil
    ) throws(RenderingError) {
        try RenderingError.require(resolutionScale.isFinite && resolutionScale > 0 && resolutionScale <= 1, .parameters)
        let lighting = try lighting(sky, session: session, into: &graph)
        switch resolutionScale {
        case 1: try march(to: output, at: time, history: history, historyWeight: historyWeight, lighting: lighting, session: session, into: &graph)
        default:
            let layer = try sampled(
                width: output.width, height: output.height, scale: resolutionScale, at: time, history: history, historyWeight: historyWeight, lighting: lighting, session: session, into: &graph)
            try EffectLibrary.encode([EffectLibrary.pass("cloud_resolve", textures: [output, layer])], into: &graph, label: "Effects.CloudLayer.resolve")
        }
    }

    public func encodeQuarterSize(
        width: Int, height: Int, at time: Double, session: ComputeEffectSession, into graph: inout PassGraph, history: (any MTLTexture)? = nil, sky: ClearSky? = nil
    ) throws(RenderingError) -> any MTLTexture {
        let lighting = try lighting(sky, session: session, into: &graph)
        return try sampled(width: width, height: height, scale: 0.25, at: time, history: history, historyWeight: 0.8, lighting: lighting, session: session, into: &graph)
    }

    private func lighting(_ sky: ClearSky?, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> (optics: ClearSky.Optics, air: SkyAirRecord) {
        let sky = sky ?? ClearSky(sun: sun, air: atmosphere, solarIrradiance: SIMD3(repeating: max(sunlight, 0)))
        return (try sky.air.optics(session: session, into: &graph), sky.record)
    }

    private func sampled(
        width: Int, height: Int, scale: Double, at time: Double, history: (any MTLTexture)?, historyWeight: Float, lighting: (optics: ClearSky.Optics, air: SkyAirRecord),
        session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let (width, height) = (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
        let layers = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
            try (0..<2).map { layer throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Effects.CloudLayer.\(layer)") }
        }
        let output = history.map { StorageIdentity.overlaps($0, layers[0]) } == true ? layers[1] : layers[0]
        try march(to: output, at: time, history: history, historyWeight: historyWeight, lighting: lighting, session: session, into: &graph)
        return output
    }

    private func march(
        to output: any MTLTexture, at time: Double, history: (any MTLTexture)?, historyWeight: Float, lighting: (optics: ClearSky.Optics, air: SkyAirRecord), session: ComputeEffectSession,
        into graph: inout PassGraph
    ) throws(RenderingError) {
        let travel = SIMD2<Float>(SIMD2<Double>(wind) * time)
        let ground = lighting.air.medium.planetRadius
        let chord: (Float) -> Float = { height in sqrt(max(0, height * (2 * ground + height))) }
        let reach = maxDistance ?? (chord(altitude.upperBound) + chord(lighting.air.altitude))
        try RenderingError.require(
            [travel.x, travel.y, altitude.lowerBound, altitude.upperBound, coverage, density, turbulenceScale, edgeErosion, reach, historyWeight].allSatisfy(\.isFinite), .parameters)
        let jitter = history == nil ? 0 : Float(time.truncatingRemainder(dividingBy: 1))
        let record = CloudsRecord(
            camera: camera.record, base: SIMD2(altitude.lowerBound, max(altitude.upperBound, altitude.lowerBound + 0.01)), travel: travel, coverage: simd_clamp(coverage, 0, 1),
            density: max(density, 0), turbulence: max(turbulenceScale, 0.001), reach: max(reach, 0.01), steps: UInt32(min(max(steps, 4), 128)), seed: seed,
            erosion: simd_clamp(edgeErosion, 0, 1), jitter: jitter, shadowSteps: UInt32(min(max(shadowSteps, 2), 64)), octaves: 4, profile: genus.profile,
            scatteringAlbedo: simd_clamp(scatteringAlbedo, 0, 1),
            phase: SIMD3(simd_clamp(forwardAsymmetry, -0.99, 0.99), simd_clamp(backwardAsymmetry, -0.99, 0.99), simd_clamp(forwardShare, 0, 1)))
        let quality = shadingScale.isFinite ? min(max(shadingScale, 0.25), 2) : 1
        let side = min(128, Int((Float(max(48, (max(output.width, output.height) + 7) / 8)) * quality).rounded(.up)))
        let slices = Int((Float(max(8, Int(record.steps) / 2)) * quality).rounded(.up))
        let shading = try session.resources(of: CloudsRecord.self, for: (side, slices), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: side, height: slices, pixelFormat: .rgba16Float, label: "Effects.CloudLayer.Shading", depth: side)
        }
        let parameters = [Pass.Argument.value(record), Pass.Argument.value(lighting.air)]
        let shade = EffectLibrary.pass("cloud_shading", textures: [shading], buffers: parameters)
        let current = try history.map { _ throws(RenderingError) in
            try session.resources(of: AccumulationParameters.self, for: (output.width, output.height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: output.width, height: output.height, pixelFormat: .rgba16Float, label: "Effects.CloudLayer.Current")
            }
        }
        let march = EffectLibrary.pass("cloud_layer", textures: [current ?? output, shading, lighting.optics.depth, lighting.optics.scattered], buffers: parameters)
        let accumulation = AccumulationParameters(historyWeight: historyWeight, clip: 1.25 / (historyRejection.isFinite ? max(historyRejection, 1e-3) : 1))
        let accumulate = history.map { EffectLibrary.pass("cloud_history", textures: [output, current, $0], buffers: [.value(accumulation), .value(historyOffset)]) }
        try EffectLibrary.encode([shade, march] + [accumulate].compactMap(\.self), into: &graph, label: "Effects.CloudLayer")
    }
}
