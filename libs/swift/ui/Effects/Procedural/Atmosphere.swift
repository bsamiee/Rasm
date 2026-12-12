public import Encoding
public import Rendering
@unsafe @preconcurrency public import Metal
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

    var parameters: SIMD4<Float> {
        let length = simd_length(direction)
        let forward = length.isFinite && length > 0 ? direction / length : SIMD3(0, 0, 1)
        let radians = simd_clamp(verticalFieldOfView.radians, Double.ulpOfOne, Double.pi.nextDown)
        return SIMD4(forward, Float(tan(radians * 0.5)))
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
        fileprivate let atmosphere: SIMD4<Float>
        fileprivate let ground: SIMD3<Float>
        let scattering: any MTLTexture
    }

    public var air: Air
    public var sun: SIMD3<Float>
    public var exposure: Float
    public var camera: BackgroundCamera

    public init(air: Air = .init(), sun: SIMD3<Float>, exposure: Float = 1, camera: BackgroundCamera = .init()) {
        self.air = air
        self.sun = sun
        self.exposure = exposure
        self.camera = camera
    }

    public func prepare(width: Int = 192, height: Int = 160, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) -> Lookup {
        let device = graph.commandQueue.device
        let session = ComputeEffectSession(device: device)
        let table = try session.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, label: "Atmospheric scattering")
        try VisualShaderParameters([airParameters, SIMD4(air.groundAlbedo, 0)]).encode("prepare_clear_sky", output: table, into: &graph)
        return Lookup(atmosphere: airParameters, ground: air.groundAlbedo, scattering: table)
    }

    public func canReuse(_ table: Lookup) -> Bool { table.atmosphere == airParameters && table.ground == air.groundAlbedo }

    public func encode(
        _ table: Lookup, visibility: (any MTLTexture)? = nil, to output: any MTLTexture, colorSpace: PixelColorSpace? = nil, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        try VisualShaderParameters.require(canReuse(table), "ClearSky", "Solar elevation or atmospheric changes require a new scattering table")
        let function = visibility == nil ? "render_clear_sky" : "render_clear_sky_masked"
        let parameters = VisualShaderParameters([camera.parameters, SIMD4(normalizedSun, max(exposure, 0)), SIMD4(colorSpace?.shaderEncoding ?? 0, 0, 0, 0)])
        try parameters.encode(function, output: output, inputs: [table.scattering] + [visibility].compactMap(\.self), into: &graph)
    }

    @MainActor public func view(table: Lookup, configuration: MetalSurfaceConfiguration = .init()) -> some View {
        MetalSurface<EmptySurfaceState>(
            scheduling: .onDemand { graph, drawable, _, _, _, _ throws(DomainError<MetalPipelineReason>) in try encode(table, to: drawable.texture, colorSpace: configuration.pixels.drawableColorSpace, into: &graph)
            }, configuration: configuration)
    }

    private var normalizedSun: SIMD3<Float> {
        let length = simd_length(sun)
        return length.isFinite && length > 0 ? sun / length : SIMD3(0, 1, 0)
    }

    private var airParameters: SIMD4<Float> { SIMD4(min(max(air.observerAltitude, 0.001), 99), max(air.turbidity, 0), normalizedSun.y, 0) }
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
        altitude: ClosedRange<Float> = 1.4...3.2, coverage: Float = 0.54, density: Float = 2.5, turbulenceScale: Float = 3, wind: SIMD2<Float> = SIMD2(0.015, 0), sun: SIMD3<Float>,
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

    public func encode(to output: any MTLTexture, at time: Double, history: (any MTLTexture)? = nil, historyWeight: Float = 0.8, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        let range = SIMD2(altitude.lowerBound, max(altitude.upperBound, altitude.lowerBound + 0.01))
        let parameters = VisualShaderParameters([
            SIMD4(range.x, range.y, min(max(coverage, 0), 1), max(density, 0)), SIMD4(wind.x, wind.y, Float(time), max(turbulenceScale, 0.001)), SIMD4(sun, max(sunlight, 0)),
            SIMD4(observerAltitude, Float(min(max(steps, 4), 64)), max(maxDistance, 0.01), min(max(historyWeight, 0), 1)), camera.parameters,
            SIMD4(Float(UInt16(truncatingIfNeeded: seed)), Float(seed >> 16), 0, 0)
        ])
        let name = history == nil ? "render_cloud_layer" : "render_cloud_layer_temporal"
        try parameters.encode(name, output: output, inputs: [history].compactMap(\.self), into: &graph)
    }

    public func encodeQuarterSize(width: Int, height: Int, at time: Double, history: (any MTLTexture)? = nil, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        let session = ComputeEffectSession(device: graph.commandQueue.device)
        let output = try session.makeTexture(width: max(1, width / 4), height: max(1, height / 4), pixelFormat: .rgba16Float, label: "Volumetric cloud layer")
        try encode(to: output, at: time, history: history, into: &graph)
        return output
    }
}
