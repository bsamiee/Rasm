internal import EffectsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [VALUES] --------------------------------------------------------------------------

private let terrestrialRadius: Float = 6_360_000

// --- [TYPES] ---------------------------------------------------------------------------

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
            observerAltitude: Float = 160, turbidity: Float = 2, groundAlbedo: SIMD3<Float> = SIMD3(0.18, 0.17, 0.15), planetRadius: Float? = nil, atmosphereHeight: Float = 100_000,
            rayleighScaleHeight: Float = 8_000, aerosolScaleHeight: Float = 1_200, aerosolAsymmetry: Float = 0.76, rayleighScattering: SIMD3<Float> = SIMD3(5.802e-6, 13.558e-6, 33.1e-6),
            aerosolExtinction: Float = 3.996e-6, aerosolAlbedo: Float = 0.9134, ozoneAbsorption: SIMD3<Float> = SIMD3(0.65e-6, 1.881e-6, 0.085e-6), ozonePeakAltitude: Float = 25_000,
            ozoneHalfWidth: Float = 15_000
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

        fileprivate var record: shader_sky_medium {
            let aerosol = max(aerosolExtinction, 0) * max(turbidity, 0)
            return shader_sky_medium(
                ground: simd_clamp(groundAlbedo, .zero, SIMD3(repeating: 1)), rayleigh: pointwiseMax(rayleighScattering, .zero), ozone: pointwiseMax(ozoneAbsorption, .zero),
                scale_heights: pointwiseMax(SIMD2(rayleighScaleHeight, aerosolScaleHeight), .one), ozone_layer: pointwiseMax(SIMD2(ozonePeakAltitude, ozoneHalfWidth), .one),
                aerosol: SIMD2(aerosol * simd_clamp(aerosolAlbedo, 0, 1), aerosol), planet_radius: max(planetRadius, 1), atmosphere_height: max(atmosphereHeight, 1),
                aerosol_asymmetry: simd_clamp(aerosolAsymmetry, -0.99, 0.99))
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
        let air: shader_sky_air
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

    internal var record: shader_sky_air {
        shader_sky_air(
            medium: air.record, irradiance: pointwiseMax(solarIrradiance, .zero), sun: normalizedSun, altitude: max(air.observerAltitude, 0),
            solar_radius: simd_clamp(Float(solarAngularRadius.radians), 0, 0.8), samples: UInt32(min(max(samples, 1), Int(shader_sky_most_samples))))
    }

    private var normalizedSun: SIMD3<Float> {
        let length = simd_length(sun)
        return length.isFinite && length > 0 ? sun / length : SIMD3(0, 1, 0)
    }

    internal func radiance(session: ComputeEffectSession, into graph: inout PassGraph, width: Int = 192, height: Int = 160) throws(RenderingError) -> Radiance {
        let optics = try air.optics(session: session, into: &graph)
        let sky = record
        let format: MTLPixelFormat = session.device.supports32BitFloatFiltering ? .rgba32Float : .rgba16Float
        let tables = try session.resources(of: Radiance.self, for: (air.medium, SIMD4(sky.altitude, sky.sun.y, sky.solar_radius, Float(sky.samples)), sky.irradiance, width, height), in: graph) {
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
        let radius = table.air.solar_radius
        let limb = simd_clamp(solarLimbDarkening, 0, 1)
        let projectedRadius = sin(radius)
        let projectedArea = Float.pi * projectedRadius * projectedRadius * (1 - limb / 3)
        let energy = projectedArea > 0 ? table.air.irradiance / projectedArea : .zero
        let limit = output.pixelFormat == .rgba16Float ? Float(Float16.greatestFiniteMagnitude) : Float.greatestFiniteMagnitude
        let record = shader_clear_sky(
            sun: normalizedSun, solar_radiance: energy, camera: camera.parameters(width: output.width, height: output.height), exposure: max(exposure, 0),
            encoding: colorSpace?.displayEncoding ?? .linear_srgb, solar_radius: showSolarDisc ? radius : 0, limb_darkening: limb, observer_radius: table.air.medium.planet_radius + table.air.altitude,
            output_limit: limit)
        let pass = EffectLibrary.pass("clear_sky", textures: [output] + textures, buffers: [.value(record), .value(table.air.medium)])
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.ClearSky")
    }

    public func panorama(height: Int = 512, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(height > 0, .parameters)
        let maximum = session.device.maximumTexture2DExtent / 2
        try RenderingError.require(height <= maximum, .capacity(height, limit: maximum))
        let table = try radiance(session: session, into: &graph)
        let output = try session.resources(of: shader_clear_sky.self, for: height, in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: 2 * height, height: height, pixelFormat: .rgba32Float, label: "Effects.ClearSky.Panorama")
        }
        try EffectLibrary.encode(
            [EffectLibrary.pass("sky_panorama", textures: [output, table.scattering, table.optics.depth], buffers: [.value(table.air)])], into: &graph, label: "Effects.ClearSky.Panorama")
        return output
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
            .surface(configuration: configuration, cadence: .demand) { textures, frame, graph throws(RenderingError) in
                try sky.encode(to: textures.destination, session: textures.session, into: &graph, colorSpace: frame.context.destination)
            }
        ]
    }
}
