internal import Darwin
internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct ViewportAcceleration: Sendable {
    public let structure: any MTLAccelerationStructure
    public let dependencies: [any MTLAllocation]

    public init(instance structure: any MTLAccelerationStructure, dependencies: [any MTLAllocation]) {
        self.structure = structure
        self.dependencies = dependencies
    }
}

public struct ViewportDaylight: Sendable {
    public enum SolarMeasure: Sendable {
        case hours
        case energy
    }

    public enum SkyMeasure: Sendable {
        case visibility
        case luminanceGradient(contrast: Float)
    }

    public enum Statistic: Sendable {
        case total
        case fraction
    }

    public struct SunInterval: Sendable {
        public let startDirection: SIMD3<Float>
        public let endDirection: SIMD3<Float>
        public let startDirectIrradiance: Float
        public let endDirectIrradiance: Float
        public let hours: Float

        public init(startDirection: SIMD3<Float>, endDirection: SIMD3<Float>, hours: Float, startDirectIrradiance: Float = 1, endDirectIrradiance: Float = 1) {
            self.startDirection = startDirection
            self.endDirection = endDirection
            self.hours = hours
            self.startDirectIrradiance = startDirectIrradiance
            self.endDirectIrradiance = endDirectIrradiance
        }
    }

    public struct RayOptions: Sendable {
        public let normalBias: Float
        public let maximumDistance: Float
        public let mask: UInt8

        public init(normalBias: Float, maximumDistance: Float, mask: UInt8 = .max) {
            self.normalBias = normalBias
            self.maximumDistance = maximumDistance
            self.mask = mask
        }

        fileprivate func uniforms(sequence: UInt32) -> SIMD4<Float> { SIMD4(max(0, normalBias), max(1e-6, maximumDistance), Float(bitPattern: UInt32(mask)), Float(bitPattern: sequence)) }
    }

    private let sun: any MTLComputePipelineState
    private let solar: [any MTLComputePipelineState]
    private let sky: [any MTLComputePipelineState]
    private let colorize: any MTLComputePipelineState

    public static func prepare(using library: PipelineLibrary) async throws(RenderingError) -> Self {
        try RenderingError.require(library.device.supportsRaytracing, .rayTracing)
        let solar = try await accumulators("viewport_sunlight_hours", using: library)
        let sky = try await accumulators("viewport_sky_exposure", using: library)
        return try await Self(
            sun: library.computePipeline(functionName: "viewport_sun_shadow", reflection: PipelineLibrary.bindingReflection), solar: solar, sky: sky,
            colorize: library.computePipeline(functionName: "viewport_daylight_ramp", reflection: PipelineLibrary.bindingReflection))
    }

    public func sunShadow(
        _ surface: ViewportSurfaces, scene: ViewportAcceleration, direction: SIMD3<Float>, up: SIMD3<Float>, angularRadius: Float, options: RayOptions, sequence: UInt32, to target: any MTLTexture,
        into graph: inout PassGraph
    ) throws(RenderingError) {
        let axis = try viewportDirection(direction)
        let vertical = try viewportDirection(up)
        let settings = SunShadowRecord(sun: SIMD4(axis, cos(min(max(0, angularRadius), .pi / 2))), tracing: options.uniforms(sequence: sequence), up: SIMD4(vertical, 0))
        try graph.encode(viewportComputePass(sun, to: target, from: surface.textures, uniforms: .value(settings), device: graph.commandQueue.device, acceleration: scene), label: "viewport_sun_shadow")
    }

    public func sunlight(
        _ surface: ViewportSurfaces, scene: ViewportAcceleration, interval: SunInterval, up: SIMD3<Float>, measure: SolarMeasure, options: RayOptions, sequence: UInt32, to target: any MTLTexture,
        into graph: inout PassGraph, previous: (any MTLTexture)? = nil
    ) throws(RenderingError) {
        let energy =
            switch measure {
            case .hours: false
            case .energy: true
            }
        let stage = solar[(previous == nil ? 0 : 2) + (energy ? 1 : 0)]
        try checkAccumulation(target, previous: previous, format: .r32Float)
        let start = try viewportDirection(interval.startDirection)
        let end = try viewportDirection(interval.endDirection)
        let vertical = try viewportDirection(up)
        let settings = SunlightHoursRecord(
            start: SIMD4(start, max(0, interval.startDirectIrradiance)), end: SIMD4(end, max(0, interval.endDirectIrradiance)), tracing: options.uniforms(sequence: sequence),
            interval: SIMD4(max(0, interval.hours), vertical.x, vertical.y, vertical.z))
        try graph.encode(
            viewportComputePass(
                stage, to: target, from: surface.textures, uniforms: .value(settings), device: graph.commandQueue.device, optionalScreen: [previous].compactMap(\.self), acceleration: scene),
            label: "viewport_sunlight_hours")
    }

    public func skyExposure(
        _ surface: ViewportSurfaces, scene: ViewportAcceleration, up: SIMD3<Float>, measure: SkyMeasure, options: RayOptions, firstSample: UInt32, rays: Int, to target: any MTLTexture,
        into graph: inout PassGraph, previous: (any MTLTexture)? = nil
    ) throws(RenderingError) {
        let (weighted, contrast): (Bool, Float) =
            switch measure {
            case .visibility: (false, 0)
            case .luminanceGradient(let contrast): (true, min(max(0, contrast), 0.995))
            }
        let stage = sky[(previous == nil ? 0 : 2) + (weighted ? 1 : 0)]
        try checkAccumulation(target, previous: previous, format: .rg32Float)
        let vertical = try viewportDirection(up)
        let settings = SkyExposureRecord(sky: SIMD4(vertical, contrast), tracing: options.uniforms(sequence: firstSample), sampling: SIMD4(Float(min(max(1, rays), 64)), 0, 0, 0))
        try graph.encode(
            viewportComputePass(
                stage, to: target, from: surface.textures, uniforms: .value(settings), device: graph.commandQueue.device, optionalScreen: [previous].compactMap(\.self), acceleration: scene),
            label: "viewport_sky_exposure")
    }

    public func mapDaylight(
        _ accumulation: any MTLTexture, positions: any MTLTexture, statistic: Statistic, range: ClosedRange<Float>, palette: any MTLTexture, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let fraction: Float =
            switch statistic {
            case .total: 0
            case .fraction: 1
            }
        let settings = SIMD4(range.lowerBound, max(range.lowerBound + 1e-6, range.upperBound), fraction, 0)
        try graph.encode(
            viewportComputePass(colorize, to: target, from: [accumulation, positions], uniforms: .value(settings), device: graph.commandQueue.device, tables: [palette]),
            label: "viewport_daylight_ramp")
    }

    private func checkAccumulation(_ target: any MTLTexture, previous: (any MTLTexture)?, format: MTLPixelFormat) throws(RenderingError) {
        switch (target.pixelFormat, previous?.pixelFormat) {
        case (format, nil): ()
        case (format, let prior?) where prior == format: ()
        case (format, let prior?): throw .init(.unmet(.pixelFormat(prior)))
        case (let current, _): throw .init(.unmet(.pixelFormat(current)))
        }
    }

    private static func accumulators(_ entry: String, using library: PipelineLibrary) async throws(RenderingError) -> [any MTLComputePipelineState] {
        let first = try await library.computePipeline(functionName: entry, constantValues: [0: .bool(false), 1: .bool(false)], reflection: PipelineLibrary.bindingReflection)
        let weighted = try await library.computePipeline(functionName: entry, constantValues: [0: .bool(false), 1: .bool(true)], reflection: PipelineLibrary.bindingReflection)
        let accumulated = try await library.computePipeline(functionName: entry, constantValues: [0: .bool(true), 1: .bool(false)], reflection: PipelineLibrary.bindingReflection)
        let both = try await library.computePipeline(functionName: entry, constantValues: [0: .bool(true), 1: .bool(true)], reflection: PipelineLibrary.bindingReflection)
        return [first, weighted, accumulated, both]
    }
}
