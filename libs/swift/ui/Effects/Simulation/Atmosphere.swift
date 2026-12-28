public import EffectsLayout
public import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ReconstructionLayout
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import Synchronization
internal import simd

// --- [VALUES] --------------------------------------------------------------------------

private let terrestrialRadius: Float = 6_360_000

// --- [TYPES] ---------------------------------------------------------------------------

internal final class PreparedTextures: Sendable {
    let textures: [any MTLTexture]
    private let isReady = Atomic<Bool>(false)

    init(_ textures: [any MTLTexture]) { self.textures = textures }

    func isAvailable(in graph: borrowing PassGraph) -> Bool { isReady.load(ordering: .acquiring) || graph.isPrepared(textures[0]) }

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

    public func parameters(width: Int, height: Int) -> metal_camera_parameters {
        let length = simd_length(direction)
        let forward = length.isFinite && length > 0 ? direction / length : SIMD3(0, 0, 1)
        let level = simd_cross(SIMD3(0, 1, 0), forward)
        let right = simd_length_squared(level) > 1e-8 ? simd_normalize(level) : SIMD3(1, 0, 0)
        let up = simd_cross(forward, right)
        let radians = simd_clamp(verticalFieldOfView.radians, Double.ulpOfOne, Double.pi.nextDown)
        let window = Float(2 * tan(radians * 0.5))
        return metal_camera_parameters(
            view_to_world: metal_packed_float4x4(rows: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(-forward, 0), SIMD4(0, 0, 0, 1))),
            lens: metal_projection_parameters(
                kind: .rectilinear, upright: 1, width: UInt32(max(1, width)), height: UInt32(max(1, height)), across: .clamp, down: .clamp, center: .zero,
                size: SIMD2(window * Float(width) / Float(max(1, height)), window), has_distortion: 0, distortion: .init(), sweep: 0, focal_ratio: 0, panini: .zero, alpha: 0))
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

    fileprivate var record: shader_sky_air {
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

@MemberwiseInit(.public) public struct CloudLayer: Sendable {
    @MemberwiseInit(.public) public struct Scene: Sendable {
        public var depth: any MTLTexture
        public var view: metal_depth_view
    }

    @MemberwiseInit(.public) public struct Haze: Sendable {
        public let radiance: any MTLTexture
        public let transmission: any MTLTexture
        public let sunlight: any MTLTexture
    }

    public struct TemporalFrame: Sendable {
        public let picture: any MTLTexture
        fileprivate let moments: any MTLTexture
        fileprivate let settings: metal_cloud_frame
        fileprivate let radius: Float
        fileprivate let seeds: SIMD2<UInt32>
        fileprivate let sample: UInt32
        fileprivate let time: Double
        fileprivate let queue: any MTL4CommandQueue
        fileprivate let revision: UInt64
        fileprivate let prepared: PreparedTextures
    }

    @MemberwiseInit(.public) public struct History: Sendable {
        public var previous: TemporalFrame? = nil
        public var halfLife: Float = 0.05
        public var deviations: Float = 1.25
    }

    public var sun: SIMD3<Float>
    public var cloud: metal_cloud_parameters = .humilis
    public var origin: SIMD2<Float> = .zero
    public var wind: SIMD2<Float> = SIMD2(15, 0)
    public var sunlight: Float = 7
    public var steps: Int = 32
    public var octaves: Int = 4
    public var maxDistance: Float? = nil
    public var dropDiameter: Float = 1.5e-5
    public var atmosphere: ClearSky.Air = .init()
    public var shadowSteps: Int = 32
    public var nearSteps: Int = 4
    public var shadowGrowth: Float = 2
    public var shadingScale: Float = 1
    public var camera: BackgroundCamera = .init()
    public var seed: UInt32 = 0

    // --- [PASSES]

    @discardableResult public func encode(
        to output: any MTLTexture, at time: Double, session: ComputeEffectSession, into graph: inout PassGraph, history: History? = nil, resolutionScale: Double = 0.5, sky: ClearSky? = nil,
        scene: Scene? = nil
    ) throws(RenderingError) -> TemporalFrame? {
        try RenderingError.require(resolutionScale.isFinite && resolutionScale > 0 && resolutionScale <= 1, .parameters)
        let light = try light(sky, session: session, into: &graph)
        switch (resolutionScale, history) {
        case (1, nil): return try march(to: output, moments: nil, at: time, history: nil, light: light, scene: scene, session: session, into: &graph)
        default:
            let layer = try sampled(width: output.width, height: output.height, scale: resolutionScale, at: time, history: history, light: light, scene: scene, session: session, into: &graph)
            try EffectLibrary.encode([EffectLibrary.pass("cloud_resolve", textures: [output, layer.picture])], into: &graph, label: "Effects.CloudLayer.resolve")
            return layer.temporal
        }
    }

    public func encodeQuarterSize(
        width: Int, height: Int, at time: Double, session: ComputeEffectSession, into graph: inout PassGraph, history: History? = nil, sky: ClearSky? = nil
    ) throws(RenderingError) -> (picture: any MTLTexture, temporal: TemporalFrame?) {
        let light = try light(sky, session: session, into: &graph)
        return try sampled(width: width, height: height, scale: 0.25, at: time, history: history, light: light, scene: nil, session: session, into: &graph)
    }

    public func shading(
        at time: Double, session: ComputeEffectSession, into graph: inout PassGraph, sky: ClearSky? = nil
    ) throws(RenderingError) -> (shading: any MTLTexture, record: metal_cloud_layer) {
        let light = try light(sky, session: session, into: &graph)
        let record = try record(at: time, light: light)
        return (try shade(record, light: light, longest: 1_024, session: session, into: &graph), record)
    }

    public func haze(over scene: Scene, at time: Double, session: ComputeEffectSession, into graph: inout PassGraph, sky: ClearSky? = nil) throws(RenderingError) -> Haze {
        let light = try light(sky, session: session, into: &graph)
        let record = try record(at: time, light: light, camera: scene.view.camera)
        let stored = try shade(record, light: light, longest: max(scene.depth.width, scene.depth.height), session: session, into: &graph)
        let haze = try session.resources(of: Haze.self, for: (scene.depth.width, scene.depth.height), in: graph) { allocator throws(RenderingError) in
            let planes = try ["Radiance", "Transmission", "Sunlight"].map { label throws(RenderingError) in
                try allocator.texture(width: scene.depth.width, height: scene.depth.height, pixelFormat: .rgba16Float, label: "Effects.Air.\(label)")
            }
            return Haze(radiance: planes[0], transmission: planes[1], sunlight: planes[2])
        }
        let pass = EffectLibrary.pass(
            "air_layer",
            textures: [haze.radiance, haze.transmission, haze.sunlight, scene.depth, light.optics.depth, light.optics.scattered, stored],
            buffers: [.value(record), .value(light.air), .value(scene.view)])
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.Air")
        return haze
    }

    private func light(_ sky: ClearSky?, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> (optics: ClearSky.Optics, air: shader_sky_air) {
        let sky = sky ?? ClearSky(sun: sun, air: atmosphere, solarIrradiance: SIMD3(repeating: max(sunlight, 0)))
        return (try sky.air.optics(session: session, into: &graph), sky.record)
    }

    private func sampled(
        width: Int, height: Int, scale: Double, at time: Double, history: History?, light: (optics: ClearSky.Optics, air: shader_sky_air), scene: Scene?, session: ComputeEffectSession,
        into graph: inout PassGraph
    ) throws(RenderingError) -> (picture: any MTLTexture, temporal: TemporalFrame?) {
        let (width, height) = (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
        let frames = try session.resources(of: TemporalFrame.self, for: (width, height, history != nil), in: graph) { allocator throws(RenderingError) in
            try (0..<(history == nil ? 1 : 2)).map { _ throws(RenderingError) in
                (
                    picture: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Effects.CloudLayer.Picture"),
                    moments: try history.map { _ throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: .rg32Float, label: "Effects.CloudLayer.Moments") }
                )
            }
        }
        let target = frames.first { frame in frame.picture !== history?.previous?.picture } ?? frames[0]
        return (target.picture, try march(to: target.picture, moments: target.moments, at: time, history: history, light: light, scene: scene, session: session, into: &graph))
    }

    private func record(at time: Double, light: (optics: ClearSky.Optics, air: shader_sky_air), camera: metal_camera_parameters? = nil, sample: UInt32 = 0) throws(RenderingError) -> metal_cloud_layer
    {
        let eye = camera?.view_to_world.rows.3 ?? .zero
        let offset = SIMD2<Double>(origin) - SIMD2(Double(eye.x), Double(eye.z))
        let travel = SIMD2<Float>(offset + SIMD2<Double>(wind) * time)
        let ground = light.air.medium.planet_radius
        let chord: (Float) -> Float = { height in (height * (2 * ground + height)).squareRoot() }
        let reach = maxDistance ?? (chord(max(0, cloud.condensation + cloud.condensation_spread + cloud.growth)) + chord(light.air.altitude))
        try RenderingError.require(
            [travel.x, travel.y, reach, shadowGrowth, dropDiameter, cloud.condensation, cloud.growth, cloud.spacing, cloud.radius].allSatisfy(\.isFinite) && dropDiameter > 0 && cloud.spacing > 0,
            .parameters)
        let march = metal_march_parameters(samples: UInt32(min(max(steps, 1), Int(cloud_most_steps))), octaves: UInt32(min(max(octaves, 0), Int(metal_march_most_octaves))), growth: 1, cutoff: 0.01)
        return metal_cloud_layer(
            cloud: cloud, march: march, travel: travel, diameter: simd_clamp(dropDiameter, 1.5e-6, 50e-6), reach: simd_clamp(reach, 1, 1e6),
            shadow_steps: UInt32(min(max(shadowSteps, 1), Int(cloud_most_shadow_steps))), near_steps: UInt32(min(max(nearSteps, 1), Int(cloud_most_near_steps))),
            shadow_growth: simd_clamp(shadowGrowth, 0.125, 8), frame: sample, seed: metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: metal_cloud_layer.self))
    }

    private func shade(
        _ record: metal_cloud_layer, light: (optics: ClearSky.Optics, air: shader_sky_air), longest: Int, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let quality = shadingScale.isFinite ? min(max(shadingScale, 0.25), 2) : 1
        let side = min(128, Int((Float(max(48, (longest + 7) / 8)) * quality).rounded(.up)))
        let slices = Int((Float(max(8, Int(record.march.samples) / 2)) * quality).rounded(.up))
        let shading = try session.resources(of: metal_cloud_layer.self, for: (side, slices), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: side, height: slices, pixelFormat: .rgba16Float, label: "Effects.CloudLayer.Shading", depth: side)
        }
        let pass = EffectLibrary.pass("cloud_shading", textures: [shading], buffers: [.value(record), .value(light.air)])
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.CloudLayer.shading")
        return shading
    }

    private func march(
        to output: any MTLTexture, moments: (any MTLTexture)?, at time: Double, history: History?, light: (optics: ClearSky.Optics, air: shader_sky_air), scene: Scene?,
        session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> TemporalFrame? {
        let view =
            scene?.view
            ?? metal_depth_view(camera: camera.parameters(width: output.width, height: output.height), depth: metal_depth_coding(scale: 1, offset: 0, empty: 0, reciprocal: 0), jitter: .zero)
        let radius = light.air.medium.planet_radius
        let seeds = SIMD2(cloud.seed, seed)
        let revision = graph.historyRevision
        let previous: TemporalFrame? =
            switch history {
            case let history? where history.halfLife > 0:
                history.previous.flatMap { held in
                    let fits = held.time < time && held.seeds == seeds && held.radius == radius && held.queue === graph.commandQueue && held.revision == revision
                    return fits && held.prepared.isAvailable(in: graph) ? held : nil
                }
            default: nil
            }
        let record = try record(at: time, light: light, camera: view.camera, sample: previous.map { $0.sample &+ 1 } ?? 0)
        let shading = try shade(record, light: light, longest: max(output.width, output.height), session: session, into: &graph)
        let frame = metal_cloud_frame(view: view, travel: record.travel, altitude: light.air.altitude)
        let current = try previous.map { _ throws(RenderingError) in
            try session.resources(of: metal_accumulation.self, for: (output.width, output.height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: output.width, height: output.height, pixelFormat: .rgba16Float, label: "Effects.CloudLayer.Current")
            }
        }
        let march = EffectLibrary.pass(
            "cloud_layer", textures: [current ?? output, shading, light.optics.depth, light.optics.scattered, scene?.depth, moments],
            buffers: [.value(record), .value(light.air), .value(view)])
        let accumulate = previous.flatMap { previous in
            history.map { history in
                let settings = metal_accumulation(
                    interval: Float(time - previous.time), half_life: max(history.halfLife, 0), response: 0, clip: max(history.deviations, 0), certainty: .infinity, separation: .infinity,
                    turn: .infinity, exposure: 1)
                return EffectLibrary.pass(
                    "cloud_history", textures: [output, current, previous.picture, moments, previous.moments], buffers: [.value(settings), .value(frame), .value(previous.settings), .value(radius)])
            }
        }
        let passes = [march] + [accumulate].compactMap(\.self)
        switch moments {
        case let moments?:
            let prepared = PreparedTextures([output, moments])
            try prepared.fill(in: &graph, label: "Effects.CloudLayer", passes)
            return TemporalFrame(
                picture: output, moments: moments, settings: frame, radius: radius, seeds: seeds, sample: record.frame, time: time, queue: graph.commandQueue, revision: revision, prepared: prepared)
        case nil:
            try EffectLibrary.encode(passes, into: &graph, label: "Effects.CloudLayer")
            return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension metal_cloud_parameters {
    public static let congestus = Self(
        condensation: 600, condensation_spread: 120, growth: 6_300, growth_spread: 0.45, spacing: 1_700, radius: 1_250, widening: 0.12, coverage: 0.9, center: .zero, extent: 3_300, shear: 0.1,
        wander: 0.12, succession: 2.6, drift: 0.3, pulse: 0.12, turbulence: 1_800, protrusion: 0.55, roughness: 0.98, intermittency: 0.4, refinement: 0.35, mixing: 0.32, mixing_depth: 130,
        interface: 26, curl: 0.25, stretch: 1.15, condensate: 9.6e-7, water: 9e-4, deficit: 1.2e-4, seed: 12)

    public static let humilis = congestus.with { cloud in
        (cloud.condensation, cloud.condensation_spread, cloud.growth, cloud.growth_spread) = (900, 60, 700, 0.7)
        (cloud.spacing, cloud.radius, cloud.coverage, cloud.extent) = (1_500, 560, 0.5, 1e9)
        (cloud.turbulence, cloud.mixing, cloud.mixing_depth, cloud.water, cloud.seed) = (650, 0.5, 90, 5e-4, 7)
    }

    public static let stratus = congestus.with { cloud in
        (cloud.condensation, cloud.condensation_spread, cloud.growth, cloud.growth_spread) = (300, 40, 260, 0.3)
        (cloud.spacing, cloud.radius, cloud.widening, cloud.coverage, cloud.extent) = (900, 720, 0, 1, 1e9)
        (cloud.pulse, cloud.turbulence, cloud.protrusion, cloud.mixing, cloud.mixing_depth) = (0, 420, 0.3, 0.7, 70)
        (cloud.interface, cloud.stretch, cloud.condensate, cloud.water, cloud.deficit, cloud.seed) = (30, 2.5, 9e-7, 2.5e-4, 3e-5, 7)
    }

    public static let cirrus = congestus.with { cloud in
        (cloud.condensation, cloud.condensation_spread, cloud.growth) = (8_500, 250, 900)
        (cloud.spacing, cloud.radius, cloud.coverage, cloud.extent, cloud.shear) = (3_000, 1_900, 0.75, 1e9, 2)
        (cloud.pulse, cloud.turbulence, cloud.protrusion, cloud.mixing, cloud.mixing_depth) = (0, 2_600, 0.35, 1, 700)
        (cloud.interface, cloud.curl, cloud.stretch) = (200, 0.5, 6)
        (cloud.condensate, cloud.water, cloud.deficit, cloud.seed) = (2.5e-7, 5e-5, 1.2e-5, 9)
    }

    public func with(_ edit: (inout Self) -> Void) -> Self {
        var cloud = self
        edit(&cloud)
        return cloud
    }
}
