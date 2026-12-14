internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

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

        public init(observerAltitude: Float = 0.16, turbidity: Float = 2, groundAlbedo: SIMD3<Float> = SIMD3(0.18, 0.17, 0.15)) {
            self.observerAltitude = observerAltitude
            self.turbidity = turbidity
            self.groundAlbedo = groundAlbedo
        }
    }

    public struct Lookup: Sendable {
        fileprivate let air: Air
        fileprivate let sunHeight: Float
        let scattering: any MTLTexture
    }

    public var air: Air
    public var sun: SIMD3<Float>
    public var exposure: Float
    public var camera: BackgroundCamera

    public init(sun: SIMD3<Float>, air: Air = .init(), exposure: Float = 1, camera: BackgroundCamera = .init()) {
        self.air = air
        self.sun = sun
        self.exposure = exposure
        self.camera = camera
    }

    public func prepare(into graph: inout PassGraph, width: Int = 192, height: Int = 160) throws(RenderingError) -> Lookup {
        let session = ComputeEffectSession(device: graph.commandQueue.device)
        let table = try session.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, label: "Atmospheric scattering")
        let record = SkyAirRecord(ground: air.groundAlbedo, altitude: min(max(air.observerAltitude, 0.001), 99), turbidity: max(air.turbidity, 0), sun: normalizedSun.y)
        try EffectLibrary.encode([EffectLibrary.pass("clear_sky_scattering", textures: [table], buffers: [.value(record)])], into: &graph, label: "Effects.ClearSky.scattering")
        return Lookup(air: air, sunHeight: normalizedSun.y, scattering: table)
    }

    public func canReuse(_ table: Lookup) -> Bool { table.air == air && table.sunHeight == normalizedSun.y }

    public func encode(_ table: Lookup, to output: any MTLTexture, into graph: inout PassGraph, visibility: (any MTLTexture)? = nil, colorSpace: PixelColorSpace? = nil) throws(RenderingError) {
        try RenderingError.require(canReuse(table), .parameters)
        try output.validateField(inputs: [table.scattering, visibility].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        let record = ClearSkyRecord(camera: camera.record, sun: normalizedSun, exposure: max(exposure, 0), encoding: colorSpace?.displayEncoding ?? .linearSRGB)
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
}

public struct CloudLayer: Equatable, Sendable {
    public var altitude: ClosedRange<Float>
    public var coverage: Float
    public var density: Float
    public var turbulenceScale: Float
    public var wind: SIMD2<Float>
    public var sun: SIMD3<Float>
    public var sunlight: Float
    public var steps: Int
    public var maxDistance: Float
    public var observerAltitude: Float
    public var camera: BackgroundCamera
    public var seed: UInt32

    public init(
        sun: SIMD3<Float>, altitude: ClosedRange<Float> = 1.4...3.2, coverage: Float = 0.54, density: Float = 2.5, turbulenceScale: Float = 3, wind: SIMD2<Float> = SIMD2(0.015, 0),
        sunlight: Float = 7, steps: Int = 32, maxDistance: Float = 70, observerAltitude: Float = 0.16, camera: BackgroundCamera = .init(), seed: UInt32 = 0
    ) {
        self.altitude = altitude
        self.coverage = coverage
        self.density = density
        self.turbulenceScale = turbulenceScale
        self.wind = wind
        self.sun = sun
        self.sunlight = sunlight
        self.steps = steps
        self.maxDistance = maxDistance
        self.observerAltitude = observerAltitude
        self.camera = camera
        self.seed = seed
    }

    public func encode(to output: any MTLTexture, at time: Double, into graph: inout PassGraph, history: (any MTLTexture)? = nil, historyWeight: Float = 0.8) throws(RenderingError) {
        try output.validateField(inputs: [history].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        let travel = SIMD2<Float>(SIMD2<Double>(wind) * time)
        let record = CloudsRecord(
            camera: camera.record, sun: sun, base: SIMD2(altitude.lowerBound, max(altitude.upperBound, altitude.lowerBound + 0.01)), travel: travel, coverage: min(max(coverage, 0), 1),
            density: max(density, 0), turbulence: max(turbulenceScale, 0.001), sunlight: max(sunlight, 0), altitude: observerAltitude, reach: max(maxDistance, 0.01),
            history: min(max(historyWeight, 0), 1), steps: UInt32(min(max(steps, 4), 64)), seed: seed)
        let pass = EffectLibrary.pass(history == nil ? "cloud_layer" : "cloud_layer_temporal", textures: [output, history], buffers: [.value(record)])
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.CloudLayer")
    }

    public func encodeQuarterSize(
        width: Int, height: Int, at time: Double, session: ComputeEffectSession, into graph: inout PassGraph, history: (any MTLTexture)? = nil
    ) throws(RenderingError) -> any MTLTexture {
        let (width, height) = (max(1, width / 4), max(1, height / 4))
        let layers = try session.resources(of: Self.self, for: (width, height), in: graph) { () throws(RenderingError) in
            try (0..<2).map { layer throws(RenderingError) in try session.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, label: "Effects.CloudLayer.\(layer)") }
        }
        let output = history === layers[0] ? layers[1] : layers[0]
        try encode(to: output, at: time, into: &graph, history: history)
        return output
    }
}
